import AppKit
import Observation
import OSLog

/// Manages the DisplayLink Manager process lifecycle in response to dock connect/disconnect events.
///
/// Startup guard: the first call to dockConnected() or dockDisconnected() represents the initial
/// app state (not a true transition). The guard prevents spurious relaunch delays on startup and
/// spurious termination when the dock is absent at launch.
@Observable
@MainActor
final class ProcessLifecycleController {
    // MARK: - Observed State (for Phase 3 UI consumption)

    var isDisplayLinkRunning: Bool = false
    var isAutomationPaused: Bool = false

    // MARK: - Constants

    private let displayLinkAppURL = URL(fileURLWithPath: "/Applications/DisplayLink Manager.app")
    private let displayLinkBundleID = "com.displaylink.DisplayLinkUserAgent"
    private let logger = Logger(subsystem: "io.docksentry", category: "lifecycle")

    // MARK: - Internal State

    /// Debounce handle: cancelled on disconnect, replaced on reconnect.
    private var pendingRelaunchTask: Task<Void, Never>?

    /// Startup guard: first dockConnected/dockDisconnected call is initial state, not a transition.
    /// Prevents spurious relaunch delay on startup and spurious terminate on startup with dock absent.
    private var isFirstEvent: Bool = true

    // MARK: - Public Entry Points

    /// Called when the dock connects (or on startup if the dock is already present).
    func dockConnected() {
        if isFirstEvent {
            isFirstEvent = false
            // Startup path: just record current running state — do NOT schedule a relaunch.
            // DisplayLink is already running (or intentionally stopped); no transition occurred.
            let running = !NSRunningApplication
                .runningApplications(withBundleIdentifier: displayLinkBundleID)
                .isEmpty
            isDisplayLinkRunning = running
            logger.info("Startup: dock present, DisplayLink running: \(running)")
            return
        }

        guard !isAutomationPaused else {
            logger.info("Dock connected — automation paused, relaunch suppressed")
            return
        }

        // True reconnect: cancel any pending relaunch, schedule a fresh one.
        pendingRelaunchTask?.cancel()
        pendingRelaunchTask = Task {
            do {
                try await Task.sleep(for: .seconds(2))
                await launchDisplayLink()
            } catch {
                // CancellationError — rapid disconnect before the 2s window elapsed. Silent.
                logger.info("Pending relaunch cancelled (dock disconnected before 2s elapsed)")
            }
        }
        logger.info("Dock connected — relaunch scheduled in 2 seconds")
    }

    /// Called when the dock disconnects (or on startup if the dock is absent).
    func dockDisconnected() {
        if isFirstEvent {
            isFirstEvent = false
            // Startup path: record current running state — do NOT terminate.
            // User may have intentionally launched DisplayLink without the dock.
            let running = !NSRunningApplication
                .runningApplications(withBundleIdentifier: displayLinkBundleID)
                .isEmpty
            isDisplayLinkRunning = running
            logger.info("Startup: dock absent, DisplayLink running: \(running)")
            return
        }

        guard !isAutomationPaused else {
            logger.info("Dock disconnected — automation paused, terminate suppressed")
            return
        }

        // True disconnect: cancel any pending relaunch and quit DisplayLink immediately.
        pendingRelaunchTask?.cancel()
        pendingRelaunchTask = nil
        terminateDisplayLink()
        logger.info("Dock disconnected — DisplayLink Manager quit initiated")
    }

    /// Manually quits DisplayLink Manager at user request. Cancels any pending relaunch.
    /// Does not check isAutomationPaused — manual controls are always available (CONTEXT.md).
    func manualQuit() {
        pendingRelaunchTask?.cancel()
        pendingRelaunchTask = nil
        terminateDisplayLink()
        logger.info("Manual quit: DisplayLink Manager terminated by user")
    }

    /// Manually launches DisplayLink Manager at user request. No 2-second delay.
    /// Does not check isAutomationPaused — manual controls are always available (CONTEXT.md).
    func manualLaunch() async {
        await launchDisplayLink()
        logger.info("Manual launch: DisplayLink Manager launched by user")
    }

    // MARK: - Private Implementation

    private func terminateDisplayLink() {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: displayLinkBundleID)
        guard !apps.isEmpty else {
            logger.info("DisplayLink Manager already stopped — no-op")
            isDisplayLinkRunning = false
            return
        }
        for app in apps {
            let result = app.terminate()
            logger.info("Sent terminate() to DisplayLinkUserAgent (pid=\(app.processIdentifier)) — result: \(result)")
        }
        isDisplayLinkRunning = false
        // XpcService has keepalive — does not auto-clean when UserAgent exits.
        // Empirically verified in Plan 02 testing: XpcService survives UserAgent termination.
        launchctlBootout()
    }

    private func launchDisplayLink() async {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false  // No focus steal

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            NSWorkspace.shared.openApplication(
                at: displayLinkAppURL,
                configuration: config
            ) { [weak self] app, error in
                // Completion fires on an arbitrary queue — hop to main actor.
                Task { @MainActor [weak self] in
                    guard let self else {
                        continuation.resume()
                        return
                    }
                    if let app {
                        self.isDisplayLinkRunning = true
                        self.logger.info("DisplayLink Manager launched (pid=\(app.processIdentifier))")
                    } else if let error {
                        let nsError = error as NSError
                        // NSFileNoSuchFileError / CocoaError.fileNoSuchFile covers the case where
                        // the .app bundle is missing from /Applications.
                        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError {
                            self.logger.error("DisplayLink Manager not found at /Applications/DisplayLink Manager.app — is it installed?")
                        } else {
                            self.logger.error("Failed to launch DisplayLink Manager: \(error.localizedDescription)")
                        }
                    }
                    self.pendingRelaunchTask = nil
                    continuation.resume()
                }
            }
        }
    }

    /// Boots out the DisplayLink XPC service via launchctl.
    ///
    /// Called unconditionally from terminateDisplayLink() after app.terminate().
    /// Empirically verified (Phase 2 hardware testing): XpcService does not auto-clean
    /// when UserAgent exits — explicit bootout is required every time.
    private func launchctlBootout() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["bootout", "gui/\(getuid())/com.displaylink.XpcService"]

        // Suppress output — we only care about the exit status.
        let errorPipe = Pipe()
        process.standardError = errorPipe

        do {
            try process.run()
            process.waitUntilExit()
            let status = process.terminationStatus
            switch status {
            case 0:
                logger.info("launchctl bootout com.displaylink.XpcService — success")
            case 3:
                // ESRCH — service not loaded (already gone)
                logger.info("launchctl bootout com.displaylink.XpcService — service not found (already gone)")
            default:
                logger.error("launchctl bootout com.displaylink.XpcService — unexpected exit status \(status)")
            }
        } catch {
            logger.error("launchctl bootout failed to launch: \(error.localizedDescription)")
        }
    }
}
