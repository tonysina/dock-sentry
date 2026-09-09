import Testing

@Suite("DockMonitor")
@MainActor
struct DockMonitorTests {

    /// Wires a monitor to a fake watcher and starts it, returning once `start()` has settled.
    private func startedMonitor(
        watcher: FakeUSBDeviceWatcher,
        maxRegistrationAttempts: Int = 3,
        onRegistrationFailure: (@MainActor () -> Void)? = nil
    ) async -> (DockMonitor, ConnectionEventRecorder) {
        let recorder = ConnectionEventRecorder()
        let monitor = DockMonitor(
            watcher: watcher,
            maxRegistrationAttempts: maxRegistrationAttempts,
            // Retries are the behaviour under test, not the wait between them.
            registrationRetryDelay: .zero,
            onRegistrationFailure: onRegistrationFailure
        )
        monitor.onConnectionChange = { recorder.record($0) }
        monitor.start()
        await monitor.startTask?.value
        return (monitor, recorder)
    }

    // MARK: - Launch Snapshot

    @Test("Dock already attached at launch is detected")
    func dockPresentAtLaunch() async {
        let watcher = FakeUSBDeviceWatcher(devicesAtLaunch: [.dockInterface(1), .otherDevice(2)])
        let (monitor, recorder) = await startedMonitor(watcher: watcher)

        #expect(monitor.isDockConnected)
        #expect(recorder.events == [true])
    }

    @Test("Dock absent at launch still fires the one-time initial event")
    func dockAbsentAtLaunch() async {
        // The startup guard in ProcessLifecycleController depends on this event arriving even
        // though the value matches isDockConnected's default.
        let watcher = FakeUSBDeviceWatcher(devicesAtLaunch: [.otherDevice(2)])
        let (monitor, recorder) = await startedMonitor(watcher: watcher)

        #expect(!monitor.isDockConnected)
        #expect(recorder.events == [false])
    }

    // MARK: - Single Interface

    @Test("Connect then disconnect")
    func connectThenDisconnect() async {
        let watcher = FakeUSBDeviceWatcher()
        let (monitor, recorder) = await startedMonitor(watcher: watcher)

        watcher.emitConnect([.dockInterface(1)])
        #expect(monitor.isDockConnected)

        watcher.emitDisconnect([.removal(1)])
        #expect(!monitor.isDockConnected)
        #expect(recorder.events == [false, true, false])
    }

    @Test("Another vendor's device is ignored in both directions")
    func nonDockTrafficIgnored() async {
        let watcher = FakeUSBDeviceWatcher()
        let (monitor, recorder) = await startedMonitor(watcher: watcher)

        watcher.emitConnect([.otherDevice(9)])
        #expect(!monitor.isDockConnected)

        watcher.emitConnect([.dockInterface(1)])
        // Unrelated USB devices terminate constantly; none of them are a dock disconnect.
        watcher.emitDisconnect([.removal(9)])
        #expect(monitor.isDockConnected)
        #expect(recorder.events == [false, true])
    }

    // MARK: - Multi-Interface Tracking

    @Test("A dock exposing two interfaces reports one connect")
    func multiInterfaceConnectIsOneEvent() async {
        let watcher = FakeUSBDeviceWatcher()
        let (monitor, recorder) = await startedMonitor(watcher: watcher)

        watcher.emitConnect([.dockInterface(1), .dockInterface(2)])
        #expect(monitor.isDockConnected)
        #expect(recorder.events == [false, true])
    }

    @Test("A second interface arriving later is not a second connect")
    func secondInterfaceArrivingLater() async {
        let watcher = FakeUSBDeviceWatcher()
        let (monitor, recorder) = await startedMonitor(watcher: watcher)

        watcher.emitConnect([.dockInterface(1)])
        watcher.emitConnect([.dockInterface(2)])
        #expect(monitor.isDockConnected)
        #expect(recorder.events == [false, true])
    }

