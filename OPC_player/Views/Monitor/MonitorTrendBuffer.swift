//
//  MonitorTrendBuffer.swift
//  OPC_player
//
//  Time-based sample history of a monitored item: ring buffer, statistics, downsampling
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

/// One numeric sample of a monitored item.
nonisolated struct MonitorSample: Sendable, Equatable {
    let time: Date
    let value: Double
}

/// Direction of the last change (mapped to TrendIndicatorView in the views).
nonisolated enum MonitorTrendDirection: Sendable, Equatable {
    case up, down, stable, unknown
}

/// Time-ordered samples of one monitored item. Appending is amortized O(1):
/// old samples are dropped by moving a start index, the array is compacted
/// only once that garbage outweighs the live part.
nonisolated struct MonitorTrendBuffer: Sendable {
    nonisolated struct Stats: Sendable, Equatable {
        var min: MonitorSample
        var max: MonitorSample
        var average: Double
        var count: Int
    }

    /// Upper bound per item when nothing else limits it (~160 KB).
    static let defaultCapacity = 10_000

    private var storage: [MonitorSample] = []
    private var start = 0
    private(set) var capacity: Int
    /// Extremes since the item was added or the trends were reset; they
    /// outlive samples that dropped out of the buffer.
    private(set) var sessionMin: MonitorSample?
    private(set) var sessionMax: MonitorSample?
    /// Samples received since added/reset (also those no longer buffered).
    private(set) var receivedCount = 0
    /// Server clock minus local receive time of the newest sample, so a time
    /// window ends at the server's "now". Measured on the server timestamp
    /// when there is one: the source timestamp of a value that has not changed
    /// for hours would move the window hours into the past.
    private(set) var clockOffset: TimeInterval = 0
    /// Local time the newest sample arrived (nil before the first one).
    private(set) var lastReceivedAt: Date?

    init(capacity: Int = MonitorTrendBuffer.defaultCapacity) {
        self.capacity = Swift.max(capacity, 2)
    }

    var count: Int { storage.count - start }
    var isEmpty: Bool { count == 0 }
    var samples: ArraySlice<MonitorSample> { storage[start...] }
    var last: MonitorSample? { count > 0 ? storage[storage.count - 1] : nil }
    var first: MonitorSample? { count > 0 ? storage[start] : nil }

    /// `serverTime` (the server timestamp) measures the clock offset; without
    /// it the sample time does, for samples that are the newest.
    mutating func append(_ value: Double, at time: Date, receivedAt: Date? = nil, serverTime: Date? = nil) {
        // NaN/±inf cannot be plotted and would poison min/max/average.
        guard value.isFinite else { return }
        let sample = MonitorSample(time: time, value: value)
        // The same value change seen twice: the node is monitored in two
        // subscriptions and both feed this trend.
        if let last, last == sample { return }
        let isNewest = last.map { time >= $0.time } ?? true
        if isNewest {
            storage.append(sample)
        } else {
            // Queued values with source timestamps can arrive out of order.
            let position = index(atOrAfter: time, strictlyAfter: true)
            if position > start, storage[position - 1] == sample { return }
            storage.insert(sample, at: position)
        }
        if let receivedAt {
            if let serverTime {
                clockOffset = serverTime.timeIntervalSince(receivedAt)
            } else if isNewest {
                clockOffset = time.timeIntervalSince(receivedAt)
            }
            lastReceivedAt = receivedAt
        }
        receivedCount += 1
        if sessionMin.map({ value < $0.value }) ?? true { sessionMin = sample }
        if sessionMax.map({ value > $0.value }) ?? true { sessionMax = sample }
        trimToCapacity()
    }

    /// Takes over the samples and extremes of `other`, a trend of the same
    /// node (an item moved into a subscription that monitors the node, or
    /// values that arrived for the new item before the move was announced).
    /// One O(n + m) pass over both sorted slices (inserting one by one would be
    /// O(n * m) for two full overlapping trends); a sample both trends
    /// received (same time and value) is kept once. On equal times the own
    /// samples come first, as `append` would order them.
    mutating func merge(_ other: MonitorTrendBuffer) {
        let mine = samples, theirs = other.samples
        if !theirs.isEmpty {
            var merged: [MonitorSample] = []
            merged.reserveCapacity(mine.count + theirs.count)
            var i = mine.startIndex, j = theirs.startIndex
            while i < mine.endIndex || j < theirs.endIndex {
                let next: MonitorSample
                if j == theirs.endIndex || (i < mine.endIndex && mine[i].time <= theirs[j].time) {
                    next = mine[i]
                    i += 1
                } else {
                    next = theirs[j]
                    j += 1
                }
                if merged.last != next { merged.append(next) }
            }
            storage = merged
            start = 0
        }
        receivedCount += other.receivedCount
        // The newer clock reading wins.
        if let received = other.lastReceivedAt, lastReceivedAt.map({ received > $0 }) ?? true {
            lastReceivedAt = received
            clockOffset = other.clockOffset
        }
        if let low = other.sessionMin, sessionMin.map({ low.value < $0.value }) ?? true { sessionMin = low }
        if let high = other.sessionMax, sessionMax.map({ high.value > $0.value }) ?? true { sessionMax = high }
        trimToCapacity()
    }

    mutating func setCapacity(_ newCapacity: Int) {
        capacity = Swift.max(newCapacity, 2)
        trimToCapacity()
    }

    /// Drops samples older than `cutoff` (retention window).
    mutating func removeSamples(before cutoff: Date) {
        let index = index(atOrAfter: cutoff, strictlyAfter: false)
        if index > start { start = index }
        compactIfNeeded()
    }

    private mutating func trimToCapacity() {
        let overflow = count - capacity
        if overflow > 0 { start += overflow }
        compactIfNeeded()
    }

    private mutating func compactIfNeeded() {
        guard start > 1024, start * 2 > storage.count else { return }
        storage.removeFirst(start)
        start = 0
    }

    /// First storage index whose time is >= `time` (> with `strictlyAfter`).
    private func index(atOrAfter time: Date, strictlyAfter: Bool) -> Int {
        var low = start, high = storage.count
        while low < high {
            let mid = (low + high) / 2
            let before = strictlyAfter ? storage[mid].time <= time : storage[mid].time < time
            if before { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Samples with `from <= time <= to`.
    func samples(from: Date, to: Date) -> ArraySlice<MonitorSample> {
        guard from <= to else { return [] }
        let lower = index(atOrAfter: from, strictlyAfter: false)
        let upper = index(atOrAfter: to, strictlyAfter: true)
        return lower < upper ? storage[lower..<upper] : []
    }

    /// The newest `limit` values at or before `end` (all when `end` is nil).
    func recentValues(_ limit: Int, upTo end: Date? = nil) -> [Double] {
        let upper = end.map { index(atOrAfter: $0, strictlyAfter: true) } ?? storage.count
        let lower = Swift.max(start, upper - Swift.max(limit, 0))
        guard lower < upper else { return [] }
        return storage[lower..<upper].map(\.value)
    }

    /// Direction of the last change up to `end`.
    func trend(upTo end: Date? = nil) -> MonitorTrendDirection {
        Self.trend(of: recentValues(2, upTo: end))
    }

    static func trend(of values: [Double]) -> MonitorTrendDirection {
        guard values.count >= 2 else { return .unknown }
        let last = values[values.count - 1], previous = values[values.count - 2]
        let threshold = abs(previous) * 0.001
        if last > previous + threshold { return .up }
        if last < previous - threshold { return .down }
        return .stable
    }

    /// Min, max and average of the samples in the window.
    func stats(from: Date, to: Date) -> Stats? {
        Self.stats(of: samples(from: from, to: to))
    }

    static func stats(of samples: some Collection<MonitorSample>) -> Stats? {
        guard var minSample = samples.first else { return nil }
        var maxSample = minSample
        var sum = 0.0
        for sample in samples {
            if sample.value < minSample.value { minSample = sample }
            if sample.value > maxSample.value { maxSample = sample }
            sum += sample.value
        }
        return Stats(min: minSample, max: maxSample, average: sum / Double(samples.count), count: samples.count)
    }

    /// At most about `maxPoints` samples for drawing: the time range is split
    /// into buckets and each bucket keeps its minimum and maximum (in time
    /// order), so spikes survive the reduction.
    static func downsample(_ samples: ArraySlice<MonitorSample>, maxPoints: Int) -> [MonitorSample] {
        guard maxPoints >= 4, samples.count > maxPoints,
              let first = samples.first?.time, let last = samples.last?.time, last > first else {
            return Array(samples)
        }
        let buckets = maxPoints / 2
        let span = last.timeIntervalSince(first)
        var result: [MonitorSample] = []
        result.reserveCapacity(buckets * 2)
        var bucket = -1
        var low: MonitorSample?
        var high: MonitorSample?
        func flush() {
            guard let low, let high else { return }
            if low == high {
                result.append(low)
            } else if low.time <= high.time {
                result.append(low); result.append(high)
            } else {
                result.append(high); result.append(low)
            }
        }
        for sample in samples {
            let index = Swift.min(buckets - 1, Int(sample.time.timeIntervalSince(first) / span * Double(buckets)))
            if index != bucket {
                flush()
                bucket = index
                low = sample
                high = sample
            } else {
                if let current = low, sample.value < current.value { low = sample }
                if let current = high, sample.value > current.value { high = sample }
            }
        }
        flush()
        return result
    }
}

/// Visible time span of the trend chart (the zoom levels).
nonisolated enum MonitorTrendWindow: Int, CaseIterable, Identifiable, Sendable {
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case oneHour = 3600

    static let storageKey = "monitorTrendWindow"
    /// How long samples are kept: the widest window.
    static let retention: TimeInterval = 3600

    var id: Int { rawValue }
    var seconds: TimeInterval { TimeInterval(rawValue) }

    var label: LocalizedStringKey {
        switch self {
        case .oneMinute:      return "1 min"
        case .fiveMinutes:    return "5 min"
        case .fifteenMinutes: return "15 min"
        case .oneHour:        return "1 h"
        }
    }

    var zoomedIn: MonitorTrendWindow? {
        Self.allCases.last { $0.rawValue < rawValue }
    }

    var zoomedOut: MonitorTrendWindow? {
        Self.allCases.first { $0.rawValue > rawValue }
    }
}
