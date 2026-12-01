import AppKit
import CoreGraphics
import Dispatch
import Darwin
import Foundation
import os

/// Event-driven resident daemon (no polling, per DESIGN.md §4.6).
/// Re-applies persisted targets on display reconfiguration and SIGHUP; on wake
/// it checks health once the configuration settles and restarts only if needed;
/// tears down virtual displays and exits on SIGTERM/SIGINT.
///
/// Runs a full `NSApplication` (not just `RunLoop.main`), since streaming-mode
/// sessions need one, and driving it also keeps this process's AppKit event
/// queue serviced (see the comment above `NSApplication.shared.run()` in
/// `run()`). It registers as `.prohibited` — no Dock icon, no Cmd-Tab entry —
/// so this is invisible to the user regardless.
public final class DaemonRunner {
    fileprivate let logger = Logger(subsystem: "dev.irae.hidpify", category: "daemon")
    fileprivate var debounceWorkItem: DispatchWorkItem?
    fileprivate var retryWorkItem: DispatchWorkItem?
    fileprivate var healthCheckTimer: DispatchSourceTimer?
    /// When this daemon process started — used to ignore a `screensDidWake` that
    /// arrives right after launch, so the wake-triggered self-restart can't loop.
    fileprivate let startedAt = Date()

    /// Set once this process has been through a display wake. From then on its
    /// WindowServer connection may be stale (DESIGN.md R2), so it must never try
    /// to create a virtual display itself: whenever `reapply` would have to
    /// (re)build a session, the daemon exits and launchd restarts it fresh.
    fileprivate var hasWoken = false
    /// True between `screensDidWake` and the post-wake health check. While set,
    /// reapply is held off so nothing touches the display configuration while
    /// macOS (and DisplayLink) are still re-attaching displays.
    fileprivate var wakeCheckPending = false
    fileprivate var wakeAt = Date.distantPast
    fileprivate var lastReconfigurationAt = Date.distantPast
    fileprivate var wakeCheckWorkItem: DispatchWorkItem?

    /// After wake, wait until no display reconfiguration has arrived for this
    /// long before checking health / restarting (DESIGN.md §4.6)…
    fileprivate static let wakeQuietPeriod: TimeInterval = 4.0
    /// …but never wait longer than this after the wake.
    fileprivate static let wakeMaxWait: TimeInterval = 15.0

    public init() {}

    /// Runs one reapply and, if `SessionController` reports a target still
    /// backing off (e.g. a virtual display that won't come online while
    /// WindowServer settles after wake), schedules the next retry at the
    /// requested time. This keeps a failed target getting retried with backoff
    /// even when no further display reconfiguration fires. Main-queue only.
    fileprivate func performReapply() {
        // Hold off while a post-wake settle is pending; the wake check runs
        // `performReapply` itself once the configuration is quiet.
        if wakeCheckPending { return }

        // A process that has been through a wake can't reliably create virtual
        // displays (DESIGN.md R2). If anything needs (re)building, restart with
        // a fresh connection instead; if everything is intact, carry on as
        // usual (reapply is then a no-op apart from stale-target cleanup).
        if hasWoken {
            let problems = SessionController.shared.problems(configs: ConfigStore.load().targets)
            if !problems.isEmpty {
                logger.info(
                    "post-wake process needs to rebuild — restarting for a fresh graphics connection: \(problems.joined(separator: "; "), privacy: .public)"
                )
                exit(0)
            }
        }

        let nextRetry = SessionController.shared.reapply(configs: ConfigStore.load().targets)
        retryWorkItem?.cancel()
        guard let nextRetry else { return }
        let delay = max(0.5, nextRetry.timeIntervalSinceNow)
        let workItem = DispatchWorkItem { [weak self] in self?.performReapply() }
        retryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    public func run() {
        // Registers this process as a background GUI app (`.prohibited` — no
        // Dock icon, no Cmd-Tab entry) via the same one-shot initializer
        // streaming mode uses. Required so `NSApplication.shared.run()` below
        // has an application to drive, and so the daemon actually services its
        // AppKit event queue (avoids "Not Responding" in Activity Monitor —
        // see the comment on `NSApplication.shared.run()` at the bottom).
        StreamController.ensureAppKitInitialized()

        // Capture the arrangement baseline before the first reapply, but
        // only if the arrangement is actually clean (no virtual display
        // still online from a previous run) — otherwise keep whatever
        // baseline is already on disk (DESIGN.md §10.2).
        if ArrangementController.noVirtualDisplaysOnline() {
            let targets = Set(ConfigStore.load().targets.map { $0.matcher })
            if let baseline = ArrangementController.snapshotRealDisplays(preferAnchorNotIn: targets) {
                ArrangementStore.save(baseline)
            }
        }

        performReapply()

        CGDisplayRegisterReconfigurationCallback(
            daemonReconfigurationCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )

        let notificationCenter = NSWorkspace.shared.notificationCenter
        notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [logger] _ in
            // Deliberately do NOT tear down here. Destroying the virtual display /
            // stopping the mirror triggers a display reconfiguration that
            // immediately wakes the just-slept panel (observed: screensDidSleep →
            // ~0.5s later screensDidWake, before disableAll even finished), so the
            // mirrored display never stays asleep — it bounces back on and shows
            // the desktop. The wake handler checks the sessions once the display
            // configuration settles and restarts the daemon only if something
            // needs rebuilding, so no teardown is needed here.
            logger.info("screensDidSleep — leaving sessions intact (wake will check)")
        }
        notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [self] _ in
            guard Date().timeIntervalSince(startedAt) > 15 else {
                logger.info("screensDidWake ignored — daemon just started")
                return
            }
            handleWake()
        }

