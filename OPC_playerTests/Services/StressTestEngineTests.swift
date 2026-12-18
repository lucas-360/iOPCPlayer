//
//  StressTestEngineTests.swift
//  OPC_playerTests
//
//  Latency histogram, collector and stress model (no server needed)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class StressTestEngineTests: XCTestCase {
    func test_histogram_percentilesAreWithinBucketResolution() {
        var histogram = LatencyHistogram()
        for value in 1...1000 { histogram.record(Double(value) / 10) }   // 0.1 ... 100 ms
        XCTAssertEqual(histogram.total, 1000)
        XCTAssertEqual(histogram.percentile(0.5), 50, accuracy: 50 * 0.05)
        XCTAssertEqual(histogram.percentile(0.95), 95, accuracy: 95 * 0.05)
        XCTAssertEqual(histogram.maxMs, 100)
        XCTAssertEqual(histogram.meanMs, 50.05, accuracy: 0.01)
    }

    func test_histogram_mergeAddsCounts() {
        var a = LatencyHistogram()
        var b = LatencyHistogram()
        a.record(1)
        b.record(200)
        a.merge(b)
        XCTAssertEqual(a.total, 2)
        XCTAssertEqual(a.maxMs, 200)
        XCTAssertEqual(LatencyHistogram().percentile(0.99), 0)
    }

    func test_collector_countsPerSecondAndCapsMessages() {
        let collector = StressTargetCollector(seconds: 3)
        collector.recordOperation(.read, ms: 2, second: 0)
        collector.recordOperation(.browse, ms: 4, second: 1, badResults: 1)
        collector.recordNotifications(5, second: 1)
        for index in 0..<30 { collector.recordError("error \(index)", second: 2) }
        collector.recordOperation(.read, ms: 1, second: 99)   // out of range: counted, not bucketed
        let state = collector.snapshot()
        XCTAssertEqual(state.operations, 3)
        XCTAssertEqual(state.operationsPerSecond[0], 1)
        XCTAssertEqual(state.operationsPerSecond[1], 1)
        XCTAssertEqual(state.badResults, 1)
        XCTAssertEqual(state.notifications, 5)
        XCTAssertEqual(state.notificationsPerSecond[1], 5)
        XCTAssertEqual(state.errors, 30)
        XCTAssertEqual(state.errorsPerSecond[2], 30)
        XCTAssertEqual(state.errorMessages.count, 20)
    }

    func test_collector_sessionGaugeAndLateSessions() {
        let collector = StressTargetCollector(seconds: 10)
        collector.recordConnected(ms: 3, attempt: .initial)
        collector.recordConnectFailed("BadTimeout", second: 0, attempt: .initial)
        var state = collector.snapshot()
        XCTAssertEqual(state.sessionsUp, 1)
        XCTAssertEqual(state.sessionsFailed, 1)
        // The failed one comes up on a retry: late, no longer failed.
        collector.recordConnectFailed("BadTimeout", second: 1, attempt: .lateFirst)
        collector.recordConnected(ms: 3, attempt: .lateFirst)
        state = collector.snapshot()
        XCTAssertEqual(state.sessionsConnected, 2)
        XCTAssertEqual(state.sessionsUp, 2)
        XCTAssertEqual(state.sessionsFailed, 0)
        XCTAssertEqual(state.sessionsLate, 1)
        XCTAssertEqual(state.errors, 2)
        // A drop lowers the gauge, the reconnect raises it again.
        collector.recordDisconnect()
        collector.recordSessionDown()
        XCTAssertEqual(collector.snapshot().sessionsUp, 1)
        collector.recordConnected(ms: 3, attempt: .reconnect)
        state = collector.snapshot()
        XCTAssertEqual(state.sessionsUp, 2)
        XCTAssertEqual(state.sessionsConnected, 2)
        XCTAssertEqual(state.reconnects, 1)
        XCTAssertEqual(state.disconnects, 1)
        // Closed at the end; never below zero.
        for _ in 0..<3 { collector.recordSessionDown() }
        XCTAssertEqual(collector.snapshot().sessionsUp, 0)
        collector.recordSubscriptionFailure("BadTooManySubscriptions")
        state = collector.snapshot()
        XCTAssertEqual(state.subscriptionFailures, 1)
        XCTAssertEqual(state.errors, 2, "a refused subscription is no failed request")
    }

    func test_runControl_stopTimeExcludesTeardown() async throws {
        let clock = ContinuousClock()
        let started = clock.now
        let control = StressRunControl(duration: 60)
        try await Task.sleep(for: .milliseconds(100))
        control.cancel()
        let stopped = control.measuredSeconds
        try await Task.sleep(for: .milliseconds(200))
        control.cancel()   // a second click doesn't move the stop time
        let total = started.duration(to: clock.now)
        XCTAssertTrue(control.shouldStop)
        XCTAssertEqual(control.measuredSeconds, stopped)
        XCTAssertGreaterThanOrEqual(stopped, 0.09)
        // Relative to the real elapsed time, so a slow machine can't fail it:
        // the 200 ms after the stop are never counted.
        let totalSeconds = Double(total.components.seconds) + Double(total.components.attoseconds) / 1e18
        XCTAssertLessThanOrEqual(stopped, totalSeconds - 0.19)
        XCTAssertEqual(StressRunControl(duration: 0).measuredSeconds, 0)
    }

    func test_settings_decodeOldAndPartial() throws {
        let v16 = #"{"duration":600,"sessionsPerServer":3,"readEnabled":false,"readBatchSize":5,"browseEnabled":true,"subscriptionEnabled":false,"monitoredItemsPerSession":20,"samplingInterval":100,"requestRateLimit":20,"readNodeIds":["ns=2;s=A"]}"#
        let old = try JSONDecoder().decode(StressTestSettings.self, from: Data(v16.utf8))
        XCTAssertEqual(old, StressTestSettings(duration: 600, sessionsPerServer: 3, readEnabled: false, readBatchSize: 5,
                                               browseEnabled: true, subscriptionEnabled: false,
                                               monitoredItemsPerSession: 20, samplingInterval: 100,
                                               requestRateLimit: 20, readNodeIds: ["ns=2;s=A"]))
        let partial = try JSONDecoder().decode(StressTestSettings.self,
                                               from: Data(#"{"duration":"oops","sessionsPerServer":4,"newField":1}"#.utf8))
        XCTAssertEqual(partial.duration, StressTestSettings().duration)
        XCTAssertEqual(partial.sessionsPerServer, 4)
        XCTAssertEqual(try JSONDecoder().decode(StressTestSettings.self, from: JSONEncoder().encode(old)), old)
    }

    func test_sessionsPerWorker_followsWorkload() {
        var settings = StressTestSettings()
        XCTAssertEqual(StressWorker.sessionsPerWorker(settings), 2)
        settings.subscriptionEnabled = false
        XCTAssertEqual(StressWorker.sessionsPerWorker(settings), 1)
        settings.readEnabled = false
        settings.browseEnabled = false
        settings.subscriptionEnabled = true
        XCTAssertEqual(StressWorker.sessionsPerWorker(settings), 1)
    }

    private func isolatedDefaults() throws -> (UserDefaults, String) {
        let suite = "StressTestEngineTests.\(UUID().uuidString)"
        return (try XCTUnwrap(UserDefaults(suiteName: suite)), suite)
    }

    func test_model_acceptsOnlyNewOpcTcpAddresses() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = StressTestModel(defaults: defaults)
        XCTAssertTrue(model.addManualTarget(" opc.tcp://plc-a:4840 "))
        XCTAssertFalse(model.addManualTarget("opc.tcp://plc-a:4840"))
        XCTAssertFalse(model.addManualTarget("http://plc-b"))
        XCTAssertFalse(model.addManualTarget("opc.tcp://"))
        XCTAssertEqual(model.targets.count, 1)
        XCTAssertEqual(model.targets.first?.name, "plc-a:4840")
        XCTAssertEqual(model.targets.first?.configuration.securityMode, OPCUAEndpoint.SecurityMode.none)
        // Remembered (address and selection only) for the next window.
        model.targets[0].isSelected = false
        let reloaded = StressTestModel(defaults: defaults)
        XCTAssertEqual(reloaded.targets.map(\.endpointUrl), ["opc.tcp://plc-a:4840"])
        XCTAssertEqual(reloaded.targets.first?.isSelected, false)
    }

    func test_syncTargets_followsConnectedPoolEntries() {
        var configuration = OPCUAClientConfiguration()
        configuration.securityMode = .sign
        let a = UUID(), b = UUID()
        let manual = StressTestModel.Target(name: "manual", endpointUrl: "opc.tcp://m:4840",
                                            configuration: OPCUAClientConfiguration(), source: .manual)
        var targets = StressTestModel.synced([manual], with: [
            .init(id: a, isConnected: true, name: "PLC A", endpointUrl: "opc.tcp://a:4840", configuration: configuration),
            .init(id: b, isConnected: false, name: "PLC B", endpointUrl: "opc.tcp://b:4840", configuration: configuration)
        ])
        XCTAssertEqual(targets.map(\.name), ["manual", "PLC A"])
        XCTAssertEqual(targets[1].configuration.securityMode, .sign)
        targets[1].isSelected = false
        // A comes back under another address, B connects: selection kept, B added.
        targets = StressTestModel.synced(targets, with: [
            .init(id: a, isConnected: true, name: "PLC A", endpointUrl: "opc.tcp://a2:4840", configuration: configuration),
            .init(id: b, isConnected: true, name: "PLC B", endpointUrl: "opc.tcp://b:4840", configuration: configuration)
        ])
        XCTAssertEqual(targets.map(\.endpointUrl), ["opc.tcp://m:4840", "opc.tcp://a2:4840", "opc.tcp://b:4840"])
        XCTAssertFalse(targets[1].isSelected)
        // Disconnected connections leave, manual targets stay.
        targets = StressTestModel.synced(targets, with: [])
        XCTAssertEqual(targets.map(\.name), ["manual"])
    }

    func test_uniqueLabels_distinguishSameNamedServers() {
        let labels = StressTestModel.uniqueLabels([
            ("S7-1500", "opc.tcp://10.0.0.1:4840"), ("S7-1500", "opc.tcp://10.0.0.2:4840"),
            ("Other", "opc.tcp://x:4840"), ("Twin", "opc.tcp://t:4840"), ("Twin", "opc.tcp://t:4840")
        ])
        XCTAssertEqual(labels, ["S7-1500 (10.0.0.1:4840)", "S7-1500 (10.0.0.2:4840)", "Other",
                                "Twin (t:4840) #1", "Twin (t:4840) #2"])
        XCTAssertEqual(Set(labels).count, labels.count)
    }

    func test_testSessionConfiguration_shortTimeouts() {
        var configuration = OPCUAClientConfiguration()
        configuration.sessionTimeout = 1_200_000
        configuration.requestTimeout = 600_000
        let test = StressTestModel.testSessionConfiguration(configuration)
        XCTAssertEqual(test.sessionTimeout, 60_000)
        XCTAssertEqual(test.requestTimeout, 10_000)
        configuration.sessionTimeout = 30_000
        configuration.requestTimeout = 2_000
        XCTAssertEqual(StressTestModel.testSessionConfiguration(configuration).sessionTimeout, 30_000)
        XCTAssertEqual(StressTestModel.testSessionConfiguration(configuration).requestTimeout, 2_000)
    }

    private func result(_ configure: (inout StressTargetCollector.State) -> Void, isFinal: Bool = true,
                        subscription: Bool = false) -> StressTestModel.Result {
        var state = StressTargetCollector.State(seconds: 10)
        state.sessionsConnected = 2
        state.operations = 1000
        configure(&state)
        return StressTestModel.Result(id: UUID(), name: "PLC", label: "PLC", endpointUrl: "opc.tcp://p:4840",
                                      state: state, sessions: 2, subscriptionEnabled: subscription,
                                      elapsed: 10, isFinal: isFinal)
    }

    func test_result_verdict() {
        XCTAssertEqual(result { _ in }.verdict, .passed)
        XCTAssertEqual(result({ _ in }, isFinal: false).verdict, .running)
        XCTAssertEqual(result { $0.errors = 4 }.verdict, .passed)          // 0.4 %
        XCTAssertEqual(result { $0.errors = 10 }.verdict, .degraded)       // 1 %
        XCTAssertEqual(result({ $0.errors = 60 }, isFinal: false).verdict, .failed)
        XCTAssertEqual(result { $0.disconnects = 1 }.verdict, .degraded)
        XCTAssertEqual(result { $0.sessionsLate = 1 }.verdict, .degraded)
        XCTAssertEqual(result { $0.sessionsFailed = 1 }.verdict, .degraded)
        XCTAssertEqual(result { $0.badResults = 3 }.verdict, .degraded)
        XCTAssertEqual(result { $0.subscriptionFailures = 1 }.verdict, .degraded)
        XCTAssertEqual(result { $0.sessionsConnected = 0; $0.sessionsFailed = 2 }.verdict, .failed)
        XCTAssertEqual(result({ $0.sessionsConnected = 0; $0.sessionsFailed = 1 }, isFinal: false).verdict, .running)
        let silent = result({ _ in }, subscription: true)
        XCTAssertEqual(silent.verdict, .passed)
        XCTAssertEqual(silent.findings.count, 1, "no notifications is pointed out")
        XCTAssertEqual(result({ $0.sessionsUp = 1 }, isFinal: false).sessionsShown, 1)
        XCTAssertEqual(result({ $0.sessionsUp = 0 }).sessionsShown, 2)
    }

    func test_result_findingsNameEachProblemWithItsNumbers() {
        XCTAssertTrue(result { _ in }.findings.isEmpty, "A clean run has nothing to point out")
        let troubled = result {
            $0.sessionsFailed = 1
            $0.sessionsLate = 7
            $0.disconnects = 3
            $0.reconnects = 2
            $0.errors = 61
            $0.badResults = 13
            $0.subscriptionFailures = 5
        }
        XCTAssertEqual(troubled.verdict, .failed, "6 % failed requests")
        XCTAssertEqual(troubled.findings.count, 6, "One note per problem")
        // Texts are localized; the numbers must appear whatever the language.
        for number in ["1", "7", "3", "61", "13", "5"] {
            XCTAssertTrue(troubled.findings.contains { $0.contains(number) }, "Mentions \(number)")
        }
        // The silent-subscription note needs a finished run with sessions.
        XCTAssertTrue(result({ _ in }, isFinal: false, subscription: true).findings.isEmpty)
        XCTAssertTrue(result({ $0.sessionsConnected = 0 }, subscription: true).findings.isEmpty)
    }

    func test_workers_againstSimulationServer() async throws {
        let server = OPCUASimulationServer()
        let port = try TestEnvironment.startOnFreePort(server)
        defer { server.stop() }

        var configuration = OPCUAClientConfiguration()
        configuration.securityMode = .none
        configuration.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        configuration.authType = .anonymous
        var settings = StressTestSettings()
        // 6 s: under a loaded parallel test run, connect and item setup can take
        // most of a shorter run and leave no publish cycle to count.
        settings.duration = 6
        settings.sessionsPerServer = 1
        settings.requestRateLimit = 20
        settings.samplingInterval = 100
        settings.readNodeIds = ["i=2258"]
        let collector = StressTargetCollector(seconds: 6)
        let control = StressRunControl(duration: settings.duration)
        StressWorker.start(endpointUrl: "opc.tcp://localhost:\(port)",
                           config: StressClientConfig(config: StressTestModel.testSessionConfiguration(configuration).toObjC()),
                           settings: settings, collector: collector, control: control, name: "test.stress")
        let threads = StressWorker.sessionsPerWorker(settings)
        XCTAssertEqual(threads, 2)
        let deadline = Date().addingTimeInterval(20)
        while control.finishedWorkers < threads, Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .milliseconds(200))   // main-queue notifications still in flight
        let state = collector.snapshot()
        XCTAssertEqual(control.finishedWorkers, threads)
        XCTAssertEqual(state.sessionsConnected, 2)
        XCTAssertEqual(state.sessionsUp, 0, "both sessions closed at the end")
        XCTAssertEqual(state.disconnects, 0)
        XCTAssertGreaterThan(state.operations, 10)
        XCTAssertEqual(state.errors, 0)
        XCTAssertEqual(state.subscriptionFailures, 0)
        XCTAssertGreaterThan(state.notifications, 0)
    }

    func test_model_stopForTerminationReportsFinishedRun() async throws {
        let server = OPCUASimulationServer()
        let port = try TestEnvironment.startOnFreePort(server)
        defer { server.stop() }

        let (defaults, suite) = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = StressTestModel(defaults: defaults, savesReports: false)
        XCTAssertTrue(model.addManualTarget("opc.tcp://localhost:\(port)"))
        model.settings.duration = 60
        model.settings.sessionsPerServer = 1
        model.settings.subscriptionEnabled = false
        model.settings.requestRateLimit = 20
        model.settings.readNodeIds = ["i=2258"]
        XCTAssertTrue(model.canStart)
        model.start()
        XCTAssertTrue(model.isRunning)
        try await Task.sleep(for: .seconds(1))

        model.stopForTermination()
        XCTAssertEqual(model.phase, .finished(cancelled: true))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: model.report(.json)) as? [String: Any])
        XCTAssertEqual(json["phase"] as? String, "finished")
    }
}