    @Test("Losing one interface of two is not a disconnect")
    func partialDisconnectHoldsConnectedState() async {
        let watcher = FakeUSBDeviceWatcher()
        let (monitor, recorder) = await startedMonitor(watcher: watcher)
        watcher.emitConnect([.dockInterface(1), .dockInterface(2)])

        watcher.emitDisconnect([.removal(1)])
        #expect(monitor.isDockConnected)
        #expect(recorder.events == [false, true])

        watcher.emitDisconnect([.removal(2)])
        #expect(!monitor.isDockConnected)
        #expect(recorder.events == [false, true, false])
    }

    @Test("Both interfaces going away at once is a single disconnect")
    func simultaneousFullDisconnect() async {
        let watcher = FakeUSBDeviceWatcher()
        let (monitor, recorder) = await startedMonitor(watcher: watcher)
        watcher.emitConnect([.dockInterface(1), .dockInterface(2)])

        watcher.emitDisconnect([.removal(1), .removal(2)])
        #expect(!monitor.isDockConnected)
        #expect(recorder.events == [false, true, false])
    }

    @Test("Multi-interface dock present at launch seeds the tracked set")
    func multiInterfaceDockAtLaunch() async {
        // The launch snapshot has to record every interface, not just presence — otherwise the
        // first removal looks like the whole dock leaving.
        let watcher = FakeUSBDeviceWatcher(devicesAtLaunch: [.dockInterface(1), .dockInterface(2)])
        let (monitor, recorder) = await startedMonitor(watcher: watcher)

        watcher.emitDisconnect([.removal(1)])
        #expect(monitor.isDockConnected)

        watcher.emitDisconnect([.removal(2)])
        #expect(!monitor.isDockConnected)
        #expect(recorder.events == [true, false])
    }

    @Test("Rapid disconnect then reconnect reports both transitions")
    func rapidDisconnectReconnect() async {
        let watcher = FakeUSBDeviceWatcher(devicesAtLaunch: [.dockInterface(1)])
        let (monitor, recorder) = await startedMonitor(watcher: watcher)

        watcher.emitDisconnect([.removal(1)])
        watcher.emitConnect([.dockInterface(1)])
        #expect(monitor.isDockConnected)
        #expect(recorder.events == [true, false, true])
    }

    // MARK: - Registration Retry

    @Test("Registration retries and succeeds on the third attempt")
    func registrationSucceedsAfterRetries() async {
        let watcher = FakeUSBDeviceWatcher(
            registrationResults: [false, false, true],
            devicesAtLaunch: [.dockInterface(1)]
        )
        var failureCount = 0
        let (monitor, recorder) = await startedMonitor(
            watcher: watcher,
            onRegistrationFailure: { failureCount += 1 }
        )

        #expect(watcher.registrationAttempts == 3)
        #expect(failureCount == 0)
        #expect(monitor.isDockConnected)
        #expect(recorder.events == [true])
    }

    @Test("Exhausting every attempt hands off to the failure path exactly once")
    func registrationExhaustionAlerts() async {
        // The real handler is a modal alert followed by NSApp.terminate — this is the path
        // that makes DockSentry unusable if it ever misfires, so it is worth pinning down.
        let watcher = FakeUSBDeviceWatcher(registrationResults: [false, false, false])
        var failureCount = 0
        let (monitor, recorder) = await startedMonitor(
            watcher: watcher,
            onRegistrationFailure: { failureCount += 1 }
        )

        #expect(watcher.registrationAttempts == 3)
        #expect(failureCount == 1)
        // No launch snapshot was taken, so nothing was reported to the lifecycle controller.
        #expect(!monitor.isDockConnected)
        #expect(recorder.events.isEmpty)
    }

    @Test("Attempt count is configurable and respected")
    func registrationAttemptCountRespected() async {
        let watcher = FakeUSBDeviceWatcher(registrationResults: [false, false, false, false, false])
        var failureCount = 0
        _ = await startedMonitor(
            watcher: watcher,
            maxRegistrationAttempts: 5,
            onRegistrationFailure: { failureCount += 1 }
        )

        #expect(watcher.registrationAttempts == 5)
        #expect(failureCount == 1)
    }
}
