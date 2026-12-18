//
//  ServerHistoryFormatTests.swift
//  OPC_playerTests
//
//  Server History pane without UI: event order with timeless events last,
//  aggregate intervals, chart samples, CSV / JSON export and hand-overs.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class ServerHistoryFormatTests: XCTestCase {

    private func event(_ seconds: TimeInterval?, _ message: String, id: UInt8? = nil) -> OPCUAEvent {
        OPCUAEvent(sourceNode: OPCUANodeId(numericId: 2253), eventType: "BaseEventType", message: message,
                   severity: 500, timestamp: Date(timeIntervalSince1970: seconds ?? 9_999),
                   hasTimestamp: seconds != nil, eventId: id.map { Data([$0]) })
    }

    private func value(_ number: Double, at seconds: TimeInterval?, status: OPCUAStatusCode = .good) -> OPCUADataValue {
        OPCUADataValue(value: OPCUAVariant(value: number, type: .double), status: status,
                       sourceTimestamp: seconds.map { Date(timeIntervalSince1970: $0) },
                       serverTimestamp: seconds.map { Date(timeIntervalSince1970: $0 + 0.5) })
    }

    private var context: ServerHistoryExportContext {
        ServerHistoryExportContext(nodeId: "ns=2;s=Temp", displayName: "Temp", server: "Plant A",
                                   endpointUrl: "opc.tcp://plant:4840", mode: "raw", aggregate: nil,
                                   processingInterval: nil, start: Date(timeIntervalSince1970: 0),
                                   end: Date(timeIntervalSince1970: 100))
    }

    // Events

    func test_sortedEvents_timelessLast_inArrivalOrder() {
        let events = [event(nil, "x"), event(3, "c"), event(1, "a"), event(nil, "y"), event(2, "b"), event(1, "a2")]
        XCTAssertEqual(ServerHistoryFormat.sortedEvents(events).map(\.message), ["a", "a2", "b", "c", "x", "y"],
                       "Equal times keep their order; events without a time go last")
        XCTAssertEqual(ServerHistoryFormat.sortedEvents(events, ascending: false).map(\.message),
                       ["c", "b", "a", "a2", "x", "y"], "A reverse read lists the newest first")
        XCTAssertEqual(ServerHistoryFormat.timedPrefix(ServerHistoryFormat.sortedEvents(events)).count, 4)
    }

    func test_eventTimeText_showsNoTimeForTimelessEvents() {
        XCTAssertEqual(ServerHistoryFormat.eventTimeText(event(nil, "x")) { _ in "time" }, ServerHistoryFormat.noTimeText)
        XCTAssertEqual(ServerHistoryFormat.eventTimeText(event(1, "x")) { _ in "time" }, "time")
    }

    func test_followUpRead_dropsTimelessEventsAlreadyLoaded() {
        let loaded = [event(1, "a"), event(nil, "x", id: 7)]
        let batch = [event(2, "b"), event(nil, "x again", id: 7), event(nil, "new", id: 8), event(nil, "no id")]
        XCTAssertEqual(ServerHistoryFormat.droppingKnownUntimed(batch, loaded: loaded).map(\.message),
                       ["b", "new", "no id"])
    }

    // Aggregates

    func test_automaticInterval_aimsAtAboutThreeHundredRoundIntervals() {
        XCTAssertEqual(ServerHistoryFormat.automaticInterval(for: 3600), 15, "1 h / 300 = 12 s, rounded up to 15 s")
        XCTAssertEqual(ServerHistoryFormat.automaticInterval(for: 86_400), 300)
        XCTAssertEqual(ServerHistoryFormat.automaticInterval(for: 7 * 86_400), 3600, "7 d / 300 = 33.6 min, rounded up to 1 h")
        XCTAssertEqual(ServerHistoryFormat.automaticInterval(for: 60), 1, "Never below one second")
        XCTAssertEqual(ServerHistoryFormat.automaticInterval(for: 0), 1)
        XCTAssertEqual(ServerHistoryFormat.automaticInterval(for: .infinity), 1)
        XCTAssertEqual(ServerHistoryFormat.automaticInterval(for: 365 * 86_400), 2 * 86_400, "Whole days beyond one day")
    }

    func test_intervalCountAndChoices() {
        XCTAssertEqual(ServerHistoryFormat.intervalCount(span: 3600, interval: 60), 60)
        XCTAssertEqual(ServerHistoryFormat.intervalCount(span: 3601, interval: 60), 61)
        XCTAssertEqual(ServerHistoryFormat.intervalCount(span: 3600, interval: 0), 1, "Whole range: one value")
        XCTAssertEqual(ServerHistoryInterval.wholeRange.seconds(forSpan: 3600), 0)
        XCTAssertEqual(ServerHistoryInterval.minutes5.seconds(forSpan: 3600), 300)
        XCTAssertEqual(ServerHistoryInterval.automatic.seconds(forSpan: 3600), 15)
    }

    // Chart

    func test_chartSamples_skipBadAndTimelessValues_andRunInTimeOrder() {
        let values = [value(3, at: 30), value(1, at: 10), value(9, at: 20, status: OPCUAStatusCode(code: 0x8000_0000)),
                      value(5, at: nil), value(.nan, at: 40),
                      OPCUADataValue(value: OPCUAVariant(value: true, type: .boolean), status: .good,
                                     sourceTimestamp: Date(timeIntervalSince1970: 50))]
        let samples = ServerHistoryFormat.chartSamples(values)
        XCTAssertEqual(samples.map(\.value), [1, 3, 1])
        XCTAssertEqual(samples.map { $0.time.timeIntervalSince1970 }, [10, 30, 50])
    }

    func test_chartData_needsTwoSamples_andKeepsStatsOverAllSamples() throws {
        XCTAssertNil(HistoryChartData(values: [value(1, at: 10)]), "One value draws no curve")
        let single = try XCTUnwrap(HistoryChartData(samples: [MonitorSample(time: Date(timeIntervalSince1970: 10), value: 1)],
                                                    minimumCount: 1))
        XCTAssertEqual(single.end.timeIntervalSince(single.start), 1, "A single sample still gets a span")

        let samples = (0..<10_000).map { MonitorSample(time: Date(timeIntervalSince1970: Double($0)), value: Double($0 % 100)) }
        let data = try XCTUnwrap(HistoryChartData(samples: samples))
        XCTAssertLessThanOrEqual(data.points.count, ServerHistoryFormat.chartPointBudget)
        XCTAssertEqual(data.stats?.count, 10_000, "Statistics count every sample, not the downsampled ones")
        XCTAssertEqual(data.stats?.max.value, 99)
        XCTAssertEqual(data.start.timeIntervalSince1970, 0)
        XCTAssertEqual(data.last.timeIntervalSince1970, 9_999)
        XCTAssertEqual(data.end, data.last)
    }

    // Export

    func test_valuesCSV_carriesBothTimestampsAndTheStatusText() {
        let bad = OPCUAStatusCode(code: 0x8034_0000)
        let csv = ServerHistoryFormat.valuesCSV([value(1.5, at: 10), value(2, at: nil, status: bad)], context: context)
        let lines = csv.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0], "source_timestamp_utc,source_local_time,server_timestamp_utc,value,status,status_name,status_text,node_id,server")
        XCTAssertTrue(lines[1].hasPrefix("1970-01-01T00:00:10.000Z,"))
        XCTAssertTrue(lines[1].contains(",1970-01-01T00:00:10.500Z,1.5,0x00000000,Good,"))
        XCTAssertTrue(lines[1].hasSuffix(",ns=2;s=Temp,Plant A"))
        XCTAssertTrue(lines[2].hasPrefix(",,,2.0,0x80340000,"), lines[2])
        XCTAssertTrue(lines[2].contains(bad.name))
    }

    func test_valuesCSV_ofAnAggregate_namesItAndItsInterval() {
        var aggregated = context
        aggregated.mode = "processed"
        aggregated.aggregate = "Average"
        aggregated.processingInterval = 60
        let csv = ServerHistoryFormat.valuesCSV([value(1, at: 0)], context: aggregated)
        let lines = csv.split(separator: "\n").map(String.init)
        XCTAssertTrue(lines[0].hasSuffix(",aggregate,processing_interval_s"))
        XCTAssertTrue(lines[1].hasSuffix(",Average,60"), lines[1])
    }

    func test_eventsCSV_leavesTheTimeEmptyForTimelessEvents_andGuardsFormulas() {
        let csv = ServerHistoryFormat.eventsCSV([event(nil, "=SUM(A1)"), event(1, "ok", id: 0xAB)], context: context)
        let lines = csv.split(separator: "\n").map(String.init)
        XCTAssertTrue(lines[0].hasPrefix("time_utc,local_time,severity"))
        XCTAssertTrue(lines[1].hasPrefix(",,500,BaseEventType,i=2253,,'=SUM(A1),"), lines[1])
        XCTAssertTrue(lines[2].hasPrefix("1970-01-01T00:00:01.000Z,"))
        XCTAssertTrue(lines[2].contains(",ok,ab,"))
    }

    func test_json_hasTheContextAndNullForMissingTimes() throws {
        let data = try ServerHistoryFormat.valuesJSON([value(1, at: nil)], context: context)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["nodeId"] as? String, "ns=2;s=Temp")
        XCTAssertEqual(object["server"] as? String, "Plant A")
        XCTAssertEqual(object["mode"] as? String, "raw")
        let rows = try XCTUnwrap(object["values"] as? [[String: Any]])
        XCTAssertTrue(rows.first?["sourceTimestamp"] is NSNull)
        XCTAssertEqual(rows.first?["statusName"] as? String, "Good")

        let events = try ServerHistoryFormat.eventsJSON([event(nil, "x")], context: context)
        let eventObject = try XCTUnwrap(JSONSerialization.jsonObject(with: events) as? [String: Any])
        let eventRows = try XCTUnwrap(eventObject["events"] as? [[String: Any]])
        XCTAssertTrue(eventRows.first?["time"] is NSNull)
        XCTAssertEqual(eventRows.first?["severity"] as? Int, 500)
    }

    // Hand-over

    func test_requestedNodes_keepEachNodeOnce_andFallBackToTheNodeId() {
        let a = OPCUANodeId(namespaceIndex: 2, stringId: "A")
        let b = OPCUANodeId(namespaceIndex: 2, stringId: "B")
        let request = NavigationState.HistoryRequest(nodeIds: [a, b, a], displayNames: ["Pump"])
        let nodes = DataHistoryView.requestedNodes(of: request)
        XCTAssertEqual(nodes.map(\.nodeId), [a, b])
        XCTAssertEqual(nodes.map(\.displayName), ["Pump", b.toString()])
    }

    func test_navigationState_handsTheRequestOverOnce() {
        let navigation = TestEnvironment.navigationState()
        let node = OPCUANodeId(numericId: 2258)
        navigation.openHistory(NavigationState.HistoryRequest(nodeIds: [node]))
        XCTAssertEqual(navigation.selectedTab, .history)
        XCTAssertEqual(navigation.takeHistoryRequest()?.nodeIds, [node])
        XCTAssertNil(navigation.takeHistoryRequest(), "Applied once")
    }

    // Recorded history chart

    func test_recordedHistoryChartSamples_parseNumbersAndBooleans_skipBad() {
        func row(_ id: Int, _ time: String, _ text: String?, status: UInt32 = 0) -> StoredDataChange {
            StoredDataChange(id: id, timestamp: time, nodeId: "ns=2;s=A", displayName: nil, value: text,
                             dataType: nil, statusCode: status)
        }
        let rows = [row(1, "2026-01-01T00:00:02.000Z", "2.5"), row(2, "2026-01-01T00:00:01.000Z", "true"),
                    row(3, "2026-01-01T00:00:03.000Z", "7", status: 0x8000_0000), row(4, "2026-01-01T00:00:04.000Z", "text")]
        let samples = RecordedNodeHistoryView.chartSamples(rows)
        XCTAssertEqual(samples.map(\.value), [1, 2.5])
    }
}

extension ServerHistoryFormatTests {
    func test_readErrorText_explainsUnsupportedTimestampsAndAggregates() {
        let timestamps = OPCUAError.operationFailed("BadTimestampNotSupported")
        XCTAssertTrue(DataHistoryView.readErrorText(timestamps, mode: .raw).contains("\n"))
        XCTAssertTrue(DataHistoryView.readErrorText(timestamps, mode: .processed).contains("\n"))
        XCTAssertFalse(DataHistoryView.readErrorText(timestamps, mode: .events).contains("\n"),
                       "Event reads don't retry with source timestamps, so the hint would be wrong")
        let aggregate = OPCUAError.operationFailed("BadNotSupported")
        XCTAssertTrue(DataHistoryView.readErrorText(aggregate, mode: .processed).contains("\n"))
        XCTAssertFalse(DataHistoryView.readErrorText(aggregate, mode: .raw).contains("\n"), "Raw reads get no aggregate hint")
    }
}
