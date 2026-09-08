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

        // Wire DockMonitor's connection-change callback directly to the lifecycle controller.
        // Fired from the same MainActor hop that mutates isDockConnected (see DockMonitor),
        // so there's no gap where a rapid disconnect-then-reconnect could get dropped —
        // unlike the external observer loop this replaces.
        m.onConnectionChange = { [weak lc] connected in
            if connected {
                lc?.dockConnected()
            } else {
                lc?.dockDisconnected()
            }
        }

        // Defer startup side-effects to after the run loop begins.
        // Order is critical: duplicate guard first, then reconcile, then path/first-run checks,
        // then IOKit start (which fires onConnectionChange once queryInitialState resolves).
        DispatchQueue.main.async {
            LoginItemController.exitIfDuplicateInstance()  // 1. Kill duplicate instance first
            lic.reconcileOnLaunch()                        // 2. Sync stored preference with actual SMAppService status
            lic.checkInstallPath()                         // 3. One-time non-/Applications alert (if applicable)
            lic.checkFirstRun()                            // 4. One-time welcome notification (if applicable)
            m.start()                                      // 5. IOKit monitoring — triggers onConnectionChange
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
