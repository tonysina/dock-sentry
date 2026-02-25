import Foundation
import IOKit
import IOKit.usb
import OSLog
import Observation

// @Observable requires macOS 14.0 — locked by user decision
@Observable
final class DockMonitor {
    // MARK: - Observed State (main-actor isolated per property)
    @MainActor var isDockConnected: Bool = false

    // MARK: - IOKit State (NOT main-actor isolated — accessed from GCD callback queue)
    // These are nonisolated so the C callbacks and ioQueue can access them without await
    private var notificationPort: IONotificationPortRef?
    private var connectIterator: io_iterator_t = IO_OBJECT_NULL    // instance var — NOT a local
    private var disconnectIterator: io_iterator_t = IO_OBJECT_NULL // instance var — NOT a local

    // Serial queue for IOKit callback delivery — in-order, no thread management
    private let ioQueue = DispatchQueue(label: "io.docksentry.usb", qos: .utility)

    // Structured logging: subsystem io.docksentry, category "usb" — LOCKED USER DECISION
    private let logger = Logger(subsystem: "io.docksentry", category: "usb")

    // MARK: - Lifecycle

    init() {
        // Lightweight init — IOKit setup happens in start()
        // Calling IOKit here is a timing hazard (Pitfall 6)
    }

    /// Call from .task on MenuBarExtra after app is fully launched.
    func start() {
        // Create the IOKit notification port
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            // kIOMainPortDefault — use this, NOT kIOMasterPortDefault (deprecated macOS 12.0)
            fatalError("Failed to create IONotificationPort: \(String(format: "0x%08x", kIOReturnError))")
        }
        notificationPort = port

        // Attach to GCD serial queue — no run loop needed (modern approach per RESEARCH.md)
        IONotificationPortSetDispatchQueue(port, ioQueue)

        // Register for connect and disconnect notifications.
        // Order matters: if we queried first and a disconnect happened between
        // the query and registration, we'd miss it.
        registerNotifications(port: port)

