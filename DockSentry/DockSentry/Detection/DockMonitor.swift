import AppKit
import Foundation
import Observation
import OSLog

/// Resolves "is the dock connected?" from a stream of raw USB arrival/removal events.
///
/// All state lives on the main actor. The IOKit mechanics that cannot — the notification
/// port, the iterators, the C callbacks — sit behind `USBDeviceWatching`, which delivers
/// plain values already hopped onto the main actor. That split is what lets this type be
/// wholly `@MainActor` (checkable by the compiler under the Swift 6 language mode) instead
/// of a non-Sendable class with a queue discipline expressed only in comments, and it is
/// also the seam a fake watcher uses to replay event sequences in tests.
///
/// @Observable requires macOS 14.0 — locked by user decision
@Observable
@MainActor
final class DockMonitor {
    /// Satechi Thunderbolt 4 Slim Pro Dock.
    nonisolated static let dockVendorID: UInt16 = 0x17e9

    // MARK: - Observed State

    var isDockConnected: Bool = false

    /// Fires whenever the resolved connection state changes, including the one-time initial
    /// determination made during start(). Wired directly from the event handlers below (same
    /// main-actor region as the state mutation) rather than through a separate observer loop —
    /// a recursive withObservationTracking loop has an inherent gap between an onChange firing
    /// and it re-registering, during which a second rapid transition (e.g. disconnect
    /// immediately followed by reconnect) is silently dropped.
    var onConnectionChange: ((Bool) -> Void)?

    // MARK: - Dependencies

    @ObservationIgnored private let watcher: any USBDeviceWatching
    @ObservationIgnored private let maxRegistrationAttempts: Int
    @ObservationIgnored private let registrationRetryDelay: Duration
    @ObservationIgnored private let onRegistrationFailure: @MainActor () -> Void

    /// Registry entry IDs of currently-connected dock interfaces.
    ///
    /// A single physical dock can expose multiple USB interfaces, each producing its own
    /// arrival/removal notification. Tracking IDs here lets a removal be recognized as "ours"
    /// directly from the event, without re-scanning the entire IOKit USB registry — and lets
    /// a partial removal (one interface of several) be told apart from the dock actually
    /// going away.
    @ObservationIgnored private var connectedDockRegistryIDs: Set<UInt64> = []

    /// The in-flight `start()` work, so a test can join it rather than poll.
    @ObservationIgnored private(set) var startTask: Task<Void, Never>?

    @ObservationIgnored private let logger = Logger(subsystem: "io.docksentry", category: "usb")

    // MARK: - Lifecycle

    /// - Parameters:
    ///   - watcher: the USB event source. Defaults to the real IOKit one.
    ///   - maxRegistrationAttempts: how many times to try arming notifications before giving up.
    ///   - registrationRetryDelay: wait between attempts.
    ///   - onRegistrationFailure: what to do once retries are exhausted. Defaults to alerting
    ///     the user and quitting; injected so the path is reachable without an induced IOKit
    ///     failure and without a modal alert appearing in a test run.
    init(
        watcher: any USBDeviceWatching = IOKitUSBDeviceWatcher(),
        maxRegistrationAttempts: Int = 3,
        registrationRetryDelay: Duration = .seconds(2),
        onRegistrationFailure: (@MainActor () -> Void)? = nil
    ) {
        self.watcher = watcher
        self.maxRegistrationAttempts = maxRegistrationAttempts
        self.registrationRetryDelay = registrationRetryDelay
        let attempts = maxRegistrationAttempts
        self.onRegistrationFailure = onRegistrationFailure
            ?? { DockMonitor.presentRegistrationFailureAlertAndQuit(attempts: attempts) }
        // Lightweight init — IOKit setup happens in start().
        // Calling IOKit here is a timing hazard (Pitfall 6)
    }

    /// Called from DockSentryApp's deferred main-queue block, once the app is running.
    ///
    /// IOKit registration can fail transiently (e.g. a busy IOKit main port). Retries up to
    /// `maxRegistrationAttempts` times with a fixed delay between attempts before giving up —
    /// a dock-watcher that silently can't watch the dock is worse than one that tells the user
    /// and quits, so exhausting retries hands off to `onRegistrationFailure` rather than
    /// fatalError-crashing or limping along with detection permanently dead.
    func start() {
        startTask = Task { await startWithRetry() }
    }

