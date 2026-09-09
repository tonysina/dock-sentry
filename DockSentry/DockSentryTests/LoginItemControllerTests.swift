import Foundation
import ServiceManagement
import UserNotifications
import Testing

@Suite("LoginItemController")
@MainActor
final class LoginItemControllerTests {
    // A throwaway defaults suite per test instance — Swift Testing makes a fresh instance for
    // each test, and deinit removes the domain so nothing leaks into the real preferences.
    private let suiteName = "io.docksentry.tests.\(UUID().uuidString)"
    private let defaults: UserDefaults

    init() {
        defaults = UserDefaults(suiteName: suiteName)!
    }

    deinit {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
    }

    private func makeController(
        registrar: FakeLoginItemRegistrar,
        isInstalledBuild: Bool = true
    ) -> LoginItemController {
        LoginItemController(registrar: registrar, defaults: defaults, isInstalledBuild: isInstalledBuild)
    }

    // MARK: - Install Gate

    @Test("A non-installed build never calls SMAppService")
    func nonInstalledBuildSkipsRegistration() {
        // SMAppService silently fails outside /Applications, so the toggle is hidden there and
        // the call must not be made at all.
        let registrar = FakeLoginItemRegistrar()
        let controller = makeController(registrar: registrar, isInstalledBuild: false)

        controller.setLoginItem(enabled: true)

        #expect(registrar.registerCount == 0)
        #expect(!defaults.bool(forKey: "wantsLaunchAtLogin"))
    }

    // MARK: - Enable / Disable

    @Test("Enabling registers and persists the intent")
    func enableRegisters() {
        let registrar = FakeLoginItemRegistrar()
        let controller = makeController(registrar: registrar)

        controller.setLoginItem(enabled: true)

        #expect(registrar.registerCount == 1)
        #expect(controller.isLoginItemEnabled)
        #expect(defaults.bool(forKey: "wantsLaunchAtLogin"))
    }

    @Test("Disabling unregisters and persists the intent")
    func disableUnregisters() {
        let registrar = FakeLoginItemRegistrar(status: .enabled)
        let controller = makeController(registrar: registrar)

        controller.setLoginItem(enabled: false)

        #expect(registrar.unregisterCount == 1)
        #expect(!controller.isLoginItemEnabled)
        #expect(!defaults.bool(forKey: "wantsLaunchAtLogin"))
    }

    @Test("A failed registration still records the intent so the next launch can retry")
    func failedRegistrationPersistsIntent() {
        let registrar = FakeLoginItemRegistrar()
        registrar.registerError = RegistrarFailure()
        let controller = makeController(registrar: registrar)

        controller.setLoginItem(enabled: true)

        #expect(registrar.registerCount == 1)
        #expect(defaults.bool(forKey: "wantsLaunchAtLogin"))
        // The UI reads live status, so it self-corrects back to off.
        #expect(!controller.isLoginItemEnabled)
    }

    @Test("requiresApproval counts as not-yet-enabled")
    func requiresApprovalIsNotEnabled() {
        // macOS shows its own "approve in System Settings" prompt; DockSentry adds no UX.
        let registrar = FakeLoginItemRegistrar(status: .requiresApproval)
        let controller = makeController(registrar: registrar)

        #expect(!controller.isLoginItemEnabled)
    }

    // MARK: - Launch Reconciliation

    @Test("Reconciliation does nothing when the preference is off")
    func reconcileSkipsWhenPreferenceOff() {
        let registrar = FakeLoginItemRegistrar(status: .notRegistered)
        let controller = makeController(registrar: registrar)

        controller.reconcileOnLaunch()

        #expect(registrar.registerCount == 0)
    }

    @Test("Reconciliation does nothing when the system already agrees")
    func reconcileSkipsWhenAlreadyEnabled() {
        defaults.set(true, forKey: "wantsLaunchAtLogin")
        let registrar = FakeLoginItemRegistrar(status: .enabled)
        let controller = makeController(registrar: registrar)

        controller.reconcileOnLaunch()

        #expect(registrar.registerCount == 0)
    }

    @Test("Reconciliation re-registers when an OS or app update dropped the registration")
    func reconcileReregistersOnDivergence() {
        defaults.set(true, forKey: "wantsLaunchAtLogin")
        let registrar = FakeLoginItemRegistrar(status: .notRegistered)
        let controller = makeController(registrar: registrar)

        controller.reconcileOnLaunch()

        #expect(registrar.registerCount == 1)
        #expect(controller.isLoginItemEnabled)
    }

    @Test("Reconciliation is skipped entirely on a non-installed build")
    func reconcileSkipsOnDevBuild() {
        defaults.set(true, forKey: "wantsLaunchAtLogin")
        let registrar = FakeLoginItemRegistrar(status: .notRegistered)
        let controller = makeController(registrar: registrar, isInstalledBuild: false)

        controller.reconcileOnLaunch()

        #expect(registrar.registerCount == 0)
    }

    // MARK: - Welcome Notification Action

    @Test("The welcome notification's action button enables the login item")
    func welcomeActionEnablesLoginItem() {
        let registrar = FakeLoginItemRegistrar()
        let controller = makeController(registrar: registrar)

        controller.handleNotificationAction(LoginItemController.enableLaunchAtLoginActionID)

        #expect(registrar.registerCount == 1)
        #expect(defaults.bool(forKey: "wantsLaunchAtLogin"))
    }

    @Test("Dismissing the welcome notification changes nothing")
    func otherNotificationActionsIgnored() {
        let registrar = FakeLoginItemRegistrar()
        let controller = makeController(registrar: registrar)

        controller.handleNotificationAction(UNNotificationDismissActionIdentifier)
        controller.handleNotificationAction(UNNotificationDefaultActionIdentifier)

        #expect(registrar.registerCount == 0)
        #expect(defaults.object(forKey: "wantsLaunchAtLogin") == nil)
    }
}
