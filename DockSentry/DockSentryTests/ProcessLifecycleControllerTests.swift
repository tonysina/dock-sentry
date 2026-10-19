import Testing

@Suite("ProcessLifecycleController")
@MainActor
struct ProcessLifecycleControllerTests {

    /// Delays are the behaviour of the *system*, not of this controller — zeroing them keeps
    /// the suite fast without changing which branch runs. The debounce-cancellation test below
    /// stays deterministic regardless: it cancels within the same main-actor turn, before the
    /// scheduled task ever gets to run.
    private func makeController(_ fake: FakeDisplayLinkController) -> ProcessLifecycleController {
        ProcessLifecycleController(controller: fake, relaunchDelay: .zero, terminationGrace: .zero)
    }

    /// Consumes the startup guard so the following calls are treated as real transitions.
    private func pastStartup(_ lifecycle: ProcessLifecycleController, dockPresent: Bool) {
        if dockPresent { lifecycle.dockConnected() } else { lifecycle.dockDisconnected() }
    }

    // MARK: - Startup Guard

    @Test("First event with the dock present records state without relaunching")
    func startupWithDockPresent() async {
        let fake = FakeDisplayLinkController(running: [111])
        let lifecycle = makeController(fake)

        lifecycle.dockConnected()

        #expect(lifecycle.isDisplayLinkRunning)
        #expect(fake.launchCount == 0)
        #expect(lifecycle.pendingRelaunchTask == nil)
    }

    @Test("First event with the dock present launches DisplayLink if it isn't running")
    func startupWithDockPresentLaunches() async {
        let fake = FakeDisplayLinkController()
        let lifecycle = makeController(fake)

        lifecycle.dockConnected()
        await lifecycle.pendingRelaunchTask?.value

        #expect(fake.launchCount == 1)
        #expect(lifecycle.isDisplayLinkRunning)
    }

    @Test("First event with the dock absent records state without terminating")
    func startupWithDockAbsent() async {
        // The user may have deliberately launched DisplayLink without the dock attached.
        let fake = FakeDisplayLinkController(running: [111])
        let lifecycle = makeController(fake)

        lifecycle.dockDisconnected()
        await lifecycle.pendingTerminationTask?.value

        #expect(lifecycle.isDisplayLinkRunning)
        #expect(fake.terminateCount == 0)
    }

    // MARK: - External Launch/Quit

    @Test("DisplayLink started or quit outside DockSentry is reflected in the menu state")
    func externalLaunchAndQuitAreTracked() {
        let fake = FakeDisplayLinkController()
        let lifecycle = makeController(fake)
        pastStartup(lifecycle, dockPresent: true)
        #expect(!lifecycle.isDisplayLinkRunning)

        fake.running = [111]
        fake.runningInstancesChanged?()
        #expect(lifecycle.isDisplayLinkRunning)

        fake.running = []
        fake.runningInstancesChanged?()
        #expect(!lifecycle.isDisplayLinkRunning)
    }

    // MARK: - Relaunch Debounce

    @Test("A real reconnect launches DisplayLink")
    func reconnectLaunches() async {
        let fake = FakeDisplayLinkController()
        let lifecycle = makeController(fake)
        pastStartup(lifecycle, dockPresent: false)

        lifecycle.dockConnected()
        await lifecycle.pendingRelaunchTask?.value

        #expect(fake.launchCount == 1)
        #expect(lifecycle.isDisplayLinkRunning)
        #expect(lifecycle.statusWarning == nil)
    }

    @Test("Disconnecting inside the debounce window cancels the relaunch")
    func disconnectInsideDebounceCancelsRelaunch() async {
        let fake = FakeDisplayLinkController(running: [111])
        let lifecycle = makeController(fake)
        pastStartup(lifecycle, dockPresent: false)

        lifecycle.dockConnected()
        // dockDisconnected() clears the handle, so grab it while it exists.
        let relaunch = lifecycle.pendingRelaunchTask
        lifecycle.dockDisconnected()

        await relaunch?.value
        await lifecycle.pendingTerminationTask?.value

        #expect(fake.launchCount == 0)
        #expect(fake.terminateCount == 1)
        #expect(!lifecycle.isDisplayLinkRunning)
    }