    private func startWithRetry() async {
        for attempt in 1...maxRegistrationAttempts {
            let registered = watcher.startWatching(
                onConnect: { [weak self] devices in self?.handleConnected(devices) },
                onDisconnect: { [weak self] devices in self?.handleDisconnected(devices) }
            )
            if registered {
                // Query initial state after notifications are registered. Order matters: if we
                // queried first and a disconnect happened between the query and registration,
                // we'd miss it. There is no suspension point between the two, so no arrival
                // event can interleave and be double-counted either.
                queryInitialState()
                return
            }
            logger.error("IOKit registration attempt \(attempt)/\(self.maxRegistrationAttempts) failed")
            if attempt < maxRegistrationAttempts {
                try? await Task.sleep(for: registrationRetryDelay)
            }
        }
        logger.error("IOKit registration failed after \(self.maxRegistrationAttempts) attempts — quitting")
        onRegistrationFailure()
    }

    // MARK: - Event Handling

    private func handleConnected(_ devices: [USBDevice]) {
        let dockIDs = devices.lazy
            .filter { $0.vendorID == Self.dockVendorID }
            .map(\.registryID)
        let before = connectedDockRegistryIDs.count
        connectedDockRegistryIDs.formUnion(dockIDs)
        guard connectedDockRegistryIDs.count > before else { return }

        // Skip if already connected (e.g. a second interface of the same dock arriving) — no
        // real transition, and notifying again would just reset the relaunch debounce.
        guard !isDockConnected else {
            logger.info("Additional dock interface connected — already connected")
            return
        }
        isDockConnected = true
        logger.info("Dock connected (VID \(String(format: "0x%04x", Self.dockVendorID)))")
        onConnectionChange?(true)
    }

    private func handleDisconnected(_ devices: [USBDevice]) {
        // Removal events arrive for every USB device going away, not just the dock's, and
        // carry no vendor ID (unreadable on a terminating entry). Anything we weren't already
        // tracking is not ours.
        var removedTrackedInterface = false
        for device in devices where connectedDockRegistryIDs.remove(device.registryID) != nil {
            removedTrackedInterface = true
        }

        // Nothing of ours went away — some other USB device terminated. The tracked set is
        // unchanged, so the transition check below could only ever be a no-op.
        guard removedTrackedInterface else { return }

        let stillConnected = !connectedDockRegistryIDs.isEmpty
        if stillConnected {
            logger.info("Dock interface disconnected — other interface(s) still present")
        } else {
            logger.info("Dock disconnected")
        }
        // Only a genuine transition needs to notify — a partial-interface removal on a
        // still-connected multi-interface dock isn't a state change.
        guard isDockConnected != stillConnected else { return }
        isDockConnected = stillConnected
        onConnectionChange?(stillConnected)
    }

    /// One-time launch determination: catches a dock that was already attached before the app
    /// started, and seeds the tracked set so later removals can be recognized.
    private func queryInitialState() {
        let dockIDs = watcher.currentDevices()
            .filter { $0.vendorID == Self.dockVendorID }
            .map(\.registryID)
        connectedDockRegistryIDs.formUnion(dockIDs)

        let foundDock = !connectedDockRegistryIDs.isEmpty
        isDockConnected = foundDock

        if foundDock {
            logger.info("Initial state: dock present at launch (\(dockIDs.count) interface(s))")
        } else {
            logger.info("Initial state: dock absent at launch")
        }

        // Always notify, even when foundDock == false == the property's default — this is the
        // one-time "first event" ProcessLifecycleController's startup guard expects, to record
        // current state without acting on it. (Under the old external-observer scheme, a launch
        // with the dock absent never fired onChange at all, since the property's value never
        // actually changed from its default.)
        onConnectionChange?(foundDock)
    }

    // MARK: - Registration Failure

    /// Shown once retries are exhausted — DockSentry can't do its one job without this, so it
    /// tells the user why and quits rather than running uselessly with detection dead.
    @MainActor
    private static func presentRegistrationFailureAlertAndQuit(attempts: Int) {
        let alert = NSAlert()
        alert.messageText = "DockSentry can't monitor USB devices"
        alert.informativeText = "DockSentry couldn't register with macOS's device-notification "
            + "system after \(attempts) attempts, so it can't detect the dock "
            + "connecting or disconnecting. Quitting."
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Quit")
        alert.runModal()
        NSApp.terminate(nil)
    }
}
