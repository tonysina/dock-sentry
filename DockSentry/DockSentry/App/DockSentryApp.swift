import SwiftUI
import UserNotifications

@main
struct DockSentryApp: App {
    let monitor: DockMonitor
    let lifecycleController: ProcessLifecycleController
    let loginItemController: LoginItemController

    init() {
        let m = DockMonitor()
        let lc = ProcessLifecycleController()
        let lic = LoginItemController()
        self.monitor = m
        self.lifecycleController = lc
        self.loginItemController = lic

        // Assign delegate BEFORE the async block — Pitfall 4 from RESEARCH.md:
        // Setting the delegate inside the async block risks missing notification responses
        // if a notification fires before the assignment completes.
        UNUserNotificationCenter.current().delegate = lic

        // Defer startup side-effects to after the run loop begins.
        // Order is critical: duplicate guard first, then reconcile, then path/first-run checks,
        // then IOKit start, then observation loop.
        DispatchQueue.main.async {
            LoginItemController.exitIfDuplicateInstance()  // 1. Kill duplicate instance first
            lic.reconcileOnLaunch()                        // 2. Sync stored preference with actual SMAppService status
            lic.checkInstallPath()                         // 3. One-time non-/Applications alert (if applicable)
            lic.checkFirstRun()                            // 4. One-time welcome notification (if applicable)
            m.start()                                      // 5. IOKit monitoring (existing)
            startObserving(monitor: m, controller: lc)    // 6. Observation loop (existing)
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environment(monitor)
                .environment(lifecycleController)
                .environment(loginItemController)
        } label: {
            Image(systemName: monitor.isDockConnected
                  ? "bolt.horizontal.fill"
                  : "bolt.horizontal")
                .renderingMode(.template)
                .accessibilityLabel(monitor.isDockConnected ? "Dock connected" : "Dock absent")
        }
        .menuBarExtraStyle(.menu)
    }
}

/// Non-SwiftUI observation of DockMonitor.isDockConnected.
/// Uses recursive withObservationTracking: registers, fires once on change, re-registers.
/// @MainActor ensures all ProcessLifecycleController calls happen on the main actor.
@MainActor
func startObserving(monitor: DockMonitor, controller: ProcessLifecycleController) {
    withObservationTracking {
        _ = monitor.isDockConnected  // register tracking
    } onChange: {
        Task { @MainActor in
            if monitor.isDockConnected {
                controller.dockConnected()
            } else {
                controller.dockDisconnected()
            }
            // Re-register for the next change
            startObserving(monitor: monitor, controller: controller)
        }
    }
}
