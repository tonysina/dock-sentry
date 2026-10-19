import Foundation
import Observation
import OSLog

/// Manages the DisplayLink Manager process lifecycle in response to dock connect/disconnect events.
///
/// Startup guard: the first call to dockConnected() or dockDisconnected() represents the initial
/// app state (not a true transition). The guard prevents spurious relaunch delays on startup and
/// spurious termination when the dock is absent at launch.
///
/// The system calls this depends on — process lookup, the termination stages, launching, the XPC
/// bootout — sit behind `DisplayLinkControlling`, so the policy here (debounce, pause suppression,
/// escalation ladder, warning text) is reachable in tests without a real DisplayLink install.
@Observable
@MainActor
final class ProcessLifecycleController {
    // MARK: - Observed State (for Phase 3 UI consumption)

    var isDisplayLinkRunning: Bool = false
    var isAutomationPaused: Bool = false

    /// Set when a launch, quit, or XpcService bootout doesn't complete as expected.
    /// Cleared on the next successful launch or termination. Nil = nothing to report.
    var statusWarning: String?

    // MARK: - Dependencies

    @ObservationIgnored private let controller: any DisplayLinkControlling

    /// Debounce window between a dock arriving and DisplayLink being relaunched.
    @ObservationIgnored private let relaunchDelay: Duration

    /// How long to wait after each termination stage before re-checking whether the process
    /// actually exited.
    @ObservationIgnored private let terminationGrace: Duration

    @ObservationIgnored private let logger = Logger(subsystem: "io.docksentry", category: "lifecycle")

    // MARK: - Internal State

    /// Debounce handle: cancelled on disconnect, replaced on reconnect.
    /// Internally readable so a test can join it instead of polling.
    @ObservationIgnored private(set) var pendingRelaunchTask: Task<Void, Never>?

    /// In-flight termination work, for the same reason.
    @ObservationIgnored private(set) var pendingTerminationTask: Task<Void, Never>?

    /// Startup guard: first dockConnected/dockDisconnected call is initial state, not a transition.
    /// Prevents spurious relaunch delay on startup and spurious terminate on startup with dock absent.
    @ObservationIgnored private var isFirstEvent: Bool = true

    init(
        controller: any DisplayLinkControlling = SystemDisplayLinkController(),
        relaunchDelay: Duration = .seconds(2),
        terminationGrace: Duration = .milliseconds(500)
    ) {
        self.controller = controller
        self.relaunchDelay = relaunchDelay
        self.terminationGrace = terminationGrace

        // DisplayLink can also be started or quit outside DockSentry (Finder, its own menu, a
        // crash). Re-read whenever it changes so the menu tracks reality, not just our own actions.
        controller.onRunningInstancesChange { [weak self] in self?.refreshRunningState() }
    }

    private func refreshRunningState() {
        isDisplayLinkRunning = !controller.runningInstances().isEmpty
    }

    // MARK: - Public Entry Points

    /// Called when the dock connects (or on startup if the dock is already present).
    func dockConnected() {
        if isFirstEvent {
            isFirstEvent = false
            // Startup path: no debounce — the dock is already settled. DockSentry owns launching
            // DisplayLink (its own launch-at-login is meant to be off, or it would also start
            // with the dock absent), so start it now if it isn't already up.
            let running = !controller.runningInstances().isEmpty
            isDisplayLinkRunning = running
            logger.info("Startup: dock present, DisplayLink running: \(running)")
            if !running {
                pendingRelaunchTask = Task { await launchDisplayLink() }
            }
            return
        }

        guard !isAutomationPaused else {
            logger.info("Dock connected — automation paused, relaunch suppressed")
            return
        }

        // True reconnect: cancel any pending relaunch, schedule a fresh one.
        pendingRelaunchTask?.cancel()
        let delay = relaunchDelay
        pendingRelaunchTask = Task {
            do {
                try await Task.sleep(for: delay)
                await launchDisplayLink()
            } catch {
                // CancellationError — dock disconnected before the debounce window elapsed.
                logger.info("Pending relaunch cancelled (dock disconnected before \(delay) elapsed)")
            }
        }
        logger.info("Dock connected — relaunch scheduled in \(delay)")
    }

    /// Called when the dock disconnects (or on startup if the dock is absent).
    func dockDisconnected() {
        if isFirstEvent {
            isFirstEvent = false
            // Startup path: record current running state — do NOT terminate.
            // User may have intentionally launched DisplayLink without the dock.
            let running = !controller.runningInstances().isEmpty
            isDisplayLinkRunning = running
            logger.info("Startup: dock absent, DisplayLink running: \(running)")
            return
        }

        guard !isAutomationPaused else {
            logger.info("Dock disconnected — automation paused, terminate suppressed")
            return
        }

        // True disconnect: cancel any pending relaunch and quit DisplayLink.
        pendingRelaunchTask?.cancel()
        pendingRelaunchTask = nil
        logger.info("Dock disconnected — DisplayLink Manager quit initiated")
        pendingTerminationTask = Task { await terminateDisplayLink() }
    }

