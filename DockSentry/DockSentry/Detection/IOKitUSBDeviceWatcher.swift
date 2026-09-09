import Foundation
import IOKit
import IOKit.usb
import OSLog

/// The real IOKit implementation of `USBDeviceWatching`.
///
/// This type is deliberately *not* isolated to any actor. It owns the notification port and
/// the two iterators, and it is the only thing that touches them, because the IOKit callbacks
/// are synchronous C function pointers that cannot await. Everything it hands upward is a
/// value type delivered on the main actor, so the isolation boundary is this class's surface
/// and nothing crosses it implicitly. (Previously the port, the iterators and the connected-ID
/// set lived on `DockMonitor` alongside main-actor state, with a queue discipline that existed
/// only in comments and could not be checked.)
///
/// Mutable state and who touches it:
///   - `notificationPort`, `connectIterator`, `disconnectIterator` — written once in
///     `startWatching()`, read only in `deinit`. Never touched from `ioQueue`.
///   - `onConnect`, `onDisconnect` — written in `startWatching()` *before* the notifications
///     are registered, read afterwards on `ioQueue`. Registration is the happens-before edge:
///     no callback can fire until `IOServiceAddMatchingNotification` has been called, which is
///     after both handlers are in place.
final class IOKitUSBDeviceWatcher: USBDeviceWatching {
    // MARK: - IOKit Handles

    private var notificationPort: IONotificationPortRef?
    private var connectIterator: io_iterator_t = IO_OBJECT_NULL    // instance var — NOT a local
    private var disconnectIterator: io_iterator_t = IO_OBJECT_NULL // instance var — NOT a local

    /// Serial queue for IOKit callback delivery — in-order, no thread management.
    private let ioQueue = DispatchQueue(label: "io.docksentry.usb", qos: .utility)

    private var onConnect: (@Sendable @MainActor ([USBDevice]) -> Void)?
    private var onDisconnect: (@Sendable @MainActor ([USBDevice]) -> Void)?

    // Structured logging: subsystem io.docksentry, category "usb" — LOCKED USER DECISION
    private let logger = Logger(subsystem: "io.docksentry", category: "usb")

    deinit {
        // Iterators ARE the registration handles — release only in deinit (Pitfall 3)
        if connectIterator != IO_OBJECT_NULL { IOObjectRelease(connectIterator) }
        if disconnectIterator != IO_OBJECT_NULL { IOObjectRelease(disconnectIterator) }
        if let notificationPort { IONotificationPortDestroy(notificationPort) }
    }

    // MARK: - Notification Registration

    /// Creates the notification port and registers both the arrival and removal matches.
    /// Returns false (after cleaning up any partial state) instead of crashing, so the caller
    /// can retry. On success, the port and both iterators are set.
    func startWatching(
        onConnect: @escaping @Sendable @MainActor ([USBDevice]) -> Void,
        onDisconnect: @escaping @Sendable @MainActor ([USBDevice]) -> Void
    ) -> Bool {
        // Install the handlers before arming anything — see the happens-before note above.
        self.onConnect = onConnect
        self.onDisconnect = onDisconnect

        // kIOMainPortDefault — use this, NOT kIOMasterPortDefault (deprecated macOS 12.0)
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            logger.error("Failed to create IONotificationPort")
            return false
        }

        // Attach to GCD serial queue — no run loop needed (modern approach per RESEARCH.md)
        IONotificationPortSetDispatchQueue(port, ioQueue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        // passUnretained is safe: the watcher is held by DockMonitor, which is held by the
        // App struct — it outlives all IOKit registrations.

        // Broad match on IOUSBHostDevice class — NO VID filter here.
        // IOServiceMatching with a VID filter silently fails for devices already claimed by
        // the DisplayLink driver (same limitation as currentDevices()). Vendor matching is
        // the caller's job, on the values delivered below. Two separate dict calls — the API
        // consumes one ref per call (Pitfall 2).

        // --- Connect (arrival) ---
        // kIOFirstMatchNotification fires once per IOService instance on first match
        // (not kIOMatchedNotification which fires per driver attach — avoids spurious duplicates)
        var newConnectIterator: io_iterator_t = IO_OBJECT_NULL
        let connectDict = IOServiceMatching(kIOUSBHostDeviceClassName)!
        let connectResult = IOServiceAddMatchingNotification(
            port,
            kIOFirstMatchNotification,
            connectDict,  // reference consumed by this call
            { refCon, iterator in
                guard let refCon else { return }
                let watcher = Unmanaged<IOKitUSBDeviceWatcher>.fromOpaque(refCon).takeUnretainedValue()
                watcher.handleConnect(iterator: iterator)
            },
            selfPtr,
            &newConnectIterator
        )
        guard connectResult == KERN_SUCCESS else {
            logger.error("Failed to register IOKit connect notification: \(String(format: "0x%08x", connectResult))")
            IONotificationPortDestroy(port)
            return false
        }
        // ARM THE NOTIFICATION PORT — must drain immediately after registration (Pitfall 1)
        // Without this drain, zero callbacks will ever fire
        drainIterator(newConnectIterator)

        // --- Disconnect (removal) ---
        // Fresh dict — separate call, API consumes one ref (Pitfall 2)
        var newDisconnectIterator: io_iterator_t = IO_OBJECT_NULL
        let disconnectDict = IOServiceMatching(kIOUSBHostDeviceClassName)!
        let disconnectResult = IOServiceAddMatchingNotification(
            port,
            kIOTerminatedNotification,
            disconnectDict,  // reference consumed by this call
            { refCon, iterator in
                guard let refCon else { return }
                let watcher = Unmanaged<IOKitUSBDeviceWatcher>.fromOpaque(refCon).takeUnretainedValue()
                watcher.handleDisconnect(iterator: iterator)
            },
            selfPtr,
            &newDisconnectIterator
        )
        guard disconnectResult == KERN_SUCCESS else {
            logger.error("Failed to register IOKit disconnect notification: \(String(format: "0x%08x", disconnectResult))")
            IOObjectRelease(newConnectIterator)
            IONotificationPortDestroy(port)
            return false
        }
        // ARM THE NOTIFICATION PORT — drain immediately (Pitfall 1)
        drainIterator(newDisconnectIterator)

        notificationPort = port
        connectIterator = newConnectIterator
        disconnectIterator = newDisconnectIterator
        return true
    }

