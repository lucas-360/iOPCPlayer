//
//  MonitorTrendBufferTests.swift
//  OPC_playerTests
//
//  Ring buffer, statistics, windows and downsampling of Data Monitor trends
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

final class MonitorTrendBufferTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func time(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }

    func test_append_keepsTimeOrder_andCapacity() {
        var buffer = MonitorTrendBuffer(capacity: 5)
        for i in 0..<12 { buffer.append(Double(i), at: time(Double(i))) }
        XCTAssertEqual(buffer.count, 5)
        XCTAssertEqual(buffer.samples.map(\.value), [7, 8, 9, 10, 11])
        XCTAssertEqual(buffer.receivedCount, 12)
        // Extremes since added outlive the dropped samples.
        XCTAssertEqual(buffer.sessionMin?.value, 0)
        XCTAssertEqual(buffer.sessionMax?.value, 11)
    }

    func test_compaction_keepsContent() {
        var buffer = MonitorTrendBuffer(capacity: 100)
        for i in 0..<5_000 { buffer.append(Double(i), at: time(Double(i))) }
        XCTAssertEqual(buffer.count, 100)
        XCTAssertEqual(buffer.first?.value, 4_900)
        XCTAssertEqual(buffer.last?.value, 4_999)
        XCTAssertEqual(buffer.recentValues(3), [4_997, 4_998, 4_999])
    }

    func test_outOfOrderSample_isInsertedSorted() {
        var buffer = MonitorTrendBuffer()
        buffer.append(1, at: time(1))
        buffer.append(3, at: time(3))
        buffer.append(2, at: time(2))
        XCTAssertEqual(buffer.samples.map(\.value), [1, 2, 3])
    }

    func test_nonFiniteValues_areIgnored() {
        var buffer = MonitorTrendBuffer()
        buffer.append(.nan, at: time(0))
        buffer.append(.infinity, at: time(1))
        buffer.append(4, at: time(2))
        XCTAssertEqual(buffer.count, 1)
        XCTAssertEqual(buffer.sessionMin?.value, 4)
    }

    func test_windowQueries() {
        var buffer = MonitorTrendBuffer()
        for i in 0..<10 { buffer.append(Double(i), at: time(Double(i))) }
        XCTAssertEqual(buffer.samples(from: time(3), to: time(5)).map(\.value), [3, 4, 5])
        XCTAssertEqual(buffer.recentValues(2, upTo: time(4)), [3, 4])
        let stats = buffer.stats(from: time(2), to: time(6))
        XCTAssertEqual(stats?.min.value, 2)
        XCTAssertEqual(stats?.max.value, 6)
        XCTAssertEqual(stats?.average, 4)
        XCTAssertEqual(stats?.count, 5)
        XCTAssertTrue(buffer.samples(from: time(20), to: time(30)).isEmpty)
        XCTAssertTrue(buffer.samples(from: time(5), to: time(1)).isEmpty)
    }

    func test_removeSamplesBefore_dropsOldOnes() {
        var buffer = MonitorTrendBuffer()
        for i in 0..<10 { buffer.append(Double(i), at: time(Double(i))) }
        buffer.removeSamples(before: time(7))
        XCTAssertEqual(buffer.samples.map(\.value), [7, 8, 9])
    }

    func test_trendDirection() {
        var buffer = MonitorTrendBuffer()
        XCTAssertEqual(buffer.trend(), .unknown)
        buffer.append(10, at: time(0))
        buffer.append(12, at: time(1))
        XCTAssertEqual(buffer.trend(), .up)
        buffer.append(5, at: time(2))
        XCTAssertEqual(buffer.trend(), .down)
        buffer.append(5, at: time(3))
        XCTAssertEqual(buffer.trend(), .stable)
        // Frozen at an earlier time (pause).
        XCTAssertEqual(buffer.trend(upTo: time(1)), .up)
    }

    func test_clockOffset_followsNewestSample() {
        var buffer = MonitorTrendBuffer()
        buffer.append(1, at: time(100), receivedAt: time(40))
        XCTAssertEqual(buffer.clockOffset, 60, accuracy: 0.001)
    }

    func test_clockOffset_prefersServerTimestamp_overStaleSourceTime() {
        var buffer = MonitorTrendBuffer()
        // A setpoint unchanged for two hours: old source time, fresh server time.
        buffer.append(1, at: time(0), receivedAt: time(7_200), serverTime: time(7_201))
        XCTAssertEqual(buffer.clockOffset, 1, accuracy: 0.001)
        XCTAssertEqual(buffer.lastReceivedAt, time(7_200))
        // An out-of-order sample with a server time still measures the clock.
        buffer.append(2, at: time(-10), receivedAt: time(7_300), serverTime: time(7_302))
        XCTAssertEqual(buffer.clockOffset, 2, accuracy: 0.001)
        // Without one, an older sample leaves the offset alone.
        buffer.append(3, at: time(-5), receivedAt: time(7_400))
        XCTAssertEqual(buffer.clockOffset, 2, accuracy: 0.001)
        XCTAssertEqual(buffer.lastReceivedAt, time(7_400))
    }

    func test_duplicateSamples_areRecordedOnce() {
        var buffer = MonitorTrendBuffer()
        buffer.append(1, at: time(0))
        buffer.append(1, at: time(0))
        buffer.append(2, at: time(2))
        // A late duplicate of an older sample (second subscription, slower publish).
        buffer.append(1, at: time(0))
        buffer.append(2, at: time(2))
        // Same time, other value: a real sample.
        buffer.append(5, at: time(2))
        XCTAssertEqual(buffer.samples.map(\.value), [1, 2, 5])
        XCTAssertEqual(buffer.receivedCount, 3)
    }

    func test_downsample_keepsExtremes_andLimit() {
        var buffer = MonitorTrendBuffer(capacity: 20_000)
        for i in 0..<10_000 {
            let spike = i == 4_321 ? 1_000.0 : (i == 7_000 ? -1_000.0 : sin(Double(i) / 100))
            buffer.append(spike, at: time(Double(i) / 10))
        }
        let reduced = MonitorTrendBuffer.downsample(buffer.samples, maxPoints: 500)
        XCTAssertLessThanOrEqual(reduced.count, 500)
        XCTAssertTrue(reduced.contains { $0.value == 1_000 })
        XCTAssertTrue(reduced.contains { $0.value == -1_000 })
        XCTAssertEqual(reduced, reduced.sorted { $0.time < $1.time })
        // Small inputs stay as they are.
        XCTAssertEqual(MonitorTrendBuffer.downsample(buffer.samples.prefix(10), maxPoints: 500).count, 10)
    }

    func test_windows_zoomSteps() {
        XCTAssertEqual(MonitorTrendWindow.fiveMinutes.zoomedIn, .oneMinute)
        XCTAssertEqual(MonitorTrendWindow.fiveMinutes.zoomedOut, .fifteenMinutes)
        XCTAssertNil(MonitorTrendWindow.oneMinute.zoomedIn)
        XCTAssertNil(MonitorTrendWindow.oneHour.zoomedOut)
        XCTAssertEqual(MonitorTrendWindow.retention, MonitorTrendWindow.oneHour.seconds)
    }

    func test_merge_interleaves_dropsDuplicates_andTrims() {
        var own = MonitorTrendBuffer(capacity: 5)
        for t in [0.0, 2, 4] { own.append(t, at: time(t)) }
        var other = MonitorTrendBuffer(capacity: 5)
        for t in [1.0, 2, 3, 5] { other.append(t, at: time(t)) }
        own.merge(other)
        // 0...5 with the shared sample at 2 once, then trimmed to the newest 5.
        XCTAssertEqual(own.samples.map(\.value), [1, 2, 3, 4, 5])
        XCTAssertEqual(own.samples.map(\.time), (1...5).map { time(Double($0)) })
        // Received counts add up once; extremes span both trends.
        XCTAssertEqual(own.receivedCount, 7)
        XCTAssertEqual(own.sessionMin?.value, 0)
        XCTAssertEqual(own.sessionMax?.value, 5)
    }

    func test_merge_ofTwoFullTrends_keepsTheNewestInOrder() {
        var own = MonitorTrendBuffer()
        var other = MonitorTrendBuffer()
        for i in 0..<MonitorTrendBuffer.defaultCapacity {
            own.append(Double(i), at: time(Double(i) * 2))
            other.append(Double(i), at: time(Double(i) * 2 + 1))
        }
        own.merge(other)
        XCTAssertEqual(own.count, MonitorTrendBuffer.defaultCapacity)
        XCTAssertEqual(own.last?.time, time(Double(MonitorTrendBuffer.defaultCapacity) * 2 - 1))
        XCTAssertTrue(zip(own.samples, own.samples.dropFirst()).allSatisfy { $0.time <= $1.time })
    }

    @MainActor
    func test_seriesNames_numberEqualDisplayNames() {
        XCTAssertEqual(MonitorTrendPanel.seriesNames(["A", "B", "A", "A"]), ["A", "B", "A (2)", "A (3)"])
    }
}