    @Test("Disconnecting while a launch is in flight quits DisplayLink once the launch lands")
    func disconnectDuringLaunchQuitsAfterwards() async {
        let fake = FakeDisplayLinkController()
        fake.holdsLaunch = true
        let lifecycle = makeController(fake)

        lifecycle.dockConnected()  // startup with the dock present: launches with no debounce
        let launch = lifecycle.pendingRelaunchTask
        while fake.launchCount == 0 { await Task.yield() }

        // Nothing is running yet, so the disconnect's own quit is a no-op.
        lifecycle.dockDisconnected()
        await lifecycle.pendingTerminationTask?.value

        fake.finishLaunch()
        await launch?.value
        await lifecycle.pendingTerminationTask?.value

        #expect(fake.running.isEmpty)
        #expect(fake.terminateCount == 1)
        #expect(!lifecycle.isDisplayLinkRunning)
    }

    @Test("A second connect replaces the pending relaunch rather than stacking one")
    func reconnectReplacesPendingRelaunch() async {
        let fake = FakeDisplayLinkController()
        let lifecycle = makeController(fake)
        pastStartup(lifecycle, dockPresent: false)

        lifecycle.dockConnected()
        let first = lifecycle.pendingRelaunchTask
        lifecycle.dockConnected()
        await first?.value
        await lifecycle.pendingRelaunchTask?.value

        #expect(fake.launchCount == 1)
    }

    // MARK: - Pause Suppression

    @Test("Paused automation suppresses both directions")
    func pauseSuppressesAutomation() async {
        let fake = FakeDisplayLinkController(running: [111])
        let lifecycle = makeController(fake)
        pastStartup(lifecycle, dockPresent: false)
        lifecycle.isAutomationPaused = true

        lifecycle.dockConnected()
        #expect(lifecycle.pendingRelaunchTask == nil)

        lifecycle.dockDisconnected()
        await lifecycle.pendingTerminationTask?.value
        #expect(fake.terminateCount == 0)
        #expect(fake.launchCount == 0)
    }

    @Test("Manual controls still work while paused")
    func manualControlsIgnorePause() async {
        let fake = FakeDisplayLinkController(running: [111])
        let lifecycle = makeController(fake)
        lifecycle.isAutomationPaused = true

        lifecycle.manualQuit()
        await lifecycle.pendingTerminationTask?.value
        #expect(fake.terminateCount == 1)

        await lifecycle.manualLaunch()
        #expect(fake.launchCount == 1)
    }

    // MARK: - Termination Escalation

    @Test("A cooperative process stops at stage one")
    func terminationStopsAtTerminate() async {
        let fake = FakeDisplayLinkController(running: [111])
        fake.diesAt = .terminate
        let lifecycle = makeController(fake)

        lifecycle.manualQuit()
        await lifecycle.pendingTerminationTask?.value

        #expect(fake.terminateCount == 1)
        #expect(fake.forceTerminateCount == 0)
        #expect(fake.killCount == 0)
        #expect(!lifecycle.isDisplayLinkRunning)
        #expect(lifecycle.statusWarning == nil)
        #expect(fake.bootoutCount == 1)
    }

    @Test("A process ignoring the quit request is force-terminated")
    func terminationEscalatesToForce() async {
        let fake = FakeDisplayLinkController(running: [111])
        fake.diesAt = .forceTerminate
        let lifecycle = makeController(fake)

        lifecycle.manualQuit()
        await lifecycle.pendingTerminationTask?.value

        #expect(fake.terminateCount == 1)
        #expect(fake.forceTerminateCount == 1)
        #expect(fake.killCount == 0)
        #expect(!lifecycle.isDisplayLinkRunning)
        #expect(lifecycle.statusWarning == nil)
    }

    @Test("A suspended process surviving forceTerminate is escalated to SIGKILL")
    func terminationEscalatesToSIGKILL() async {
        // forceTerminate() is not SIGKILL: a SIGSTOPped user agent survives it and dies only
        // to kill(2). That is the whole reason for the third stage.
        let fake = FakeDisplayLinkController(running: [111])
        fake.diesAt = .kill
        let lifecycle = makeController(fake)

        lifecycle.manualQuit()
        await lifecycle.pendingTerminationTask?.value

        #expect(fake.terminateCount == 1)
        #expect(fake.forceTerminateCount == 1)
        #expect(fake.killCount == 1)
        #expect(!lifecycle.isDisplayLinkRunning)
        #expect(lifecycle.statusWarning == nil)
    }

