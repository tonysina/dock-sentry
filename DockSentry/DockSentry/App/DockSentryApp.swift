import SwiftUI

@main
struct DockSentryApp: App {
    let monitor: DockMonitor
    let lifecycleController: ProcessLifecycleController

    init() {
        let m = DockMonitor()
        let lc = ProcessLifecycleController()
        self.monitor = m
        self.lifecycleController = lc
        // Defer start() and observation to after the run loop begins.
        // Same pattern as Phase 1 — avoids IOKit timing hazard before SwiftUI scene setup.
        DispatchQueue.main.async {
            m.start()
            startObserving(monitor: m, controller: lc)
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environment(monitor)
                .environment(lifecycleController)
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
