//
//  PerformanceTestModelTests.swift
//  OPC_playerTests
//
//  Performance test statistics, verdict, pacing, node lists, settings and
//  the benchmark session against the in-process simulation server
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

@MainActor
final class PerformanceTestModelTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // Statistics

    func test_stats_badReadsCountAsErrors() {
        var stats = PerformanceRunStats(bucketSeconds: 10, keepsSamples: false)
        for index in 0..<10 {
            stats.record(latencyMs: 0.5, badValues: 1, uncertainValues: 0, badStatus: "BadNodeIdUnknown: ns=2;s=Speeed",
                         at: Double(index), now: now)
        }
        XCTAssertEqual(stats.requests, 10)
        XCTAssertEqual(stats.badReads, 10)
        XCTAssertEqual(stats.errorRate, 1)
        XCTAssertEqual(stats.buckets.first?.badReads, 10)
        XCTAssertEqual(stats.lastErrors["BadNodeIdUnknown: ns=2;s=Speeed"], 10)
        XCTAssertEqual(PerformanceRunStats.verdict(isRunning: false, drops: 0, errorRate: stats.errorRate,
                                                   badReads: stats.badReads, availability: 1), .unstable)
    }

    func test_stats_uncertainIsReportedButNoError() {
        var stats = PerformanceRunStats(bucketSeconds: 1, keepsSamples: false)
        stats.record(latencyMs: 1, badValues: 0, uncertainValues: 2, badStatus: nil, at: 0, now: now)
        XCTAssertEqual(stats.uncertainReads, 1)
        XCTAssertEqual(stats.errorRate, 0)
    }

    func test_verdict_thresholds() {
        func verdict(errorRate: Double = 0, drops: Int = 0, bad: Int = 0, availability: Double = 1,
                     running: Bool = false) -> PerformanceRunStats.Verdict {
            PerformanceRunStats.verdict(isRunning: running, drops: drops, errorRate: errorRate,
                                        badReads: bad, availability: availability)
        }
        XCTAssertEqual(verdict(), .stable)
        XCTAssertEqual(verdict(errorRate: 0.004), .stable)
        XCTAssertEqual(verdict(errorRate: 0.006), .degraded)
        XCTAssertEqual(verdict(errorRate: 0.05), .degraded)
        XCTAssertEqual(verdict(errorRate: 0.051), .unstable)
        XCTAssertEqual(verdict(availability: 0.9991), .stable)
        XCTAssertEqual(verdict(availability: 0.998), .degraded)
        XCTAssertEqual(verdict(bad: 1), .degraded)
        XCTAssertEqual(verdict(drops: 1), .unstable)
        XCTAssertEqual(verdict(drops: 1, running: true), .running)
    }

    func test_errors_countInRateAndAttempts() {
        var stats = PerformanceRunStats(bucketSeconds: 1, keepsSamples: true)
        for _ in 0..<7 { stats.record(latencyMs: 2, badValues: 0, uncertainValues: 0, badStatus: nil, at: 0.5, now: now) }
        for _ in 0..<3 { stats.record(error: "BadTimeout", at: 0.5, now: now) }
        XCTAssertEqual(stats.attempts, 10)
        XCTAssertEqual(stats.errorRate, 0.3, accuracy: 1e-9)
        XCTAssertEqual(stats.samples.count, 10, "failed reads are kept for progress and chart")
        XCTAssertEqual(stats.samples.filter { $0.latencyMs == nil }.count, 3)
    }

    func test_bucketIndex_neverNegativeOrTrapping() {
        XCTAssertEqual(PerformanceRunStats.bucketIndex(offset: -5, bucketSeconds: 1), 0)
        XCTAssertEqual(PerformanceRunStats.bucketIndex(offset: .nan, bucketSeconds: 1), 0)
        XCTAssertEqual(PerformanceRunStats.bucketIndex(offset: .infinity, bucketSeconds: 1), 0)
        XCTAssertEqual(PerformanceRunStats.bucketIndex(offset: 0.999, bucketSeconds: 1), 0)
        XCTAssertEqual(PerformanceRunStats.bucketIndex(offset: 1, bucketSeconds: 1), 1)
        XCTAssertEqual(PerformanceRunStats.bucketIndex(offset: 25, bucketSeconds: 10), 2)
        XCTAssertEqual(PerformanceRunStats.bucketIndex(offset: 5, bucketSeconds: 0), 0)

        var stats = PerformanceRunStats(bucketSeconds: 1, keepsSamples: false)
        stats.record(error: "late", at: -3, now: now)   // a clock that went back
        XCTAssertEqual(stats.buckets.count, 1)
        stats.record(latencyMs: 1, badValues: 0, uncertainValues: 0, badStatus: nil, at: 2.5, now: now)
        XCTAssertEqual(stats.buckets.count, 3, "gaps are filled")
        XCTAssertEqual(stats.buckets[2].start, now.addingTimeInterval(-0.5))
    }

    func test_buckets_mergeInsteadOfGrowingForever() {
        var stats = PerformanceRunStats(bucketSeconds: 60, keepsSamples: false)
        // One read per minute for a week.
        let minutes = 7 * 24 * 60
        for minute in 0..<minutes {
            stats.record(latencyMs: Double(minute % 50) + 1, badValues: minute % 100 == 0 ? 1 : 0, uncertainValues: 0,
                         badStatus: nil, at: Double(minute) * 60 + 1, now: now)
            if minute % 500 == 0 { stats.record(error: "BadTimeout", at: Double(minute) * 60 + 2, now: now) }
            stats.addNotifications(3, at: Double(minute) * 60 + 3, now: now)
        }
        XCTAssertLessThanOrEqual(stats.buckets.count, PerformanceRunStats.maxBuckets)
        XCTAssertGreaterThan(stats.bucketSeconds, 60)
        XCTAssertEqual(stats.buckets.reduce(0) { $0 + $1.histogram.total }, minutes)
        XCTAssertEqual(stats.buckets.reduce(0) { $0 + $1.errors }, stats.errors)
        XCTAssertEqual(stats.buckets.reduce(0) { $0 + $1.badReads }, stats.badReads)
        XCTAssertEqual(stats.buckets.reduce(0) { $0 + $1.notifications }, minutes * 3)
        XCTAssertEqual(stats.buckets.map(\.id), Array(0..<stats.buckets.count))
    }

    func test_lastErrors_capped() {
        var stats = PerformanceRunStats(bucketSeconds: 1, keepsSamples: false)
        for index in 0..<30 { stats.record(error: "error \(index)", at: 0, now: now) }
        for index in 0..<30 {
            stats.record(latencyMs: 1, badValues: 1, uncertainValues: 0, badStatus: "Bad \(index)", at: 0, now: now)
        }
        XCTAssertEqual(stats.lastErrors.count, PerformanceRunStats.maxErrorKinds)
        XCTAssertEqual(stats.errors, 30)
        XCTAssertEqual(stats.badReads, 30)
    }

    // Pacing

    func test_nextSlot_skipsInsteadOfCatchingUp() {
        let second = Duration.seconds(1)
        var result = PerformanceRunStats.nextSlot(after: .zero, now: .milliseconds(200), interval: second)
        XCTAssertEqual(result.next, second)
        XCTAssertEqual(result.missed, 0)
        // Slightly late: read at once, schedule unchanged.
        result = PerformanceRunStats.nextSlot(after: .seconds(4), now: .milliseconds(5_500), interval: second)
        XCTAssertEqual(result.next, .seconds(5))
        XCTAssertEqual(result.missed, 0)
        // A read hung for 10 s: nine slots skipped, schedule starts again now.
        result = PerformanceRunStats.nextSlot(after: .zero, now: .seconds(10), interval: second)
        XCTAssertEqual(result.next, .seconds(10))
        XCTAssertEqual(result.missed, 9)
        // Eight hours behind: still a single read next, no burst.
        result = PerformanceRunStats.nextSlot(after: .zero, now: .seconds(28_800), interval: second)
        XCTAssertEqual(result.next, .seconds(28_800))
        XCTAssertEqual(result.missed, 28_799)
    }

    // Chart

    func test_chartPoints_downsampledWithErrors() {
        var samples = (0..<5000).map { PerformanceRunStats.Sample(latencyMs: Double($0 % 10) + 1, isBad: false) }
        samples[17] = PerformanceRunStats.Sample(latencyMs: nil, isBad: true)
        samples[4999] = PerformanceRunStats.Sample(latencyMs: 3, isBad: true)
        let points = PerformanceRunStats.chartPoints(samples: samples)
        XCTAssertLessThanOrEqual(points.count, PerformanceRunStats.maxChartPoints)
        XCTAssertEqual(points.reduce(0) { $0 + $1.errors }, 2)
        XCTAssertEqual(points.map(\.p95).compactMap { $0 }.max(), 10)

        let few = PerformanceRunStats.chartPoints(samples: [.init(latencyMs: nil, isBad: true), .init(latencyMs: 4, isBad: false)])
        XCTAssertEqual(few.count, 2)
        XCTAssertNil(few[0].p50, "a failed read draws no line point")
        XCTAssertEqual(few[1].x, 2)
        XCTAssertTrue(PerformanceRunStats.chartPoints(samples: []).isEmpty)
    }

    // Node lists

    func test_nodeIdList_keepsCommasInsideStringIds() {
        XCTAssertEqual(NodeIdList.parse(#"ns=3;s="DB1"."Matrix"[0,1]"#), [#"ns=3;s="DB1"."Matrix"[0,1]"#])
        XCTAssertEqual(NodeIdList.parse("i=2258, ns=2;s=Speed"), ["i=2258", "ns=2;s=Speed"])
        XCTAssertEqual(NodeIdList.parse("ns=2;s=Line 1, Motor"), ["ns=2;s=Line 1, Motor"])
        XCTAssertEqual(NodeIdList.parse("i=1,,i=2,"), ["i=1", "i=2"])
        XCTAssertEqual(NodeIdList.parse("i=1\r\n  i=2  \n\n"), ["i=1", "i=2"])
        XCTAssertEqual(NodeIdList.parse("bogus, i=5"), ["bogus", "i=5"])
        let ids = ["i=2258", "ns=2;s=a,b", #"ns=3;s="DB".x[1,2]"#]
        XCTAssertEqual(NodeIdList.parse(NodeIdList.format(ids)), ids)
    }

    func test_nodeIdList_appendingSkipsDuplicates() {
        let result = NodeIdList.appending(["ns=0;i=2258", "ns=2;s=Speed", "ns=2;s=Speed"], to: ["i=2258"])
        XCTAssertEqual(result, ["i=2258", "ns=2;s=Speed"])
    }

    // Settings

    func test_settings_decodeOldPartialAndUnknownValues() throws {
        let decoder = JSONDecoder()
        let v16 = #"{"mode":"longRun","nodeIds":["ns=2;s=A"],"iterations":200,"duration":3600,"interval":5}"#
        let old = try decoder.decode(PerformanceTestModel.Settings.self, from: Data(v16.utf8))
        XCTAssertEqual(old, PerformanceTestModel.Settings(mode: .longRun, nodeIds: ["ns=2;s=A"], iterations: 200,
                                                          duration: 3600, interval: 5))

        let partial = try decoder.decode(PerformanceTestModel.Settings.self, from: Data(#"{"nodeIds":["i=1"]}"#.utf8))
        XCTAssertEqual(partial.nodeIds, ["i=1"])
        XCTAssertEqual(partial.iterations, PerformanceTestModel.Settings().iterations)

        let unknown = try decoder.decode(PerformanceTestModel.Settings.self,
                                         from: Data(#"{"mode":"soak","iterations":300,"futureField":true}"#.utf8))
        XCTAssertEqual(unknown.mode, .benchmark)
        XCTAssertEqual(unknown.iterations, 300)

        let roundTrip = try decoder.decode(PerformanceTestModel.Settings.self, from: JSONEncoder().encode(old))
        XCTAssertEqual(roundTrip, old)
    }

    func test_model_keepsSettingsInItsDefaults() throws {
        let suite = "PerformanceTestModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = PerformanceTestModel(defaults: defaults)
        XCTAssertEqual(model.phase, .idle)
        XCTAssertFalse(model.canStart, "no connection attached")
        model.settings.nodeIds = ["i=2258", "nonsense"]
        XCTAssertEqual(model.validNodeIds.count, 1)
        XCTAssertEqual(model.invalidNodeIds, ["nonsense"])
        XCTAssertEqual(PerformanceTestModel(defaults: defaults).settings.nodeIds, ["i=2258", "nonsense"])
        XCTAssertEqual(model.verdict, .stable)
        XCTAssertEqual(model.availability, 1)
    }

    func test_csvField_quotesSeparatorsAndQuotes() {
        XCTAssertEqual(PerformanceTestModel.csvField("plain"), "plain")
        XCTAssertEqual(PerformanceTestModel.csvField(#"lost: "x", y"#), #""lost: ""x"", y""#)
        XCTAssertEqual(PerformanceTestModel.csvField("a\nb"), "\"a\nb\"")
    }

    // Connection changes during a long run

    func test_connectionChange_decisions() {
        typealias Model = PerformanceTestModel
        let run = "opc.tcp://plant:4840"
        func change(_ connected: Bool, was: Bool, url: String? = run, sleep: Bool = false) -> Model.ConnectionChange {
            Model.connectionChange(connected: connected, wasConnected: was, endpointUrl: url, runEndpointUrl: run,
                                   sleepRelated: sleep)
        }
        XCTAssertEqual(change(false, was: true), .lost(duringSleep: false))
        XCTAssertEqual(change(false, was: true, sleep: true), .lost(duringSleep: true))
        XCTAssertEqual(change(false, was: true, url: nil), .disconnectedByUser)
        XCTAssertEqual(change(true, was: false), .connected)
        XCTAssertEqual(change(true, was: false, url: "opc.tcp://other:4840"), .serverChanged("opc.tcp://other:4840"))
        XCTAssertEqual(change(true, was: true), .none, "repeated state")
        XCTAssertEqual(change(false, was: false), .none, "repeated drop")
    }

    func test_connectionChange_disconnectAfterDropEndsTheRun() {
        let run = "opc.tcp://plant:4840"
        var wasConnected = true
        var decisions: [PerformanceTestModel.ConnectionChange] = []
        // Drop, the drop reported again, then the user disconnects.
        for (connected, url) in [(false, run), (false, run), (false, nil)] as [(Bool, String?)] {
            decisions.append(PerformanceTestModel.connectionChange(
                connected: connected, wasConnected: wasConnected, endpointUrl: url, runEndpointUrl: run,
                sleepRelated: false))
            wasConnected = connected
        }
        XCTAssertEqual(decisions, [.lost(duringSleep: false), .none, .disconnectedByUser])
    }

    // Saved reports

    func test_reportFileName_keepsParallelRunsApart() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let first = RunReportStore.fileName(kind: "LongRun", startedAt: start, runID: UUID(), label: "plc-a:4840")
        let second = RunReportStore.fileName(kind: "LongRun", startedAt: start, runID: UUID(), label: "plc-a:4840")
        XCTAssertNotEqual(first, second, "same kind, same second")
        XCTAssertTrue(first.hasPrefix("LongRun-"))
        XCTAssertTrue(first.contains("-plc-a-4840-"))
        XCTAssertTrue(first.hasSuffix(".json"))
        XCTAssertFalse(first.contains(":"))
        let id = try XCTUnwrap(UUID(uuidString: "ABCDEF12-0000-0000-0000-000000000000"))
        let odd = RunReportStore.fileName(kind: "StressTest", startedAt: start, runID: id, label: "../x/ y")
        XCTAssertFalse(odd.contains("/"))
        XCTAssertTrue(odd.hasSuffix("-x--y-abcdef12.json"), odd)
        let unlabeled = RunReportStore.fileName(kind: "Benchmark", startedAt: start, runID: id)
        XCTAssertTrue(unlabeled.hasSuffix("-abcdef12.json"), unlabeled)
        XCTAssertFalse(unlabeled.contains("--"), unlabeled)
    }

    func test_reportStore_lastRequestedSaveWins() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "RunReportStoreTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let runID = UUID()
        // Periodic saves still queued when the final one is written must not overwrite it.
        for index in 0..<40 {
            RunReportStore.save(Data("snapshot \(index)".utf8), kind: "LongRun", startedAt: now, runID: runID,
                                in: folder)
        }
        RunReportStore.save(Data("final".utf8), kind: "LongRun", startedAt: now, runID: runID, in: folder,
                            synchronously: true)
        let url = folder.appending(path: RunReportStore.fileName(kind: "LongRun", startedAt: now, runID: runID))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "final")
    }

    // Long run on a real connection (in-process server)

    func test_longRun_userDisconnectEndsRunWithoutDrop() async throws {
        let server = OPCUASimulationServer()
        let port = try TestEnvironment.startOnFreePort(server)
        defer { server.stop() }

        let defaults = isolatedDefaults()

        let viewModel = TestEnvironment.mainViewModel()
        viewModel.opcuaService.persistToDatabase = false
        var configuration = MainViewModel.defaultConfiguration()
        configuration.securityMode = .none
        configuration.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        configuration.authType = .anonymous
        viewModel.configuration = configuration
        try await viewModel.opcuaService.connect(to: "opc.tcp://localhost:\(port)", configuration: configuration)

        let model = PerformanceTestModel(defaults: defaults, savesReports: false)
        var notices: [PerformanceNotifier.Notice] = []
        model.postEndNotice = { notices.append($0) }
        model.attach(to: viewModel)
        model.settings = PerformanceTestModel.Settings(mode: .longRun, nodeIds: ["i=2258"], iterations: 1,
                                                       duration: 0, interval: 0.2)
        XCTAssertTrue(model.canStart)
        model.start()
        XCTAssertTrue(model.isRunning)
        var deadline = Date().addingTimeInterval(10)
        while model.stats.requests < 2, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThanOrEqual(model.stats.requests, 2)

        await viewModel.opcuaService.disconnect()
        deadline = Date().addingTimeInterval(10)
        while model.isRunning, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(model.phase, .finished(cancelled: true))
        XCTAssertEqual(model.endReason, .disconnected)
        XCTAssertEqual(model.drops, 0, "a disconnect in the app is no drop")
        XCTAssertEqual(model.stats.errors, 0)
        XCTAssertEqual(model.verdict, .stable)
        XCTAssertEqual(notices.count, 1, "The end of a long run is announced once")
        XCTAssertEqual(notices.first, model.endNotice)
    }

    func test_endNotice_onlyForLongRunsThatEndedOnTheirOwn() throws {
        func notice(_ mode: PerformanceTestModel.Mode, _ reason: PerformanceTestModel.EndReason) -> PerformanceNotifier.Notice? {
            PerformanceNotifier.notice(mode: mode, reason: reason, serverName: "Plant", duration: "1 h",
                                       availability: 0.995, drops: 2, errorRate: 0.01)
        }
        XCTAssertNil(notice(.benchmark, .completed), "Benchmarks take seconds; nobody waits in the background")
        XCTAssertNil(notice(.longRun, .stopped), "The user stopped it")
        let finished = try XCTUnwrap(notice(.longRun, .completed))
        XCTAssertTrue(finished.title.contains("Plant"))
        XCTAssertTrue(finished.body.contains("1 h"))
        XCTAssertTrue(finished.body.contains("2"))
        for reason in [PerformanceTestModel.EndReason.disconnected, .serverChanged, .sessionFailed] {
            let ended = try XCTUnwrap(notice(.longRun, reason))
            XCTAssertNotEqual(ended.title, finished.title, "An error end reads differently from a completed run")
        }
    }

    func test_longRun_stopForTerminationSavesFinishedReport() async throws {
        let server = OPCUASimulationServer()
        let port = try TestEnvironment.startOnFreePort(server)
        defer { server.stop() }

        let defaults = isolatedDefaults()

        let viewModel = TestEnvironment.mainViewModel()
        viewModel.opcuaService.persistToDatabase = false
        var configuration = MainViewModel.defaultConfiguration()
        configuration.securityMode = .none
        configuration.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        configuration.authType = .anonymous
        viewModel.configuration = configuration
        try await viewModel.opcuaService.connect(to: "opc.tcp://localhost:\(port)", configuration: configuration)

        let model = PerformanceTestModel(defaults: defaults, savesReports: false)
        model.attach(to: viewModel)
        model.settings = PerformanceTestModel.Settings(mode: .longRun, nodeIds: ["i=2258"], iterations: 1,
                                                       duration: 0, interval: 0.2)
        model.start()
        // Edits during the run go to the next run; the report describes this one.
        model.settings.nodeIds = ["i=2259"]
        model.settings.interval = 5
        let deadline = Date().addingTimeInterval(10)
        while model.stats.requests < 2, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThanOrEqual(model.stats.requests, 2)

        model.stopForTermination()
        XCTAssertEqual(model.phase, .finished(cancelled: true))
        XCTAssertEqual(model.endReason, .stopped)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: model.report(csv: false)) as? [String: Any])
        XCTAssertEqual(json["phase"] as? String, "finished")
        XCTAssertEqual(json["snapshot"] as? Bool, false)
        XCTAssertNotEqual(json["verdict"] as? String, "running")
        XCTAssertEqual(json["mode"] as? String, PerformanceTestModel.Mode.longRun.rawValue)
        XCTAssertEqual(json["nodeIds"] as? [String], ["i=2258"], "The run's nodes, not the edited ones")
        XCTAssertEqual(json["intervalSeconds"] as? Double, 0.2)
        XCTAssertEqual(json["endpointUrl"] as? String, "opc.tcp://localhost:\(port)")
        let csv = String(decoding: model.report(csv: true), as: UTF8.self)
        XCTAssertTrue(csv.contains("opc.tcp://localhost:\(port)"), "The CSV names the endpoint too")

        // The run task ending afterwards must not finish the run a second time.
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(model.phase, .finished(cancelled: true))
        await viewModel.opcuaService.disconnect()
    }

    // Benchmark session (in-process server)

    func test_benchmarkSession_measuresOnItsOwnSessionAndCountsBadStatus() async throws {
        let server = OPCUASimulationServer()
        let port = try TestEnvironment.startOnFreePort(server)
        defer { server.stop() }

        var configuration = OPCUAClientConfiguration()
        configuration.securityMode = .none
        configuration.securityPolicy = "http://opcfoundation.org/UA/SecurityPolicy#None"
        configuration.authType = .anonymous
        let config = StressClientConfig(config: StressTestModel.testSessionConfiguration(configuration).toObjC())
        let nodes = [OPCUANodeId(numericId: 2258), OPCUANodeId(namespaceIndex: 0, numericId: 999_999)]
        let session = BenchmarkSession()
        let clock = SuspendingClock()
        session.start(endpointUrl: "opc.tcp://localhost:\(port)", config: config, nodes: nodes, iterations: 20,
                      clock: clock, start: clock.now)
        let deadline = Date().addingTimeInterval(20)
        while !session.isFinished, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(session.currentState, .finished(error: nil))
        let reads = session.takeReads()
        XCTAssertEqual(reads.count, 20)
        XCTAssertTrue(reads.allSatisfy { $0.latencyMs != nil && $0.badValues == 1 })
        XCTAssertTrue(reads.allSatisfy { $0.badStatus?.hasSuffix(": i=999999") == true })
        XCTAssertTrue(session.takeReads().isEmpty, "taken reads are not handed out twice")
    }

    func test_statColumns_formEvenRows() {
        // Benchmark: six figures as 1 x 6, 2 x 3 or 3 x 2, never 5 + 1.
        XCTAssertEqual(PerformanceTestView.statColumnCounts(for: 6), [6, 3, 2])
        // Long run: eight figures as 1 x 8, 2 x 4 or 3 + 3 + 2.
        XCTAssertEqual(PerformanceTestView.statColumnCounts(for: 8), [8, 4, 3])
        XCTAssertEqual(PerformanceTestView.statColumnCounts(for: 9), [9, 5, 3])
        XCTAssertEqual(PerformanceTestView.statColumnCounts(for: 1), [1])
        XCTAssertEqual(PerformanceTestView.statColumnCounts(for: 0), [1])
    }
}