        // Periodic stream health check (DESIGN.md §9.5). A stream can die
        // (ScreenCaptureKit error, a closed player window) with no display
        // reconfiguration to trigger a reapply, which would leave a frozen black
        // panel. While any session is streaming, re-run reapply every 5s so it
        // recreates an unhealthy stream (reapply is idempotent when healthy).
        // Only active while streaming — mirror-only setups never poll.
        let healthTimer = DispatchSource.makeTimerSource(queue: .main)
        healthTimer.schedule(deadline: .now() + 5.0, repeating: 5.0)
        healthTimer.setEventHandler { [weak self] in
            guard let self else { return }
            if SessionController.shared.hasStreamSessions() {
                self.performReapply()
            }
        }
        healthTimer.resume()
        healthCheckTimer = healthTimer

        // Ignore default disposition first so the dispatch sources can intercept.
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        signal(SIGHUP, SIG_IGN)

        let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sigtermSource.setEventHandler { [logger] in
            logger.info("SIGTERM received — disabling all sessions and exiting")
            SessionController.shared.disableAll()
            exit(0)
        }
        sigtermSource.resume()

        let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigintSource.setEventHandler { [logger] in
            logger.info("SIGINT received — disabling all sessions and exiting")
            SessionController.shared.disableAll()
            exit(0)
        }
        sigintSource.resume()

        let sighupSource = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
        sighupSource.setEventHandler { [self] in
            logger.info("SIGHUP received — reapplying config")
            performReapply()
        }
        sighupSource.resume()

