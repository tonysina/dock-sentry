import Foundation

/// One running instance of DisplayLink Manager's user agent, identified by pid.
struct RunningApp: Sendable, Hashable {
    let processIdentifier: pid_t
}

/// Result of asking the workspace to open DisplayLink Manager.
enum LaunchOutcome: Sendable, Equatable {
    case launched(pid: pid_t)
    /// The .app bundle isn't where we expect it — almost always "not installed".
    case bundleNotFound
    case failed(reason: String)
}

/// Result of booting out DisplayLink's XPC service.
enum BootoutOutcome: Sendable, Equatable {
    case removed
    /// Service wasn't loaded — already gone, which is the desired end state.
    case notLoaded
    case failed(reason: String)
}

/// Everything `ProcessLifecycleController` needs from the system, narrowed to a surface a
/// fake can stand in for: process lookup, the three termination stages, launching, and the
/// XPC bootout. The escalation policy, the debounce, the startup guard and the warning text
/// stay in the controller, where they can be tested without a real DisplayLink install.
@MainActor
protocol DisplayLinkControlling {
    /// Instances of DisplayLink Manager's user agent running right now.
    func runningInstances() -> [RunningApp]

    /// Calls `handler` whenever the set of running apps may have changed, including launches
    /// and quits that DockSentry didn't cause.
    func onRunningInstancesChange(_ handler: @escaping @MainActor () -> Void)

    /// Stage 1: polite quit request. Returns whether the request was delivered — not whether
    /// the process exited, which the caller verifies separately.
    func requestTerminate(_ app: RunningApp) -> Bool

    /// Stage 2: force quit. Stronger than `requestTerminate`, still weaker than SIGKILL.
    func forceTerminate(_ app: RunningApp) -> Bool

    /// Stage 3: `kill(pid, SIGKILL)`. Returns false if the signal could not be sent.
    func sendKillSignal(to app: RunningApp) -> Bool

    func launch() async -> LaunchOutcome

    /// DisplayLink's XpcService has keepalive and does not auto-clean when the user agent
    /// exits, so it is booted out explicitly.
    func bootoutXPCService() -> BootoutOutcome
}
