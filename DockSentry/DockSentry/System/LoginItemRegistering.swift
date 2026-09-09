import Foundation
import ServiceManagement

/// The `SMAppService` surface `LoginItemController` uses, behind a protocol.
///
/// Launch at Login can't be exercised by hand outside an installed build — the toggle is
/// hidden anywhere but /Applications or ~/Applications — so registration, reconciliation and
/// the welcome-notification action button were never reachable in testing. This is the seam
/// that makes them reachable.
@MainActor
protocol LoginItemRegistering {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

/// The real registrar, backed by `SMAppService.mainApp`.
@MainActor
struct SMAppServiceRegistrar: LoginItemRegistering {
    /// nonisolated so it can be used as a default argument — see SystemDisplayLinkController.
    nonisolated init() {}

    var status: SMAppService.Status { SMAppService.mainApp.status }
    func register() throws { try SMAppService.mainApp.register() }
    func unregister() throws { try SMAppService.mainApp.unregister() }
}
