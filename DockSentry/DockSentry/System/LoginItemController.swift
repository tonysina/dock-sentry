import SwiftUI
import ServiceManagement
@preconcurrency import UserNotifications
import AppKit
import CoreServices
import OSLog

// MARK: - LoginItemController
//
// @Observable @MainActor class owning all Phase 4 system integration logic:
//   - SMAppService login item registration / status
//   - Duplicate-instance prevention
//   - Non-/Applications install alert
//   - First-run welcome notification
//   - Login-start detection
//
// CRITICAL ORDERING NOTE (Pitfall 4 from RESEARCH.md):
//   The caller (DockSentryApp.init) must assign:
//     UNUserNotificationCenter.current().delegate = loginItemController
//   BEFORE the DispatchQueue.main.async block, not inside it.
//   Setting the delegate inside the async block risks missing notification responses
//   if a notification fires before the assignment completes.
//
// The two things that make this untestable by hand — SMAppService (which only works from an
// installed build) and the install-location check itself — are injected, so registration,
// reconciliation and the welcome notification's action button can be exercised directly.

@Observable
@MainActor
final class LoginItemController: NSObject, UNUserNotificationCenterDelegate {

    /// Action identifier on the welcome notification's "Enable Launch at Login" button.
    /// nonisolated: referenced from the @Sendable notification-authorization callback below.
    nonisolated static let enableLaunchAtLoginActionID = "ENABLE_LAUNCH_AT_LOGIN"
    nonisolated static let welcomeCategoryID = "WELCOME"

    private static let wantsLaunchAtLoginKey = "wantsLaunchAtLogin"
    private static let hasShownInstallAlertKey = "hasShownInstallAlert"
    private static let hasShownWelcomeKey = "hasShownWelcome"

    @ObservationIgnored private let logger = Logger(subsystem: "io.docksentry", category: "system")
    @ObservationIgnored private let registrar: any LoginItemRegistering
    @ObservationIgnored private let defaults: UserDefaults

    /// True when the app bundle is located under /Applications or ~/Applications.
    /// Stored rather than computed so tests can stand in for an installed build.
    @ObservationIgnored let isInstalledBuild: Bool

    init(
        registrar: any LoginItemRegistering = SMAppServiceRegistrar(),
        defaults: UserDefaults = .standard,
        isInstalledBuild: Bool = LoginItemController.bundleIsInInstallLocation()
    ) {
        self.registrar = registrar
        self.defaults = defaults
        self.isInstalledBuild = isInstalledBuild
        super.init()
    }

    /// Bundle URL is resolved through symlinks to handle drag-install edge cases.
    nonisolated static func bundleIsInInstallLocation() -> Bool {
        let path = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        let systemApps = "/Applications"
        let userApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications").path
        return path.hasPrefix(systemApps + "/") || path.hasPrefix(userApps + "/")
    }

    // MARK: - SMAppService: Live Status

    /// Computed from live SMAppService status — never stored as mutable var.
    /// Callers should gate display on `isInstalledBuild` (toggle hidden in dev builds).
    var isLoginItemEnabled: Bool {
        registrar.status == .enabled
    }

    // MARK: - SMAppService: Register / Unregister

    /// Enable or disable the login item via SMAppService.
    ///
    /// - Gates `register()` on `isInstalledBuild` — SMAppService silently fails (or throws
    ///   `.notFound`) when the app is not in /Applications or ~/Applications (Pitfall 1).
    /// - On failure, logs at `.error` level — no alert is shown. The computed
    ///   `isLoginItemEnabled` will self-correct the UI by re-reading the live status.
    /// - `.requiresApproval` status: Keep toggle visually on. macOS shows its own system
    ///   notification prompting the user to approve in System Settings > General > Login Items.
    ///   No additional DockSentry UX is needed.
    /// - Persists intent to UserDefaults so `reconcileOnLaunch()` can re-register if the
    ///   system status diverges (e.g., after an OS or app update).
    func setLoginItem(enabled: Bool) {
        guard isInstalledBuild else {
            logger.warning("setLoginItem(enabled:) called on non-installed build — skipping SMAppService call")
            return
        }
        do {
            if enabled {
                try registrar.register()
            } else {
                try registrar.unregister()
            }
        } catch {
            logger.error("SMAppService \(enabled ? "register" : "unregister") failed: \(error.localizedDescription)")
            // Do NOT present an alert — computed isLoginItemEnabled re-reads live status.
            // Intent is persisted below regardless, so reconcileOnLaunch() can retry on the
            // next cold launch.
        }
        defaults.set(enabled, forKey: Self.wantsLaunchAtLoginKey)
    }

    // MARK: - SMAppService: Launch Reconciliation

    /// Re-registers the login item on launch if UserDefaults says "on" but actual
    /// SMAppService status disagrees. Handles cases where the user updated macOS or
    /// the app, which can reset the BTM registration.
    ///
    /// Only runs if `isInstalledBuild` — no point reconciling on dev/DerivedData builds.
    func reconcileOnLaunch() {
        guard isInstalledBuild else { return }
        guard defaults.bool(forKey: Self.wantsLaunchAtLoginKey) else { return }
        guard registrar.status != .enabled else { return }
        logger.info("reconcileOnLaunch: preference is 'on' but SMAppService status is not .enabled — re-registering")
        try? registrar.register()
    }

    // MARK: - Duplicate Instance Guard

