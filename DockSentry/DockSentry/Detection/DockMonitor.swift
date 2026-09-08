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

    /// Fires on the main actor whenever the resolved connection state changes, including
    /// the one-time initial determination made during start(). Wired directly from the
    /// callbacks below (same MainActor hop as the state mutation) rather than through a
    /// separate observer loop — a recursive withObservationTracking loop has an inherent
    /// gap between an onChange firing and it re-registering, during which a second rapid
    /// transition (e.g. disconnect immediately followed by reconnect) is silently dropped.
    @MainActor var onConnectionChange: ((Bool) -> Void)?

    // MARK: - IOKit State (NOT main-actor isolated — accessed from GCD callback queue)
    // These are nonisolated so the C callbacks and ioQueue can access them without await
    private var notificationPort: IONotificationPortRef?
    private var connectIterator: io_iterator_t = IO_OBJECT_NULL    // instance var — NOT a local
    private var disconnectIterator: io_iterator_t = IO_OBJECT_NULL // instance var — NOT a local

    // Serial queue for IOKit callback delivery — in-order, no thread management
    private let ioQueue = DispatchQueue(label: "io.docksentry.usb", qos: .utility)

    // Registry entry IDs of currently-connected dock interfaces (VID 0x17e9).
    // A single physical dock can expose multiple USB interfaces, each producing its own
    // connect/terminate notification. Tracking IDs here lets handleDisconnect recognize
    // "our" device directly from the terminated iterator, instead of re-scanning the
    // entire IOKit USB registry on every disconnect (which queryInitialState did previously).
    // Mutated only from ioQueue, except for the one-time seed in queryInitialState (see below).
    private var connectedDockRegistryIDs: Set<UInt64> = []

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

    // MARK: - Notification Registration

    private func registerNotifications(port: IONotificationPortRef) {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        // passUnretained is safe: DockMonitor is held by App struct — outlives all IOKit registrations

        // Broad match on IOUSBHostDevice class — NO VID filter here.
        // IOServiceMatching with VID filter silently fails for devices already claimed by the
        // DisplayLink driver (same limitation as queryInitialState). VID check happens inside
        // handleConnect via getVendorID(). Two separate dict calls — API consumes one ref per call (Pitfall 2).

        // --- Connect (arrival) ---
        // kIOFirstMatchNotification fires once per IOService instance on first match
        // (not kIOMatchedNotification which fires per driver attach — avoids spurious duplicates)
        let connectDict = IOServiceMatching(kIOUSBHostDeviceClassName) as! CFMutableDictionary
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
        // Fresh dict — separate call, API consumes one ref (Pitfall 2)
        let disconnectDict = IOServiceMatching(kIOUSBHostDeviceClassName) as! CFMutableDictionary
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
        // Still on ioQueue — check each arriving device for our VID, drain to re-arm (Pitfall 1).
        // VID filter in matching dict fails for DisplayLink-claimed devices, so we filter here.
        var foundDock = false
        var device = IOIteratorNext(iterator)
        while device != IO_OBJECT_NULL {
            if let vid = getVendorID(from: device), vid == 0x17e9 {
                foundDock = true
                var entryID: UInt64 = 0
                if IORegistryEntryGetRegistryEntryID(device, &entryID) == KERN_SUCCESS {
                    connectedDockRegistryIDs.insert(entryID)
                }
            }
            IOObjectRelease(device)
            device = IOIteratorNext(iterator)
        }
        guard foundDock else { return }

        // Hop to @MainActor before mutating @Observable state (Pitfall 4).
        // Skip if already connected (e.g. a second interface of the same dock matching) —
        // no real transition, and notifying again would just reset the relaunch debounce.
        Task { @MainActor [weak self] in
            guard let self, !self.isDockConnected else { return }
            self.isDockConnected = true
            self.logger.info("Dock connected (VID 0x17e9)")
            self.onConnectionChange?(true)
        }
    }

    private func handleDisconnect(iterator: io_iterator_t) {
        // Still on ioQueue — match each terminated device against our tracked registry IDs.
        // IORegistryEntryGetRegistryEntryID works on terminating entries (unlike the full
        // property dictionary, which is unreliable here per the original design note), so this
        // avoids re-scanning the entire IOKit USB registry on every disconnect.
        var device = IOIteratorNext(iterator)
        while device != IO_OBJECT_NULL {
            var entryID: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(device, &entryID) == KERN_SUCCESS {
                connectedDockRegistryIDs.remove(entryID)
            }
            IOObjectRelease(device)
            device = IOIteratorNext(iterator)
        }

        let stillConnected = !connectedDockRegistryIDs.isEmpty
        Task { @MainActor [weak self] in
            guard let self else { return }
            if stillConnected {
                self.logger.info("Dock interface disconnected — other interface(s) still present")
            } else {
                self.logger.info("Dock disconnected")
            }
            // Only a genuine true->false transition needs to notify — a partial-interface
            // removal on a still-connected multi-interface dock isn't a state change.
            guard self.isDockConnected != stillConnected else { return }
            self.isDockConnected = stillConnected
            self.onConnectionChange?(stillConnected)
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

        // Iterate through all USB host devices, collecting registry IDs of every matching
        // interface (a dock can expose more than one) so later handleDisconnect calls can
        // recognize them without a full registry re-scan.
        var foundIDs: [UInt64] = []
        var device = IOIteratorNext(iterator)

        while device != IO_OBJECT_NULL {
            // Get the vendor ID from the device properties
            if let vendorID = getVendorID(from: device), vendorID == 0x17e9 {
                var entryID: UInt64 = 0
                if IORegistryEntryGetRegistryEntryID(device, &entryID) == KERN_SUCCESS {
                    foundIDs.append(entryID)
                }
                logger.info("Found dock at launch (VID 0x17e9)")
            }
            IOObjectRelease(device)
            device = IOIteratorNext(iterator)
        }

        let foundDock = !foundIDs.isEmpty
        // connectedDockRegistryIDs is otherwise only touched from ioQueue. Notifications are
        // already registered by the time this runs (see start()), so a disconnect callback
        // could race with this seed — ioQueue.sync serializes the mutation against that.
        ioQueue.sync {
            connectedDockRegistryIDs.formUnion(foundIDs)
        }

        isDockConnected = foundDock

        if foundDock {
            logger.info("Initial state: dock present at launch")
        } else {
            logger.info("Initial state: dock absent at launch")
        }

        // Always notify, even if foundDock == false == the property's default — this is the
        // one-time "first event" ProcessLifecycleController's startup guard expects to record
        // current state without acting on it. (Under the old external-observer scheme, a
        // launch with the dock absent never fired onChange at all, since the property's value
        // never actually changed from its default.)
        onConnectionChange?(foundDock)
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
