//
//  StressTestEngine.swift
//  OPC_player
//
//  Multi-server load test: dedicated sessions, each on its own thread, so
//  the requests don't wait for the UI or for each other.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Synchronization

/// Workload of one stress run (the same for every server).
nonisolated struct StressTestSettings: Sendable, Equatable, Codable {
    var duration: TimeInterval = 180
    var sessionsPerServer = 2
    var readEnabled = true
    var readBatchSize = 10
    var browseEnabled = true
    var subscriptionEnabled = true
    var monitoredItemsPerSession = 10
    var samplingInterval: Double = 50
    /// Requests per second and session; 0 = as fast as the server answers.
    var requestRateLimit = 100
    var readNodeIds: [String] = ["i=2258", "i=2259", "i=2267", "i=2255", "i=2256"]

    enum CodingKeys: String, CodingKey {
        case duration, sessionsPerServer, readEnabled, readBatchSize, browseEnabled, subscriptionEnabled
        case monitoredItemsPerSession, samplingInterval, requestRateLimit, readNodeIds
    }
}

/// Fields missing in older saved settings get their default instead of
/// discarding everything (in an extension, so the memberwise init stays).
nonisolated extension StressTestSettings {
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self()
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? container.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        duration = value(.duration, defaults.duration)
        sessionsPerServer = value(.sessionsPerServer, defaults.sessionsPerServer)
        readEnabled = value(.readEnabled, defaults.readEnabled)
        readBatchSize = value(.readBatchSize, defaults.readBatchSize)
        browseEnabled = value(.browseEnabled, defaults.browseEnabled)
        subscriptionEnabled = value(.subscriptionEnabled, defaults.subscriptionEnabled)
        monitoredItemsPerSession = value(.monitoredItemsPerSession, defaults.monitoredItemsPerSession)
        samplingInterval = value(.samplingInterval, defaults.samplingInterval)
        requestRateLimit = value(.requestRateLimit, defaults.requestRateLimit)
        readNodeIds = value(.readNodeIds, defaults.readNodeIds)
    }
}

/// Log-scale latency histogram (about 4 % resolution, 0.01 ms to over 100 s);
/// constant memory however long the run is.
nonisolated struct LatencyHistogram: Sendable, Equatable {
    private static let base = 1.04
    private static let minMs = 0.01
    private static let bucketCount = 420

    private(set) var counts = [Int](repeating: 0, count: LatencyHistogram.bucketCount)
    private(set) var total = 0
    private(set) var maxMs = 0.0
    private(set) var sumMs = 0.0

    var meanMs: Double { total > 0 ? sumMs / Double(total) : 0 }

    mutating func record(_ ms: Double) {
        let value = max(ms, Self.minMs)
        let index = min(Int(log(value / Self.minMs) / log(Self.base)), Self.bucketCount - 1)
        counts[index] += 1
        total += 1
        sumMs += ms
        maxMs = max(maxMs, ms)
    }

    mutating func merge(_ other: LatencyHistogram) {
        for index in counts.indices { counts[index] += other.counts[index] }
        total += other.total
        sumMs += other.sumMs
        maxMs = max(maxMs, other.maxMs)
    }

    /// Upper edge of the bucket holding the `p` quantile (0...1).
    func percentile(_ p: Double) -> Double {
        guard total > 0 else { return 0 }
        let rank = max(1, Int((Double(total) * p).rounded(.up)))
        var seen = 0
        for (index, count) in counts.enumerated() {
            seen += count
            if seen >= rank {
                return min(Self.minMs * pow(Self.base, Double(index + 1)), maxMs)
            }
        }
        return maxMs
    }
}

/// How a connect attempt is counted: the first try of a session, a retry of
/// one that never came up, or the recovery of a dropped one.
nonisolated enum StressAttempt: Sendable {
    case initial, lateFirst, reconnect
}

