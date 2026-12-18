//
//  PerformanceRunStats.swift
//  OPC_player
//
//  Statistics of one performance run: latency, errors, Bad results,
//  notifications per time slice, pacing and verdict (no UI, no clock)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

/// Every input carries its run-time offset (seconds since start, measured on
/// a monotonic clock), so a wall-clock jump can't produce a negative slice.
nonisolated struct PerformanceRunStats: Sendable {
    /// Latency and errors of one slice of the run (chart resolution).
    struct Bucket: Identifiable, Sendable {
        let id: Int
        /// Wall-clock start, for the export.
        let start: Date
        var histogram = LatencyHistogram()
        var errors = 0
        var badReads = 0
        var notifications = 0

        mutating func merge(_ other: Bucket) {
            histogram.merge(other.histogram)
            errors += other.errors
            badReads += other.badReads
            notifications += other.notifications
        }
    }

    /// One benchmark read: its latency, or nil when it failed.
    struct Sample: Sendable, Equatable {
        let latencyMs: Double?
        let isBad: Bool
    }

    /// One chart point: a read (benchmark) or a slice (long run).
    struct ChartPoint: Identifiable, Sendable, Equatable {
        let id: Int
        let x: Double
        /// Nil when no read of this point got an answer.
        let p50: Double?
        let p95: Double?
        /// Failed reads and reads with a Bad status.
        let errors: Int
    }

    enum Verdict: Sendable { case running, stable, degraded, unstable }

    /// More slices than this: neighbours are merged and the slice doubles,
    /// so an "until stopped" run keeps constant memory and chart cost.
    static let maxBuckets = 240
    static let maxErrorKinds = 10
    static let maxChartPoints = 500

    private(set) var bucketSeconds: TimeInterval
    private(set) var buckets: [Bucket] = []
    private(set) var histogram = LatencyHistogram()
    private(set) var samples: [Sample] = []
    /// Reads that got an answer (also those with a Bad status).
    private(set) var requests = 0
    /// Reads without an answer (timeout, rejected, connection gone).
    private(set) var errors = 0
    /// Answered reads with at least one Bad value.
    private(set) var badReads = 0
    /// Answered reads with an Uncertain value (reported, not an error).
    private(set) var uncertainReads = 0
    private(set) var notifications = 0
    /// Message → count, at most `maxErrorKinds` distinct messages.
    private(set) var lastErrors: [String: Int] = [:]
    private let keepsSamples: Bool

    init(bucketSeconds: TimeInterval, keepsSamples: Bool) {
        self.bucketSeconds = max(bucketSeconds, 0.001)
        self.keepsSamples = keepsSamples
    }

    var attempts: Int { requests + errors }

    /// Failed reads and reads answered with a Bad status, of all reads.
    var errorRate: Double { attempts > 0 ? Double(errors + badReads) / Double(attempts) : 0 }

    // Recording

    /// - Parameters:
    ///   - badStatus: name of the first Bad status and its node, for the error list.
    ///   - offset: run time of the answer in seconds; `now` its wall-clock time.
    mutating func record(latencyMs: Double, badValues: Int, uncertainValues: Int, badStatus: String?,
                         at offset: TimeInterval, now: Date) {
        requests += 1
        histogram.record(latencyMs)
        let index = bucket(at: offset, now: now)
        buckets[index].histogram.record(latencyMs)
        if badValues > 0 {
            badReads += 1
            buckets[index].badReads += 1
            noteError(badStatus ?? String(localized: "Bad status"))
        }
        if uncertainValues > 0 { uncertainReads += 1 }
        if keepsSamples { samples.append(Sample(latencyMs: latencyMs, isBad: badValues > 0)) }
    }

    mutating func record(error message: String, at offset: TimeInterval, now: Date) {
        errors += 1
        let index = bucket(at: offset, now: now)
        buckets[index].errors += 1
        noteError(message)
        if keepsSamples { samples.append(Sample(latencyMs: nil, isBad: true)) }
    }

    mutating func addNotifications(_ count: Int, at offset: TimeInterval, now: Date) {
        guard count > 0 else { return }
        notifications += count
        let index = bucket(at: offset, now: now)
        buckets[index].notifications += count
    }

    private mutating func noteError(_ message: String) {
        if lastErrors[message] != nil || lastErrors.count < Self.maxErrorKinds {
            lastErrors[message, default: 0] += 1
        }
    }

    /// Slice for `offset`; missing slices before it are added empty.
    private mutating func bucket(at offset: TimeInterval, now: Date) -> Int {
        var index = Self.bucketIndex(offset: offset, bucketSeconds: bucketSeconds)
        while index >= Self.maxBuckets {
            mergeNeighbours()
            index = Self.bucketIndex(offset: offset, bucketSeconds: bucketSeconds)
        }
        while buckets.count <= index {
            let id = buckets.count
            // Wall clock derived from the answer's time, so a Mac that slept
            // (run time stood still) still exports real times afterwards.
            let start = now.addingTimeInterval(Double(id) * bucketSeconds - offset)
            buckets.append(Bucket(id: id, start: start))
        }
        return index
    }

    private mutating func mergeNeighbours() {
        var merged: [Bucket] = []
        merged.reserveCapacity(buckets.count / 2 + 1)
        for pairStart in stride(from: 0, to: buckets.count, by: 2) {
            var bucket = Bucket(id: merged.count, start: buckets[pairStart].start)
            bucket.merge(buckets[pairStart])
            if pairStart + 1 < buckets.count { bucket.merge(buckets[pairStart + 1]) }
            merged.append(bucket)
        }
        buckets = merged
        bucketSeconds *= 2
    }

    /// Never negative and never trapping, whatever the offset.
    static func bucketIndex(offset: TimeInterval, bucketSeconds: TimeInterval) -> Int {
        guard bucketSeconds > 0, offset.isFinite, offset > 0 else { return 0 }
        return Int(min(offset / bucketSeconds, 1_000_000_000))
    }

    // Pacing

    /// Next read slot of a paced run (offsets since start). Being late by
    /// less than one interval reads at once; later than that, the schedule
    /// starts again at `now` and the skipped slots are counted as missed —
    /// never a burst of catch-up reads after a hang or a sleeping Mac.
    static func nextSlot(after slot: Duration, now: Duration, interval: Duration) -> (next: Duration, missed: Int) {
        let due = slot + interval
        guard interval > .zero, now - due >= interval else { return (due, 0) }
        // Tiny epsilon: Duration division goes through Double.
        let missed = Int(((now - due) / interval + 1e-9).rounded(.down))
        return (now, missed)
    }

    // Verdict

    /// Stable: no drops, no Bad results, under 0.5 % errors and 99.9 %
    /// availability. Unstable: drops or over 5 % errors (Bad included).
    static func verdict(isRunning: Bool, drops: Int, errorRate: Double, badReads: Int,
                        availability: Double) -> Verdict {
        if isRunning { return .running }
        if drops > 0 || errorRate > 0.05 { return .unstable }
        if badReads > 0 || errorRate > 0.005 || availability < 0.999 { return .degraded }
        return .stable
    }

    // Chart

    /// Benchmark reads as at most `maxPoints` points: wider steps show the
    /// mean (p50 line) and the slowest read (p95 area) of each step.
    static func chartPoints(samples: [Sample], maxPoints: Int = maxChartPoints) -> [ChartPoint] {
        guard !samples.isEmpty else { return [] }
        let step = max(1, Int((Double(samples.count) / Double(max(maxPoints, 1))).rounded(.up)))
        return stride(from: 0, to: samples.count, by: step).map { start in
            let slice = samples[start..<min(start + step, samples.count)]
            let latencies = slice.compactMap(\.latencyMs)
            let mean = latencies.isEmpty ? nil : latencies.reduce(0, +) / Double(latencies.count)
            return ChartPoint(id: start, x: Double(start + 1), p50: mean, p95: latencies.max(),
                              errors: slice.count { $0.isBad })
        }
    }

    /// Long-run slices; x in minutes since the start.
    func bucketChartPoints() -> [ChartPoint] {
        buckets.map { bucket in
            let answered = bucket.histogram.total > 0
            return ChartPoint(id: bucket.id, x: Double(bucket.id) * bucketSeconds / 60,
                              p50: answered ? bucket.histogram.percentile(0.5) : nil,
                              p95: answered ? bucket.histogram.percentile(0.95) : nil,
                              errors: bucket.errors + bucket.badReads)
        }
    }
}
