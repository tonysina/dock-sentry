import SwiftUI

@main
struct DockSentryApp: App {
    let monitor = DockMonitor()

    var body: some Scene {
        MenuBarExtra("DockSentry", systemImage: "externaldrive.connected.to.line.below") {
            Text("DockSentry")
                .padding()
                .onAppear {
                    monitor.start()
                }
        }
        .environment(monitor)
    }
}