    /// Terminates this instance silently if another DockSentry process is already running.
    ///
    /// Must be called early in `DockSentryApp.init()` before any UI or side-effects.
    /// Marked `static` and `nonisolated` so it can be called before @MainActor isolation
    /// is established (specifically, inside the sync portion of DockSentryApp.init).
    nonisolated static func exitIfDuplicateInstance() {
        let bundleID = Bundle.main.bundleIdentifier ?? "io.docksentry"
        let others = NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier == bundleID && $0 != NSRunningApplication.current
        }
        if !others.isEmpty {
            // Callers guarantee main-thread execution (DockSentryApp.init's main-queue block).
            // assumeIsolated keeps this synchronous: hopping via Task would let the rest of
            // that block's startup side-effects run before the duplicate actually exits.
            MainActor.assumeIsolated {
                NSApp.terminate(nil)
            }
        }
    }

    // MARK: - Install Path Check

    /// Shows a one-time, non-blocking NSAlert if the app is not in /Applications.
    ///
    /// - Guarded by `"hasShownInstallAlert"` UserDefaults key (separate from the welcome
    ///   notification flag) so this alert shows once per install location, not per app
    ///   lifetime (Pitfall 5 from RESEARCH.md).
    /// - Includes a "Reveal in Finder" button that opens /Applications in Finder.
    /// - App continues running normally beneath the alert.
    func checkInstallPath() {
        guard !isInstalledBuild else { return }
        guard !defaults.bool(forKey: Self.hasShownInstallAlertKey) else { return }
        defaults.set(true, forKey: Self.hasShownInstallAlertKey)

        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "DockSentry should be in /Applications"
            alert.informativeText = "Move DockSentry to the Applications folder for full functionality. Launch at Login is only available for installed builds."
            alert.alertStyle = .informational
            alert.addButton(withTitle: "Reveal in Finder")  // .alertFirstButtonReturn
            alert.addButton(withTitle: "Continue Anyway")   // .alertSecondButtonReturn
            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications"))
            }
        }
    }

    // MARK: - First-Run Welcome Notification

    /// Schedules the welcome notification on first manual launch from /Applications.
    ///
    /// Two independent gates (Pitfall 3 from RESEARCH.md):
    ///   1. `isInstalledBuild` — dev builds never trigger welcome UX
    ///   2. `!launchedAsLoginItem()` — suppressed on login-start launches (boot, auto-login)
    ///   3. `!UserDefaults.bool(forKey: "hasShownWelcome")` — fires exactly once
    func checkFirstRun() {
        guard isInstalledBuild else { return }
        guard !launchedAsLoginItem() else { return }
        guard !defaults.bool(forKey: Self.hasShownWelcomeKey) else { return }
        defaults.set(true, forKey: Self.hasShownWelcomeKey)
        scheduleWelcomeNotification()
    }

    /// Detects whether the app was launched by the login item mechanism.
    ///
    /// Uses NSAppleEventManager to inspect the launch Apple Event.
    /// `kAELaunchedAsLogInItem` is a CoreServices constant; if unavailable in a given
    /// toolchain configuration, we fall back to the raw FourCharCode value 0x6c676974
    /// (verified value for keyAELaunchedAsLogInItem from CoreServices headers).
    private func launchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        guard event.eventID == kAEOpenApplication else { return false }
        let launchAsLoginItemCode: AEKeyword = keyAELaunchedAsLogInItem
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == launchAsLoginItemCode
    }

    /// Requests notification permission and schedules the one-time welcome notification
    /// with an "Enable Launch at Login" action button.
    ///
    /// Notification copy (exact per CONTEXT.md): "DockSentry is here. And DockSentry knows."
    /// The category identifier "WELCOME" and action identifier "ENABLE_LAUNCH_AT_LOGIN"
    /// are handled in `handleNotificationAction(_:)`.
    private func scheduleWelcomeNotification() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
            guard let self else { return }
            if let error {
                self.logger.error("Notification authorization error: \(error.localizedDescription)")
            }
            guard granted else {
                self.logger.info("Notification permission denied — welcome notification not scheduled")
                return
            }

            // Define the action button
            let enableAction = UNNotificationAction(
                identifier: LoginItemController.enableLaunchAtLoginActionID,
                title: "Enable Launch at Login",
                options: .foreground
            )
            // Register the category so the action button appears
            let category = UNNotificationCategory(
                identifier: LoginItemController.welcomeCategoryID,
                actions: [enableAction],
                intentIdentifiers: [],
                options: []
            )
            // Re-acquire rather than capturing `center`: UNUserNotificationCenter is not
            // Sendable, and this completion handler is @Sendable. current() is the same
            // shared instance.
            UNUserNotificationCenter.current().setNotificationCategories([category])

            // Build notification content
            let content = UNMutableNotificationContent()
            content.title = "DockSentry is here. And DockSentry knows."
            content.categoryIdentifier = LoginItemController.welcomeCategoryID

            // 1-second delay ensures the category is fully registered before the
            // notification fires, preventing the action button from being missing.
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
            let request = UNNotificationRequest(
                identifier: "welcome",
                content: content,
                trigger: trigger
            )
            UNUserNotificationCenter.current().add(request) { [weak self] error in
                if let error {
                    self?.logger.error("Failed to schedule welcome notification: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// Handles notification action responses.
    ///
    /// nonisolated to match the protocol requirement — a @MainActor-isolated conformance
    /// crosses actor boundaries and is an error under the Swift 6 language mode. The decision
    /// itself lives in `handleNotificationAction(_:)`, which takes the identifier rather than
    /// the response so it can be called directly without fabricating a UNNotificationResponse.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let identifier = response.actionIdentifier
        Task { @MainActor in
            self.handleNotificationAction(identifier)
        }
        completionHandler()
    }

    /// When the user taps "Enable Launch at Login" on the welcome notification, registers via
    /// SMAppService. Any other action identifier is ignored.
    func handleNotificationAction(_ identifier: String) {
        guard identifier == Self.enableLaunchAtLoginActionID else { return }
        setLoginItem(enabled: true)
    }
}
