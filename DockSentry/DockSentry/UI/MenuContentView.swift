import AppKit
import SwiftUI

/// Full menu body for the DockSentry menu bar extra.
///
/// Reads DockMonitor (isDockConnected) and ProcessLifecycleController
/// (isDisplayLinkRunning, isAutomationPaused) from the SwiftUI environment,
/// both injected by DockSentryApp.
struct MenuContentView: View {
    @Environment(DockMonitor.self) private var monitor
    @Environment(ProcessLifecycleController.self) private var lifecycle

    var body: some View {
        // @Bindable required for Toggle binding — @Environment gives a reference but
        // not a Binding. @Bindable wraps the reference to enable $lifecycle.isAutomationPaused.
        // Must be declared inside body (not as a stored property) because lifecycle is
        // not available until body is evaluated. (Pitfall 1 from RESEARCH.md)
        @Bindable var lifecycle = lifecycle

        // 1. Status line — non-clickable. Text in .menu style MenuBarExtra is
        //    non-interactive by default; no special modifier needed.
        Text(statusText)
            .foregroundStyle(.secondary)

        // 2. Separator
        Divider()

        // 3. Launch DisplayLink Manager
        //    Disabled when dock absent (no dock = no reason to launch)
        //    OR when DL is already running (avoid double launch)
        Button("Launch DisplayLink Manager") {
            Task { await lifecycle.manualLaunch() }
        }
        .disabled(!monitor.isDockConnected || lifecycle.isDisplayLinkRunning)

        // 4. Quit DisplayLink Manager
        //    Disabled when DL is already stopped (nothing to quit)
        Button("Quit DisplayLink Manager") {
            lifecycle.manualQuit()
        }
        .disabled(!lifecycle.isDisplayLinkRunning)

        // 5. Separator
        Divider()

        // 6. Pause Automation — Toggle renders as native NSMenuItem with checkmark.
        //    checked (✓) = paused, unchecked = active.
        //    No persistence: state resets to false on app launch (CONTEXT.md locked decision).
        Toggle("Pause Automation", isOn: $lifecycle.isAutomationPaused)

        // 7. Separator
        Divider()

        // 8. Quit DockSentry
        Button("Quit DockSentry") {
            NSApp.terminate(nil)
        }
    }

    /// Compact status text for the non-clickable header.
    /// Four combinations: dock state × DL running state.
    /// Format locked by CONTEXT.md: "Dock connected • DL running" style.
    private var statusText: String {
        let dock = monitor.isDockConnected ? "Dock connected" : "Dock absent"
        let dl = lifecycle.isDisplayLinkRunning ? "DL running" : "DL stopped"
        return "\(dock) • \(dl)"
    }
}