        // `NSApplication.run()` drives the same underlying CFRunLoop that a bare
        // `RunLoop.main.run()` wraps, so every registration above (DispatchSource
        // signal handlers, CGDisplayRegisterReconfigurationCallback, NSWorkspace
        // notifications) keeps working unchanged. Unlike the bare run loop, it
        // also services the AppKit event queue — a GUI-registered process
        // (`ensureAppKitInitialized()` above) that never does this is exactly
        // what macOS reports as "Not Responding" in Activity Monitor. Because
        // this process is `.prohibited`, it still shows no Dock icon and never
        // appears in Cmd-Tab; only its "Not Responding" status changes.
        NSApplication.shared.run()
    }

    /// `screensDidWake` handler (DESIGN.md §4.6, R2).
    ///
    /// v0.1.8 restarted the daemon unconditionally on every wake, because a
    /// CGVirtualDisplay created by a process that went through sleep never
    /// registers in CGGetOnlineDisplayList. But the restart itself tears down
    /// and recreates the virtual display + mirror — two configuration changes
    /// landing exactly while DisplayLink re-attaches its monitors after wake,
    /// which made DisplayLink lose them. Now we:
    ///   1. wait until display reconfigurations have been quiet for
    ///      `wakeQuietPeriod` (capped at `wakeMaxWait` after the wake), then
    ///   2. check whether our virtual displays are still online and mirrored;
    ///      only if something is broken do we exit and let launchd restart us.
    /// Main-queue only.
    fileprivate func handleWake() {
        hasWoken = true
        wakeCheckPending = true
        wakeAt = Date()
        lastReconfigurationAt = wakeAt
        debounceWorkItem?.cancel()
        retryWorkItem?.cancel()
        logger.info("screensDidWake — waiting for the display configuration to settle before checking")
        scheduleWakeCheck()
    }

    fileprivate func scheduleWakeCheck() {
        wakeCheckWorkItem?.cancel()
        let quietAt = lastReconfigurationAt.addingTimeInterval(Self.wakeQuietPeriod)
        let deadline = wakeAt.addingTimeInterval(Self.wakeMaxWait)
        let fireAt = min(quietAt, deadline)
        let workItem = DispatchWorkItem { [weak self] in self?.runWakeCheck() }
        wakeCheckWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + max(0.1, fireAt.timeIntervalSinceNow),
            execute: workItem
        )
    }

    fileprivate func runWakeCheck() {
        let now = Date()
        let quiet = now.timeIntervalSince(lastReconfigurationAt) >= Self.wakeQuietPeriod - 0.05
        let timedOut = now.timeIntervalSince(wakeAt) >= Self.wakeMaxWait - 0.05
        if !quiet && !timedOut {
            // A reconfiguration arrived since this was scheduled — keep waiting.
            scheduleWakeCheck()
            return
        }
        wakeCheckPending = false
        let settledAfter = String(format: "%.1f", now.timeIntervalSince(wakeAt))
        let problems = SessionController.shared.problems(configs: ConfigStore.load().targets)
        if problems.isEmpty {
            logger.info(
                "wake check (\(settledAfter, privacy: .public)s, \(quiet ? "quiet" : "timed out", privacy: .public)): virtual displays and mirroring intact — skipping restart"
            )
            // Nothing to rebuild; still run the usual idempotent reapply for
            // any non-creating housekeeping (stale targets, stream windows).
            performReapply()
            return
        }
        logger.info(
            "wake check (\(settledAfter, privacy: .public)s, \(quiet ? "quiet" : "timed out", privacy: .public)): restarting for a fresh graphics connection: \(problems.joined(separator: "; "), privacy: .public)"
        )
        exit(0)
    }

    /// Called (main queue) for every display reconfiguration. While a post-wake
    /// check is pending this only pushes the settle deadline out; otherwise it
    /// debounces a reapply.
    fileprivate func noteReconfiguration() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lastReconfigurationAt = Date()
            if self.wakeCheckPending {
                self.scheduleWakeCheck()
            } else {
                self.scheduleDebouncedReapply()
            }
        }
    }

    /// Debounces reconfiguration bursts (1s) before re-applying, since our own
    /// mirroring/mode changes also trigger this callback (idempotent reapply blocks the loop).
    fileprivate func scheduleDebouncedReapply() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.debounceWorkItem?.cancel()
            let workItem = DispatchWorkItem {
                // Re-capture the baseline only when the arrangement is
                // provably clean: no active sessions *and* no virtual
                // display online. Capturing while a session is active would
                // bake its virtual-display-driven layout in as the
                // "baseline", corrupting future restores (DESIGN.md §10.2).
                if SessionController.shared.sessions.isEmpty,
                    ArrangementController.noVirtualDisplaysOnline()
                {
                    let targets = Set(ConfigStore.load().targets.map { $0.matcher })
                    if let baseline = ArrangementController.snapshotRealDisplays(preferAnchorNotIn: targets) {
                        ArrangementStore.save(baseline)
                    }
                }
                self.performReapply()
            }
            self.debounceWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: workItem)
        }
    }
}

/// C function pointer target for `CGDisplayRegisterReconfigurationCallback`.
/// Must not capture context; the `DaemonRunner` instance is passed via `userInfo`.
private func daemonReconfigurationCallback(
    display: CGDirectDisplayID,
    flags: CGDisplayChangeSummaryFlags,
    userInfo: UnsafeMutableRawPointer?
) {
    guard let userInfo else { return }
    let runner = Unmanaged<DaemonRunner>.fromOpaque(userInfo).takeUnretainedValue()
    runner.noteReconfiguration()
}
