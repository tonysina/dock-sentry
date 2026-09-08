import AppKit
import SwiftUI

/// Full menu body for the DockSentry menu bar extra.
///
/// Reads DockMonitor (isDockConnected), ProcessLifecycleController
/// (isDisplayLinkRunning, isAutomationPaused), and LoginItemController
/// (isLoginItemEnabled, isInstalledBuild) from the SwiftUI environment,
/// all injected by DockSentryApp.
struct MenuContentView: View {
    @Environment(DockMonitor.self) private var monitor
    @Environment(ProcessLifecycleController.self) private var lifecycle
    @Environment(LoginItemController.self) private var loginItem

    var body: some View {
        // @Bindable required for Toggle binding — @Environment gives a reference but
        // not a Binding. @Bindable wraps the reference to enable $lifecycle.isAutomationPaused.
        // Must be declared inside body (not as a stored property) because lifecycle is
        // not available until body is evaluated. (Pitfall 1 from RESEARCH.md)
        @Bindable var lifecycle = lifecycle
        @Bindable var loginItem = loginItem

        // 1. Status line — non-clickable. Text in .menu style MenuBarExtra is
        //    non-interactive by default; no special modifier needed.
        Text(statusText)
            .foregroundStyle(.secondary)

        // 1a. Warning line — only shown when a launch/quit didn't complete as expected.
        //     Doesn't touch the locked "Dock connected • DL running" status format above.
        if let warning = lifecycle.statusWarning {
            Text("⚠️ \(warning)")
                .foregroundStyle(.orange)
        }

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

        // 8. Launch at Login toggle — hidden in dev builds (any build not in /Applications).
        //    CONTEXT.md locked decision: toggle hidden (not disabled) in non-installed builds.
        //    Uses manual Binding because isLoginItemEnabled is a computed property —
        //    SwiftUI cannot auto-generate a Binding for computed properties.
        //    The set closure calls setLoginItem(enabled:) which handles SMAppService + UserDefaults.
        if loginItem.isInstalledBuild {
            Toggle("Launch at Login", isOn: Binding(
                get: { loginItem.isLoginItemEnabled },
                set: { loginItem.setLoginItem(enabled: $0) }
            ))
        }

        // 9. Separator
        Divider()

        // 10. Quit DockSentry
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