/// Counters of one server, shared by its worker threads.
nonisolated final class StressTargetCollector: Sendable {
    struct State: Sendable {
        var operations = 0
        var errors = 0
        var badResults = 0
        var notifications = 0
        /// Sessions (or their subscription) lost during the run.
        var disconnects = 0
        var reconnects = 0
        /// Sessions that were up at least once (cumulative).
        var sessionsConnected = 0
        /// Sessions up right now.
        var sessionsUp = 0
        /// Sessions whose first attempt failed and that never came up.
        var sessionsFailed = 0
        /// Sessions that came up only after retrying.
        var sessionsLate = 0
        /// Subscriptions or monitored items the server refused.
        var subscriptionFailures = 0
        var readLatency = LatencyHistogram()
        var browseLatency = LatencyHistogram()
        var connectLatency = LatencyHistogram()
        var operationsPerSecond: [Int]
        var errorsPerSecond: [Int]
        var notificationsPerSecond: [Int]
        /// Error message → count (first 20 distinct messages).
        var errorMessages: [String: Int] = [:]

        init(seconds: Int) {
            operationsPerSecond = Array(repeating: 0, count: seconds + 2)
            errorsPerSecond = Array(repeating: 0, count: seconds + 2)
            notificationsPerSecond = Array(repeating: 0, count: seconds + 2)
        }

        fileprivate mutating func noteMessage(_ message: String) {
            if errorMessages[message] != nil || errorMessages.count < 20 {
                errorMessages[message, default: 0] += 1
            }
        }
    }

    enum Operation: Sendable { case read, browse }

    private let state: Mutex<State>

    init(seconds: Int) {
        state = Mutex(State(seconds: max(seconds, 0)))
    }

    func snapshot() -> State { state.withLock { $0 } }

    func recordOperation(_ operation: Operation, ms: Double, second: Int, badResults: Int = 0) {
        state.withLock { s in
            s.operations += 1
            s.badResults += badResults
            switch operation {
            case .read: s.readLatency.record(ms)
            case .browse: s.browseLatency.record(ms)
            }
            if s.operationsPerSecond.indices.contains(second) { s.operationsPerSecond[second] += 1 }
        }
    }

    func recordError(_ message: String, second: Int) {
        state.withLock { s in
            s.errors += 1
            if s.errorsPerSecond.indices.contains(second) { s.errorsPerSecond[second] += 1 }
            s.noteMessage(message)
        }
    }

    func recordNotifications(_ count: Int, second: Int) {
        state.withLock { s in
            s.notifications += count
            if s.notificationsPerSecond.indices.contains(second) { s.notificationsPerSecond[second] += count }
        }
    }

    func recordConnected(ms: Double, attempt: StressAttempt) {
        state.withLock { s in
            s.connectLatency.record(ms)
            s.sessionsUp += 1
            switch attempt {
            case .initial:
                s.sessionsConnected += 1
            case .lateFirst:
                s.sessionsConnected += 1
                s.sessionsLate += 1
                s.sessionsFailed = max(0, s.sessionsFailed - 1)
            case .reconnect:
                s.reconnects += 1
            }
        }
    }

    /// Only a failed first attempt marks the session as failed; retries are
    /// plain errors.
    func recordConnectFailed(_ message: String, second: Int, attempt: StressAttempt) {
        if attempt == .initial { state.withLock { $0.sessionsFailed += 1 } }
        recordError(message, second: second)
    }

    /// A session that was up is gone (dropped or closed at the end).
    func recordSessionDown() {
        state.withLock { $0.sessionsUp = max(0, $0.sessionsUp - 1) }
    }

    func recordDisconnect() { state.withLock { $0.disconnects += 1 } }

    /// Not a request error (no attempt behind it), but it degrades the result.
    func recordSubscriptionFailure(_ message: String, count: Int = 1) {
        state.withLock { s in
            s.subscriptionFailures += max(count, 1)
            s.noteMessage(message)
        }
    }
}

