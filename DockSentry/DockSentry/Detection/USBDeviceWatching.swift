import Foundation

/// One USB host device, reduced to what dock detection actually needs: a stable identity
/// plus, when it can be read, the vendor that owns it.
///
/// `vendorID` is optional on purpose. IOKit's property dictionary is unreliable for an entry
/// that is already terminating, so a removal event carries identity only. Matching a removal
/// therefore has to go through the registry ID of a device seen earlier — never through a
/// second vendor lookup at removal time.
struct USBDevice: Sendable, Hashable {
    let registryID: UInt64
    let vendorID: UInt16?

    init(registryID: UInt64, vendorID: UInt16? = nil) {
        self.registryID = registryID
        self.vendorID = vendorID
    }
}

/// The IOKit surface `DockMonitor` depends on, narrowed to the three things dock detection
/// needs: arm the notifications, hear about arrivals and removals, and take one snapshot at
/// launch. Everything above this line — vendor matching, multi-interface bookkeeping,
/// connect/disconnect resolution — is `DockMonitor`'s, and is reachable in tests through a
/// fake that replays event sequences.
///
/// Both callbacks are `@MainActor`: the implementation performs the hop, so every consumer
/// sees events in one isolation domain and a fake can deliver them synchronously.
protocol USBDeviceWatching: AnyObject {
    /// Registers arrival and removal notifications.
    ///
    /// Returns `false` — having cleaned up any partially-registered state — rather than
    /// trapping, so the caller can retry. Must be called at most once per instance.
    func startWatching(
        onConnect: @escaping @Sendable @MainActor ([USBDevice]) -> Void,
        onDisconnect: @escaping @Sendable @MainActor ([USBDevice]) -> Void
    ) -> Bool

    /// Every USB host device present right now. Used once, at launch, to catch devices that
    /// were already attached before notifications were armed.
    func currentDevices() -> [USBDevice]
}