    @Test("A process that survives everything is reported, not assumed dead")
    func wedgedProcessIsReported() async {
        let fake = FakeDisplayLinkController(running: [111])
        fake.diesAt = .never
        let lifecycle = makeController(fake)

        lifecycle.manualQuit()
        await lifecycle.pendingTerminationTask?.value

        #expect(fake.killCount == 1)
        #expect(lifecycle.isDisplayLinkRunning)
        #expect(lifecycle.statusWarning == "DisplayLink Manager would not quit — may need to be force-quit manually")
    }

    @Test("Every running instance is escalated, not just the first")
    func allInstancesAreTerminated() async {
        let fake = FakeDisplayLinkController(running: [111, 222])
        fake.diesAt = .kill
        let lifecycle = makeController(fake)

        lifecycle.manualQuit()
        await lifecycle.pendingTerminationTask?.value

        #expect(fake.terminateCount == 2)
        #expect(fake.forceTerminateCount == 2)
        #expect(fake.killCount == 2)
        #expect(!lifecycle.isDisplayLinkRunning)
    }

    @Test("Quitting an already-stopped process clears a stale warning and skips bootout")
    func terminateWhenAlreadyStopped() async {
        let fake = FakeDisplayLinkController(running: [])
        let lifecycle = makeController(fake)
        lifecycle.statusWarning = "DisplayLink Manager would not quit — may need to be force-quit manually"

        lifecycle.manualQuit()
        await lifecycle.pendingTerminationTask?.value

        #expect(!lifecycle.isDisplayLinkRunning)
        #expect(lifecycle.statusWarning == nil)
        #expect(fake.terminateCount == 0)
        #expect(fake.bootoutCount == 0)
    }

    // MARK: - XPC Bootout

    @Test("A failed bootout surfaces a warning")
    func bootoutFailureWarns() async {
        let fake = FakeDisplayLinkController(running: [111])
        fake.bootoutOutcome = .failed(reason: "unexpected exit status 5")
        let lifecycle = makeController(fake)

        lifecycle.manualQuit()
        await lifecycle.pendingTerminationTask?.value

        #expect(lifecycle.statusWarning == "DisplayLink's background helper (XpcService) didn't stop cleanly")
    }

    @Test("A service that was never loaded is not a failure")
    func bootoutNotLoadedIsFine() async {
        let fake = FakeDisplayLinkController(running: [111])
        fake.bootoutOutcome = .notLoaded
        let lifecycle = makeController(fake)

        lifecycle.manualQuit()
        await lifecycle.pendingTerminationTask?.value

        #expect(lifecycle.statusWarning == nil)
    }

    // MARK: - Launch Failures

    @Test("A missing DisplayLink install is named in the warning")
    func launchWithMissingBundle() async {
        let fake = FakeDisplayLinkController()
        fake.launchOutcome = .bundleNotFound
        let lifecycle = makeController(fake)

        await lifecycle.manualLaunch()

        #expect(!lifecycle.isDisplayLinkRunning)
        #expect(lifecycle.statusWarning == "DisplayLink Manager not found in /Applications")
    }

    @Test("Any other launch failure warns without claiming success")
    func launchFailureWarns() async {
        let fake = FakeDisplayLinkController()
        fake.launchOutcome = .failed(reason: "the operation could not be completed")
        let lifecycle = makeController(fake)

        await lifecycle.manualLaunch()

        #expect(!lifecycle.isDisplayLinkRunning)
        #expect(lifecycle.statusWarning == "DisplayLink Manager failed to launch")
    }

    @Test("A successful launch clears a previous warning")
    func successfulLaunchClearsWarning() async {
        let fake = FakeDisplayLinkController()
        let lifecycle = makeController(fake)
        lifecycle.statusWarning = "DisplayLink Manager failed to launch"

        await lifecycle.manualLaunch()

        #expect(lifecycle.isDisplayLinkRunning)
        #expect(lifecycle.statusWarning == nil)
    }
}