/// Deadline, stop request and finished threads of one run, shared by every
/// worker. Times come from a monotonic clock: a wall-clock jump neither ends
/// a run early nor files results under a negative second.
nonisolated final class StressRunControl: Sendable {
    let startDate: Date
    let duration: TimeInterval
    private let clock = ContinuousClock()
    private let start: ContinuousClock.Instant
    private let cancelled = Atomic<Bool>(false)
    private let stoppedAt = Mutex<ContinuousClock.Instant?>(nil)
    private let finished = Atomic<Int>(0)

    init(duration: TimeInterval) {
        startDate = Date()
        start = clock.now
        self.duration = duration
    }

    var isCancelled: Bool { cancelled.load(ordering: .relaxed) }
    var finishedWorkers: Int { finished.load(ordering: .relaxed) }
    var runSeconds: TimeInterval { Self.seconds(clock.now - start) }
    var second: Int { max(0, Int(runSeconds)) }
    var shouldStop: Bool { isCancelled || runSeconds >= duration }

    /// Run time that counts for the rates: up to the stop request (the
    /// sessions' teardown afterwards isn't load), at most the duration.
    var measuredSeconds: TimeInterval {
        let end = stoppedAt.withLock { $0 } ?? clock.now
        return min(max(Self.seconds(end - start), 0), duration)
    }

    /// The first call stamps the stop time; later ones don't move it.
    func cancel() {
        stoppedAt.withLock { if $0 == nil { $0 = clock.now } }
        cancelled.store(true, ordering: .relaxed)
    }

    func workerFinished() { finished.add(1, ordering: .relaxed) }

    static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}

/// Client config handed to a worker thread; only read there.
nonisolated struct StressClientConfig: @unchecked Sendable {
    let config: OPCClientConfig
}