    /// Manually quits DisplayLink Manager at user request. Cancels any pending relaunch.
    /// Does not check isAutomationPaused — manual controls are always available (CONTEXT.md).
    func manualQuit() {
        pendingRelaunchTask?.cancel()
        pendingRelaunchTask = nil
        pendingTerminationTask = Task {
            await terminateDisplayLink()
            logger.info("Manual quit: DisplayLink Manager terminated by user")
        }
    }

    /// Manually launches DisplayLink Manager at user request. No debounce delay.
    /// Does not check isAutomationPaused — manual controls are always available (CONTEXT.md).
    func manualLaunch() async {
        await launchDisplayLink()
        logger.info("Manual launch: DisplayLink Manager launched by user")
    }

    // MARK: - Private Implementation

    /// Terminates DisplayLinkUserAgent and verifies it actually exited before reporting
    /// isDisplayLinkRunning as false — a quit request only confirms it was sent, not that the
    /// process died. Escalates in three stages, re-checking after each:
    /// terminate() -> forceTerminate() -> kill(pid, SIGKILL). The last stage matters because
    /// forceTerminate() is weaker than SIGKILL and does not reliably reap a suspended process.
    /// If even SIGKILL leaves it running, isDisplayLinkRunning + statusWarning are left
    /// reflecting reality rather than the optimistic assumption.
    private func terminateDisplayLink() async {
        var apps = controller.runningInstances()
        guard !apps.isEmpty else {
            logger.info("DisplayLink Manager already stopped — no-op")
            isDisplayLinkRunning = false
            // The desired end state (stopped) holds, so any prior warning is stale. Without
            // this the menu can show "DL stopped" alongside a leftover "would not quit"
            // warning after the process goes away by some other means.
            statusWarning = nil
            return
        }

        for app in apps {
            let sent = controller.requestTerminate(app)
            logger.info("Sent terminate() to DisplayLinkUserAgent (pid=\(app.processIdentifier)) — result: \(sent)")
        }
        apps = await survivorsAfterGrace()

        if !apps.isEmpty {
            logger.error("DisplayLinkUserAgent still running after terminate() — forcing")
            for app in apps {
                _ = controller.forceTerminate(app)
            }
            apps = await survivorsAfterGrace()
        }

        // forceTerminate() is not SIGKILL. Verified against a suspended (SIGSTOPped)
        // UserAgent: it survived forceTerminate() but died immediately to kill(2). Escalate
        // so a wedged process is actually removed rather than merely reported to the user.
        if !apps.isEmpty {
            logger.error("DisplayLinkUserAgent survived forceTerminate() — escalating to SIGKILL")
            for app in apps {
                _ = controller.sendKillSignal(to: app)
            }
            apps = await survivorsAfterGrace()
        }

        let stillRunning = !apps.isEmpty
        isDisplayLinkRunning = stillRunning
        if stillRunning {
            logger.error("DisplayLinkUserAgent would not quit even after SIGKILL")
            statusWarning = "DisplayLink Manager would not quit — may need to be force-quit manually"
        } else {
            statusWarning = nil
        }

        // XpcService has keepalive — does not auto-clean when UserAgent exits.
        // Empirically verified in Plan 02 testing: XpcService survives UserAgent termination.
        bootoutXPCService()
    }

    /// Waits out the verification window, then re-reads who is still alive.
    private func survivorsAfterGrace() async -> [RunningApp] {
        try? await Task.sleep(for: terminationGrace)
        return controller.runningInstances()
    }

    private func launchDisplayLink() async {
        let outcome = await controller.launch()
        // openApplication ignores cancellation, so a disconnect (or manual quit) that lands while
        // the launch is in flight finds nothing to stop. Undo the launch here instead. Returning
        // early also leaves pendingRelaunchTask alone — it may already belong to a newer reconnect.
        if Task.isCancelled {
            if case .launched = outcome {
                logger.info("Launch finished after cancellation — quitting DisplayLink Manager")
                pendingTerminationTask = Task { await terminateDisplayLink() }
            }
            return
        }
        switch outcome {
        case .launched(let pid):
            isDisplayLinkRunning = true
            statusWarning = nil
            logger.info("DisplayLink Manager launched (pid=\(pid))")
        case .bundleNotFound:
            isDisplayLinkRunning = false
            logger.error("DisplayLink Manager not found at /Applications/DisplayLink Manager.app — is it installed?")
            statusWarning = "DisplayLink Manager not found in /Applications"
        case .failed(let reason):
            isDisplayLinkRunning = false
            logger.error("Failed to launch DisplayLink Manager: \(reason)")
            statusWarning = "DisplayLink Manager failed to launch"
        }
        pendingRelaunchTask = nil
    }

    /// Called unconditionally after termination.
    /// Empirically verified (Phase 2 hardware testing): XpcService does not auto-clean when
    /// UserAgent exits — explicit bootout is required every time.
    private func bootoutXPCService() {
        switch controller.bootoutXPCService() {
        case .removed:
            logger.info("launchctl bootout com.displaylink.XpcService — success")
        case .notLoaded:
            logger.info("launchctl bootout com.displaylink.XpcService — service not found (already gone)")
        case .failed(let reason):
            logger.error("launchctl bootout com.displaylink.XpcService — \(reason)")
            statusWarning = "DisplayLink's background helper (XpcService) didn't stop cleanly"
        }
    }
}
