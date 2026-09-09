import Foundation
import ServiceManagement

/// Stands in for `SMAppService.mainApp`, which only behaves from an installed build and so
/// could never be driven from a test or a dev run.
@MainActor
final class FakeLoginItemRegistrar: LoginItemRegistering {
    var status: SMAppService.Status
    var registerError: Error?
    var unregisterError: Error?

    private(set) var registerCount = 0
    private(set) var unregisterCount = 0

    init(status: SMAppService.Status = .notRegistered) {
        self.status = status
    }

    func register() throws {
        registerCount += 1
        if let registerError { throw registerError }
        status = .enabled
    }

    func unregister() throws {
        unregisterCount += 1
        if let unregisterError { throw unregisterError }
        status = .notRegistered
    }
}

struct RegistrarFailure: Error {}
