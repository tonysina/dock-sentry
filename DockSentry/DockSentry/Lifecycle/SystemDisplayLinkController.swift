import AppKit
import Darwin
import Foundation
import OSLog

/// The real implementation of `DisplayLinkControlling`: NSRunningApplication for lookup and
/// the two soft termination stages, `kill(2)` for the hard one, NSWorkspace for launching,
/// and `launchctl` for the XPC bootout.
@MainActor
final class SystemDisplayLinkController: DisplayLinkControlling {
    private let appURL = URL(fileURLWithPath: "/Applications/DisplayLink Manager.app")
    private let bundleID = "com.displaylink.DisplayLinkUserAgent"
    private let xpcServiceLabel = "com.displaylink.XpcService"
    private let logger = Logger(subsystem: "io.docksentry", category: "lifecycle")
    private var runningAppsObservation: NSKeyValueObservation?

    /// nonisolated so it can be used as a default argument, which Swift evaluates outside the
    /// caller's isolation. The only `var` starts nil and is set later, on the main actor.
    nonisolated init() {}

    func runningInstances() -> [RunningApp] {
        NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .map { RunningApp(processIdentifier: $0.processIdentifier) }
    }

    /// KVO on `runningApplications`, not NSWorkspace's didLaunch/didTerminate notifications:
    /// those are never posted for DisplayLinkUserAgent (a background agent), verified by hand.
    func onRunningInstancesChange(_ handler: @escaping @MainActor () -> Void) {
        runningAppsObservation = NSWorkspace.shared.observe(\.runningApplications) { _, _ in
            Task { @MainActor in handler() }
        }
    }

    func requestTerminate(_ app: RunningApp) -> Bool {
        // A nil lookup means the process is already gone between the snapshot and here, which
        // is the outcome the caller wanted anyway — it re-checks either way.
        guard let running = NSRunningApplication(processIdentifier: app.processIdentifier) else {
            return false
        }
        return running.terminate()
    }

    func forceTerminate(_ app: RunningApp) -> Bool {
        guard let running = NSRunningApplication(processIdentifier: app.processIdentifier) else {
            return false
        }
        return running.forceTerminate()
    }

    func sendKillSignal(to app: RunningApp) -> Bool {
        let pid = app.processIdentifier
        guard pid > 0 else { return false }
        if kill(pid, SIGKILL) != 0 {
            logger.error("kill(\(pid), SIGKILL) failed — errno \(errno)")
            return false
        }
        return true
    }

    func launch() async -> LaunchOutcome {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false  // No focus steal

        return await withCheckedContinuation { (continuation: CheckedContinuation<LaunchOutcome, Never>) in
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { app, error in
                if let app {
                    continuation.resume(returning: .launched(pid: app.processIdentifier))
                } else if let error {
                    let nsError = error as NSError
                    // NSFileNoSuchFileError covers the case where the .app bundle is missing
                    // from /Applications.
                    if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError {
                        continuation.resume(returning: .bundleNotFound)
                    } else {
                        continuation.resume(returning: .failed(reason: error.localizedDescription))
                    }
                } else {
                    continuation.resume(returning: .failed(reason: "unknown launch failure"))
                }
            }
        }
    }

    func bootoutXPCService() -> BootoutOutcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["bootout", "gui/\(getuid())/\(xpcServiceLabel)"]

        // Suppress output — we only care about the exit status.
        let errorPipe = Pipe()
        process.standardError = errorPipe

        do {
            try process.run()
            process.waitUntilExit()
            switch process.terminationStatus {
            case 0:
                return .removed
            case 3:
                // ESRCH — service not loaded (already gone)
                return .notLoaded
            case let status:
                return .failed(reason: "unexpected exit status \(status)")
            }
        } catch {
            return .failed(reason: error.localizedDescription)
        }
    }
}
