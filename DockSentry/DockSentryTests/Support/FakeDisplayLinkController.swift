import Foundation

/// Stands in for NSRunningApplication / NSWorkspace / launchctl.
///
/// Models the one thing the escalation ladder actually turns on: which stage the process
/// finally dies at. Every stage is recorded so a test can assert both the outcome and that
/// the ladder stopped where it should have.
@MainActor
final class FakeDisplayLinkController: DisplayLinkControlling {
    /// The stage that actually reaps the process.
    enum DiesAt {
        case terminate
        case forceTerminate
        case kill
        /// Survives everything — the wedged-process case.
        case never
    }

    /// Pids alive right now.
    var running: [pid_t]
    var diesAt: DiesAt = .terminate
    var launchOutcome: LaunchOutcome = .launched(pid: 4242)
    var bootoutOutcome: BootoutOutcome = .removed

    private(set) var terminateCount = 0
    private(set) var forceTerminateCount = 0
    private(set) var killCount = 0
    private(set) var launchCount = 0
    private(set) var bootoutCount = 0

    init(running: [pid_t] = []) {
        self.running = running
    }

    func runningInstances() -> [RunningApp] {
        running.map { RunningApp(processIdentifier: $0) }
    }

    /// Stand-in for an outside launch or quit: change `running`, then call this.
    private(set) var runningInstancesChanged: (@MainActor () -> Void)?

    func onRunningInstancesChange(_ handler: @escaping @MainActor () -> Void) {
        runningInstancesChanged = handler
    }

    func requestTerminate(_ app: RunningApp) -> Bool {
        terminateCount += 1
        return reap(app, ifDiesAt: .terminate)
    }

    func forceTerminate(_ app: RunningApp) -> Bool {
        forceTerminateCount += 1
        return reap(app, ifDiesAt: .forceTerminate)
    }

    func sendKillSignal(to app: RunningApp) -> Bool {
        killCount += 1
        return reap(app, ifDiesAt: .kill)
    }

    /// When set, `launch()` suspends until `finishLaunch()` — models openApplication still in flight.
    var holdsLaunch = false
    private var heldLaunch: CheckedContinuation<Void, Never>?

    func finishLaunch() {
        heldLaunch?.resume()
        heldLaunch = nil
    }

    func launch() async -> LaunchOutcome {
        launchCount += 1
        if holdsLaunch {
            await withCheckedContinuation { heldLaunch = $0 }
        }
        if case .launched(let pid) = launchOutcome {
            running = [pid]
        }
        return launchOutcome
    }

    func bootoutXPCService() -> BootoutOutcome {
        bootoutCount += 1
        return bootoutOutcome
    }

    private func reap(_ app: RunningApp, ifDiesAt stage: DiesAt) -> Bool {
        guard diesAt == stage else { return true }
        running.removeAll { $0 == app.processIdentifier }
        return true
    }
}