        // Query initial state after notifications are registered.
        // This runs on the main actor via Task to update isDockConnected.
        Task { @MainActor [weak self] in
            self?.queryInitialState()
        }
    }

    deinit {
        // Iterators ARE the registration handles — release only in deinit (Pitfall 3)
        if connectIterator != IO_OBJECT_NULL { IOObjectRelease(connectIterator) }
        if disconnectIterator != IO_OBJECT_NULL { IOObjectRelease(disconnectIterator) }
        if let port = notificationPort { IONotificationPortDestroy(port) }
    }

    // MARK: - IOKit Matching Dictionaries

    /// Returns a fresh IOServiceMatching dict for kIOUSBHostDeviceClassName + VID 0x17e9.
    /// MUST be called separately for each IOServiceAddMatchingNotification call —
    /// the API consumes one reference per call (Pitfall 2).
    private func makeMatchingDict() -> CFMutableDictionary {
        // kIOUSBHostDeviceClassName = "IOUSBHostDevice" — current class (NOT legacy "IOUSBDevice")
        let dict = IOServiceMatching(kIOUSBHostDeviceClassName) as! CFMutableDictionary
        // kUSBVendorID = "idVendor" (alias for kUSBHostMatchingPropertyVendorID) — SDK confirmed
        let vid: CFNumber = 0x17e9 as CFNumber
        CFDictionarySetValue(
            dict,
            Unmanaged.passRetained(kUSBVendorID as CFString).toOpaque(),
            Unmanaged.passRetained(vid).toOpaque()
        )
        return dict
    }

    // MARK: - Notification Registration

    private func registerNotifications(port: IONotificationPortRef) {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        // passUnretained is safe: DockMonitor is @State in App struct — outlives all IOKit registrations

        // --- Connect (arrival) ---
        // Fresh dict — kIOFirstMatchNotification fires once per IOService instance on first match
        // (not kIOMatchedNotification which fires per driver attach — avoids spurious duplicates)
        let connectDict = makeMatchingDict()
        let connectResult = IOServiceAddMatchingNotification(
            port,
            kIOFirstMatchNotification,
            connectDict,  // reference consumed by this call
            { refCon, iterator in
                guard let refCon else { return }
                let monitor = Unmanaged<DockMonitor>.fromOpaque(refCon).takeUnretainedValue()
                monitor.handleConnect(iterator: iterator)
            },
            selfPtr,
            &connectIterator
        )
        guard connectResult == KERN_SUCCESS else {
            fatalError("Failed to register IOKit connect notification: \(String(format: "0x%08x", connectResult))")
        }
        // ARM THE NOTIFICATION PORT — must drain immediately after registration (Pitfall 1)
        // Without this drain, zero callbacks will ever fire
        drainIterator(connectIterator)

        // --- Disconnect (removal) ---
        // Fresh dict — MUST be a separate call to makeMatchingDict(), NOT the same pointer (Pitfall 2)
        let disconnectDict = makeMatchingDict()
        let disconnectResult = IOServiceAddMatchingNotification(
            port,
            kIOTerminatedNotification,
            disconnectDict,  // reference consumed by this call
            { refCon, iterator in
                guard let refCon else { return }
                let monitor = Unmanaged<DockMonitor>.fromOpaque(refCon).takeUnretainedValue()
                monitor.handleDisconnect(iterator: iterator)
            },
            selfPtr,
            &disconnectIterator
        )
        guard disconnectResult == KERN_SUCCESS else {
            fatalError("Failed to register IOKit disconnect notification: \(String(format: "0x%08x", disconnectResult))")
        }
        // ARM THE NOTIFICATION PORT — drain immediately (Pitfall 1)
        drainIterator(disconnectIterator)
    }

    // MARK: - Iterator Drain Helper

    /// Drains all pending items from an IOKit iterator.
    /// Call (1) immediately after IOServiceAddMatchingNotification to arm the notification port,
    /// and (2) inside every callback invocation to re-arm for next event.
    private func drainIterator(_ iterator: io_iterator_t) {
        var device = IOIteratorNext(iterator)
        while device != IO_OBJECT_NULL {
            IOObjectRelease(device)
            device = IOIteratorNext(iterator)
        }
    }

    // MARK: - Callbacks (fire on ioQueue — must hop to @MainActor before mutating state)

    private func handleConnect(iterator: io_iterator_t) {
        // Still on ioQueue here — drain to re-arm for next event (Pitfall 1)
        drainIterator(iterator)

        // Hop to @MainActor before mutating @Observable state (Pitfall 4)
        Task { @MainActor [weak self] in
            self?.isDockConnected = true
            self?.logger.info("Dock connected (VID 0x17e9)")
        }
    }

    private func handleDisconnect(iterator: io_iterator_t) {
        drainIterator(iterator)

        Task { @MainActor [weak self] in
            self?.isDockConnected = false
            self?.logger.info("Dock disconnected (VID 0x17e9)")
        }
    }

    /// Queries the IOKit registry to determine dock presence at launch.
    /// IOKit notifications only deliver events AFTER registration — this query catches
    /// devices that were already connected before the app started (AUTO-05).
    @MainActor
    private func queryInitialState() {
        // Use IOServiceGetMatchingServices with IOUSBHostDevice class to find devices
        // that match our VID, even if they're already claimed by DisplayLink
        var iterator: io_iterator_t = IO_OBJECT_NULL

        // Get all IOUSBHostDevice services
        let allDict = IOServiceMatching(kIOUSBHostDeviceClassName) as! CFMutableDictionary
        let result = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            allDict,  // consumed
            &iterator
        )

        guard result == KERN_SUCCESS else {
            logger.error("Failed to query IOKit registry: \(String(format: "0x%08x", result))")
            return
        }

        defer { IOObjectRelease(iterator) }

        // Iterate through all USB host devices and check for our VID
        var foundDock = false
        var device = IOIteratorNext(iterator)

        while device != IO_OBJECT_NULL {
            // Get the vendor ID from the device properties
            if let vendorID = getVendorID(from: device), vendorID == 0x17e9 {
                foundDock = true
                IOObjectRelease(device)
                logger.info("Found dock at launch (VID 0x17e9)")
                break
            }
            IOObjectRelease(device)
            device = IOIteratorNext(iterator)
        }

        isDockConnected = foundDock

        if foundDock {
            logger.info("Initial state: dock present at launch")
        } else {
            logger.info("Initial state: dock absent at launch")
        }
    }

    /// Extracts the vendor ID from an IOKit service reference.
    private func getVendorID(from service: io_service_t) -> UInt16? {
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