    // MARK: - Launch Snapshot

    /// Queries the IOKit registry for every USB host device present right now.
    ///
    /// IOKit notifications only deliver events AFTER registration — this query catches devices
    /// that were already connected before the app started (AUTO-05). Uses the broad
    /// IOUSBHostDevice class for the same reason the matching dictionaries do: a VID-filtered
    /// match misses devices already claimed by the DisplayLink driver.
    func currentDevices() -> [USBDevice] {
        var iterator: io_iterator_t = IO_OBJECT_NULL
        let allDict = IOServiceMatching(kIOUSBHostDeviceClassName)!
        let result = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            allDict,  // consumed
            &iterator
        )

        guard result == KERN_SUCCESS else {
            logger.error("Failed to query IOKit registry: \(String(format: "0x%08x", result))")
            return []
        }
        defer { IOObjectRelease(iterator) }

        var devices: [USBDevice] = []
        var service = IOIteratorNext(iterator)
        while service != IO_OBJECT_NULL {
            if let device = makeDevice(from: service, includeVendorID: true) {
                devices.append(device)
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return devices
    }

    // MARK: - Callbacks (fire on ioQueue — hop to @MainActor before delivering)

    private func handleConnect(iterator: io_iterator_t) {
        // Drain fully to re-arm the port (Pitfall 1), collecting vendor IDs as we go. The
        // vendor filter can't live in the matching dictionary (see startWatching), so the
        // vendor is read here and matched by the caller.
        let devices = drainCollecting(iterator, includeVendorID: true)
        guard !devices.isEmpty, let handler = onConnect else { return }
        Task { @MainActor in handler(devices) }
    }

    private func handleDisconnect(iterator: io_iterator_t) {
        // IORegistryEntryGetRegistryEntryID works on terminating entries; the full property
        // dictionary does not, so no vendor ID is read here. The terminate notification is
        // registered broadly on IOUSBHostDevice, so this fires for EVERY USB device going
        // away — the caller decides which of these it was tracking.
        let devices = drainCollecting(iterator, includeVendorID: false)
        guard !devices.isEmpty, let handler = onDisconnect else { return }
        Task { @MainActor in handler(devices) }
    }

    // MARK: - Iterator Helpers

    /// Drains all pending items from an IOKit iterator, discarding them.
    /// Called immediately after `IOServiceAddMatchingNotification` to arm the notification port.
    private func drainIterator(_ iterator: io_iterator_t) {
        var service = IOIteratorNext(iterator)
        while service != IO_OBJECT_NULL {
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
    }

    /// Drains an iterator into value types. Draining fully is what re-arms the port for the
    /// next event (Pitfall 1), so this always runs to exhaustion.
    private func drainCollecting(_ iterator: io_iterator_t, includeVendorID: Bool) -> [USBDevice] {
        var devices: [USBDevice] = []
        var service = IOIteratorNext(iterator)
        while service != IO_OBJECT_NULL {
            if let device = makeDevice(from: service, includeVendorID: includeVendorID) {
                devices.append(device)
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return devices
    }

    /// A device without a readable registry ID can't be tracked across connect/disconnect,
    /// so it is dropped rather than reported with a placeholder identity.
    private func makeDevice(from service: io_service_t, includeVendorID: Bool) -> USBDevice? {
        var entryID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS else {
            return nil
        }
        return USBDevice(
            registryID: entryID,
            vendorID: includeVendorID ? vendorID(from: service) : nil
        )
    }

    /// Extracts the vendor ID from an IOKit service reference.
    private func vendorID(from service: io_service_t) -> UInt16? {
        var propertiesRef: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &propertiesRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let props = propertiesRef?.takeRetainedValue() as? [String: Any] else {
            return nil
        }
        if let vid = props["idVendor"] as? UInt32 {
            return UInt16(vid)
        }
        return nil
    }
}