/// One stress worker = a request session (reads, browses) and, if enabled, a
/// separate subscription session, each on its own thread. Separate sessions
/// because one with a running event loop makes requests wait for it, which
/// would measure this client instead of the server; separate threads because
/// every bridge call blocks, so a reconnect of one session must not pause
/// the other.
nonisolated enum StressWorker {
    /// Sessions one worker opens for `settings` (one thread each).
    static func sessionsPerWorker(_ settings: StressTestSettings) -> Int {
        (doesRequests(settings) ? 1 : 0) + (settings.subscriptionEnabled ? 1 : 0)
    }

    private static func doesRequests(_ settings: StressTestSettings) -> Bool {
        settings.readEnabled || settings.browseEnabled
    }

    /// Starts the worker's threads; each reports `control.workerFinished()`.
    static func start(endpointUrl: String, config: StressClientConfig, settings: StressTestSettings,
                      collector: StressTargetCollector, control: StressRunControl, name: String) {
        if doesRequests(settings) {
            spawn(name: "\(name).requests", control: control) {
                runRequests(endpointUrl: endpointUrl, config: config, settings: settings,
                            collector: collector, control: control)
            }
        }
        if settings.subscriptionEnabled {
            spawn(name: "\(name).subscription", control: control) {
                runSubscription(endpointUrl: endpointUrl, config: config, settings: settings,
                                collector: collector, control: control)
            }
        }
    }

    private static func spawn(name: String, control: StressRunControl, _ body: @escaping @Sendable () -> Void) {
        let thread = Thread {
            body()
            control.workerFinished()
        }
        thread.name = name
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private static func milliseconds(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    /// Plain session (no event loop).
    private static func connect(_ endpointUrl: String, config: StressClientConfig, collector: StressTargetCollector,
                                control: StressRunControl, attempt: StressAttempt) -> OPCUAClient? {
        let client = OPCUAClient(config: config.config)
        let started = DispatchTime.now().uptimeNanoseconds
        do {
            try client.connect(toEndpoint: endpointUrl)
        } catch {
            collector.recordConnectFailed(error.localizedDescription, second: control.second, attempt: attempt)
            return nil
        }
        collector.recordConnected(ms: milliseconds(since: started), attempt: attempt)
        return client
    }

    /// Sleeps `seconds` in short steps so a stop request ends it early.
    private static func pause(_ seconds: TimeInterval, control: StressRunControl) {
        let until = DispatchTime.now().uptimeNanoseconds + UInt64(max(seconds, 0) * 1e9)
        while !control.shouldStop, DispatchTime.now().uptimeNanoseconds < until {
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    // Requests

    private static func runRequests(endpointUrl: String, config: StressClientConfig, settings: StressTestSettings,
                                    collector: StressTargetCollector, control: StressRunControl) {
        let readNodes = settings.readNodeIds.compactMap { OPCUANodeId.parse($0)?.toObjC() }
        let batch = readNodes.isEmpty ? [] : (0..<max(settings.readBatchSize, 1)).map { readNodes[$0 % readNodes.count] }
        let doesReads = settings.readEnabled && !batch.isEmpty
        guard doesReads || settings.browseEnabled else { return }

        var client = connect(endpointUrl, config: config, collector: collector, control: control, attempt: .initial)
        var everUp = client != nil
        defer {
            if let client {
                client.disconnect()
                collector.recordSessionDown()
            }
        }

        let valueAttribute = [NSNumber(value: 13)]
        let browseTargets = [OPCUANodeId.objects.toObjC(), OPCUANodeId(numericId: 2253).toObjC()]
        let clock = ContinuousClock()
        let interval: Duration? = settings.requestRateLimit > 0 ? .seconds(1.0 / Double(settings.requestRateLimit)) : nil
        var nextSlot = clock.now
        var counter = 0

        while !control.shouldStop {
            // Bridge results are autoreleased ObjC objects; without a pool per
            // iteration this long-running thread would keep them until it ends.
            autoreleasepool {
                guard let current = client else {
                    // Reconnect the request session once per second.
                    pause(1, control: control)
                    if !control.shouldStop {
                        client = connect(endpointUrl, config: config, collector: collector, control: control,
                                         attempt: everUp ? .reconnect : .lateFirst)
                        if client != nil { everUp = true }
                    }
                    return
                }

                // One browse per three reads when both are on.
                let browse = settings.browseEnabled && (!doesReads || counter % 4 == 3)
                let started = DispatchTime.now().uptimeNanoseconds
                do {
                    if browse {
                        _ = try current.browseChildren(of: browseTargets[counter % browseTargets.count])
                        collector.recordOperation(.browse, ms: milliseconds(since: started), second: control.second)
                    } else {
                        let values = try current.readAttributes(valueAttribute, ofNodes: batch)
                        let bad = values.count { OPCUAStatusCode(code: $0.status.code).isBad }
                        collector.recordOperation(.read, ms: milliseconds(since: started), second: control.second,
                                                  badResults: bad)
                    }
                } catch {
                    collector.recordError(error.localizedDescription, second: control.second)
                    if !current.isConnected {
                        collector.recordDisconnect()
                        collector.recordSessionDown()
                        current.disconnect()
                        client = nil
                    }
                }
                counter += 1
                if let interval {
                    nextSlot += interval
                    let now = clock.now
                    if nextSlot > now {
                        Thread.sleep(forTimeInterval: StressRunControl.seconds(nextSlot - now))
                    } else if now - nextSlot > .seconds(1) {
                        nextSlot = now   // fell far behind: don't burst to catch up
                    }
                }
            }
        }
    }

    // Subscription

    /// Subscription session driven by this thread (no client event loop,
    /// hence no hidden reconnect inside the stack that would leave a session
    /// without its subscription).
    private final class SubscriptionSession {
        let client: OPCUAClient
        var subscriptionId: UInt32 = 0
        var nextSubscriptionAttempt: UInt64 = 0
        var nextProbe: UInt64 = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        let reconnectsAtStart: UInt64

        init(client: OPCUAClient) {
            self.client = client
            reconnectsAtStart = client.statistics.reconnects
        }
    }

    private static func openSubscriptionSession(_ endpointUrl: String, config: StressClientConfig,
                                                settings: StressTestSettings, collector: StressTargetCollector,
                                                control: StressRunControl, attempt: StressAttempt) -> SubscriptionSession? {
        guard let client = connect(endpointUrl, config: config, collector: collector,
                                   control: control, attempt: attempt) else { return nil }
        // Counted on the delivering thread (this worker's runIterate): the
        // count is all the test needs, so nothing is converted or queued on
        // the main thread, which stays free for the UI under load.
        client.notificationCountHandler = { _, count in
            collector.recordNotifications(Int(clamping: count), second: control.second)
        }
        let session = SubscriptionSession(client: client)
        createSubscription(on: session, settings: settings, collector: collector, control: control)
        return session
    }

    /// Subscription and items are created before this thread iterates, so no
    /// event loop competes with the setup calls. A refused subscription is
    /// tried again every 5 s.
    private static func createSubscription(on session: SubscriptionSession, settings: StressTestSettings,
                                           collector: StressTargetCollector, control: StressRunControl) {
        let client = session.client
        let params = OPCSubscriptionParameters.default()
        params.publishingInterval = max(settings.samplingInterval, 50)
        let subscriptionId: UInt32
        do {
            subscriptionId = try client.createSubscription(params).subscriptionId
        } catch {
            collector.recordSubscriptionFailure(error.localizedDescription)
            session.nextSubscriptionAttempt = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
            return
        }
        session.subscriptionId = subscriptionId
        let nodes = settings.readNodeIds.compactMap { OPCUANodeId.parse($0)?.toObjC() }
        let count = settings.monitoredItemsPerSession
        guard !nodes.isEmpty, count > 0, !control.shouldStop else { return }
        // Bulk requests (chunks of 500): one round trip per item made the
        // setup itself a load test and delayed the first notifications.
        let targets = (0..<count).map { nodes[$0 % nodes.count] }
        let parameters = (0..<count).map { index in
            let monitoring = OPCMonitoringParameters.default()
            monitoring.samplingInterval = settings.samplingInterval
            monitoring.queueSize = 1
            monitoring.clientHandle = UInt32(clamping: index + 1)
            return monitoring
        }
        do {
            let results = try client.createMonitoredItems(forNodes: targets, inSubscription: subscriptionId,
                                                          withParameters: parameters, maxPerCall: 0)
            // One message per distinct status keeps the error list readable.
            var rejected: [String: Int] = [:]
            for result in results where !result.isGood() {
                rejected[result.status.toString(), default: 0] += 1
            }
            for (status, n) in rejected.sorted(by: { $0.key < $1.key }) {
                collector.recordSubscriptionFailure(
                    String(localized: "\(n) monitored items rejected: \(status)"), count: n)
            }
        } catch {
            collector.recordSubscriptionFailure(error.localizedDescription)
        }
    }

    private static func closeSubscriptionSession(_ session: SubscriptionSession) {
        session.client.notificationCountHandler = nil
        // CloseSession deletes the subscription on the server too; no extra
        // round trip that could hang on a dead server.
        session.client.disconnect()
    }

    /// Up and still holding its subscription. Every 5 s a small read checks
    /// that the server still answers: a silent network outage leaves the
    /// session looking connected, and static values send no notifications.
    private static func isAlive(_ session: SubscriptionSession, now: UInt64) -> Bool {
        let client = session.client
        guard client.isConnected else { return false }
        if session.subscriptionId != 0 {
            if client.statistics.reconnects != session.reconnectsAtStart { return false }
            if !client.subscriptionIds.contains(NSNumber(value: session.subscriptionId)) { return false }
        }
        guard now >= session.nextProbe else { return true }
        session.nextProbe = now + 5_000_000_000
        let serverState = OPCUANodeId(numericId: 2259).toObjC()
        return (try? client.readAttributes([NSNumber(value: 13)], ofNodes: [serverState])) != nil
    }

    private static func runSubscription(endpointUrl: String, config: StressClientConfig, settings: StressTestSettings,
                                        collector: StressTargetCollector, control: StressRunControl) {
        var session = openSubscriptionSession(endpointUrl, config: config, settings: settings,
                                              collector: collector, control: control, attempt: .initial)
        var everUp = session != nil
        defer {
            if let session {
                closeSubscriptionSession(session)
                collector.recordSessionDown()
            }
        }
        var nextCheck = DispatchTime.now().uptimeNanoseconds + 1_000_000_000

        while !control.shouldStop {
            autoreleasepool {
                guard let current = session else {
                    pause(1, control: control)
                    if !control.shouldStop {
                        session = openSubscriptionSession(endpointUrl, config: config, settings: settings,
                                                          collector: collector, control: control,
                                                          attempt: everUp ? .reconnect : .lateFirst)
                        if session != nil { everUp = true }
                    }
                    return
                }
                if current.client.isConnected {
                    // Publish responses are processed (and notifications counted) here.
                    current.client.runIterate(withTimeout: 50)
                }
                let now = DispatchTime.now().uptimeNanoseconds
                guard !current.client.isConnected || now >= nextCheck else { return }
                nextCheck = now + 1_000_000_000
                if !isAlive(current, now: now) {
                    // Dropped, or the session survived without its subscription:
                    // counted as a drop and reopened, so it never stays silently dead.
                    collector.recordDisconnect()
                    collector.recordSessionDown()
                    closeSubscriptionSession(current)
                    session = nil
                } else if current.subscriptionId == 0, now >= current.nextSubscriptionAttempt {
                    createSubscription(on: current, settings: settings, collector: collector, control: control)
                }
            }
        }
    }
}
