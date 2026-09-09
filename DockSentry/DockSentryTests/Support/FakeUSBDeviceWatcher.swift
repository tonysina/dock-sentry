import Foundation

/// Stands in for IOKit so a test can replay arrival/removal sequences directly.
///
/// Nonisolated, matching `USBDeviceWatching` — the isolation hop the real watcher performs
/// on `ioQueue` has no analogue here, so `emitConnect`/`emitDisconnect` deliver synchronously
/// and assertions can follow on the next line.
final class FakeUSBDeviceWatcher: USBDeviceWatching {
    /// Results handed back from successive `startWatching()` calls, consumed front to back.
    /// Calls past the end of the list succeed.
    var registrationResults: [Bool]

    /// What `currentDevices()` reports — the launch snapshot.
    var devicesAtLaunch: [USBDevice]

    private(set) var registrationAttempts = 0

    private var onConnect: (@Sendable @MainActor ([USBDevice]) -> Void)?
    private var onDisconnect: (@Sendable @MainActor ([USBDevice]) -> Void)?

    init(registrationResults: [Bool] = [true], devicesAtLaunch: [USBDevice] = []) {
        self.registrationResults = registrationResults
        self.devicesAtLaunch = devicesAtLaunch
    }

    func startWatching(
        onConnect: @escaping @Sendable @MainActor ([USBDevice]) -> Void,
        onDisconnect: @escaping @Sendable @MainActor ([USBDevice]) -> Void
    ) -> Bool {
        // The real watcher installs handlers before arming, and leaves them installed even
        // when arming fails. Mirror that so a retry sequence behaves the same way.
        self.onConnect = onConnect
        self.onDisconnect = onDisconnect
        defer { registrationAttempts += 1 }
        guard registrationAttempts < registrationResults.count else { return true }
        return registrationResults[registrationAttempts]
    }

    func currentDevices() -> [USBDevice] { devicesAtLaunch }

    // MARK: - Test Drivers

    @MainActor func emitConnect(_ devices: [USBDevice]) { onConnect?(devices) }
    @MainActor func emitDisconnect(_ devices: [USBDevice]) { onDisconnect?(devices) }
}

extension USBDevice {
    /// An interface of the Satechi dock DockSentry watches for.
    static func dockInterface(_ registryID: UInt64) -> USBDevice {
        USBDevice(registryID: registryID, vendorID: DockMonitor.dockVendorID)
    }

    /// Some other vendor's device on the same bus.
    static func otherDevice(_ registryID: UInt64) -> USBDevice {
        USBDevice(registryID: registryID, vendorID: 0x05ac)
    }

    /// A removal event, which carries identity only — the vendor ID is unreadable on a
    /// terminating IOKit entry.
    static func removal(_ registryID: UInt64) -> USBDevice {
        USBDevice(registryID: registryID)
    }
}

/// Collects `onConnectionChange` callbacks. A reference type so a test closure can append
/// to it without capturing a mutable local.
@MainActor
final class ConnectionEventRecorder {
    private(set) var events: [Bool] = []
    func record(_ connected: Bool) { events.append(connected) }
}
