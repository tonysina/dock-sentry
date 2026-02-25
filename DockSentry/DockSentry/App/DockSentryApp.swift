import SwiftUI

@main
struct DockSentryApp: App {
    @State private var monitor = DockMonitor()

    var body: some Scene {
        MenuBarExtra("DockSentry", systemImage: "externaldrive.connected.to.line.below") {
            Text("DockSentry")
                .padding()
        }
        .environment(monitor)
        .task {
            monitor.start()
        }
    }
}
