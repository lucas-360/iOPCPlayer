//
//  BenchmarkSession.swift
//  OPC_player
//
//  Read benchmark on a dedicated session and thread, timed around the
//  blocking bridge call
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Synchronization

/// The benchmark opens its own session (connection settings of the measured
/// server, no event loop) and reads on its own thread. Nothing else waits in
/// front of a request: not the working connection's event loop, not the main
/// actor, not chart rendering. The time is taken right around the blocking
/// Read call, so it is network plus server.
nonisolated final class BenchmarkSession: Sendable {
    /// One read; `offset` is its run time in seconds.
    struct Read: Sendable {
        let latencyMs: Double?
        let badValues: Int
        let uncertainValues: Int
        let badStatus: String?
        let error: String?
        let offset: TimeInterval
        let time: Date
    }

    enum State: Sendable, Equatable {
        case connecting
        case running
        /// `error` when the session couldn't be opened or was lost.
        case finished(error: String?)
    }

    private let cancelled = Atomic<Bool>(false)
    private let pending = Mutex<[Read]>([])
    private let state = Mutex<State>(.connecting)

    var currentState: State { state.withLock { $0 } }
    var isFinished: Bool { if case .finished = currentState { true } else { false } }

    func cancel() { cancelled.store(true, ordering: .relaxed) }

    /// Reads finished since the last call.
    func takeReads() -> [Read] {
        pending.withLock { reads in
            defer { reads.removeAll(keepingCapacity: true) }
            return reads
        }
    }

    func start(endpointUrl: String, config: StressClientConfig, nodes: [OPCUANodeId], iterations: Int,
               clock: SuspendingClock, start: SuspendingClock.Instant) {
        let thread = Thread { [self] in
            run(endpointUrl: endpointUrl, config: config, nodes: nodes, iterations: iterations,
                clock: clock, start: start)
        }
        thread.name = "com.opcplayer.benchmark"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func run(endpointUrl: String, config: StressClientConfig, nodes: [OPCUANodeId], iterations: Int,
                     clock: SuspendingClock, start: SuspendingClock.Instant) {
        let client = OPCUAClient(config: config.config)
        do {
            try client.connect(toEndpoint: endpointUrl)
        } catch {
            state.withLock { $0 = .finished(error: error.localizedDescription) }
            return
        }
        state.withLock { $0 = .running }
        let objcNodes = nodes.map { $0.toObjC() }
        let valueAttribute = [NSNumber(value: 13)]
        var lostConnection: String?
        var count = 0
        while count < iterations, !cancelled.load(ordering: .relaxed) {
            let began = DispatchTime.now().uptimeNanoseconds
            let read: Read
            do {
                let values = try client.readAttributes(valueAttribute, ofNodes: objcNodes)
                let ms = Double(DispatchTime.now().uptimeNanoseconds - began) / 1_000_000
                let statuses = values.map { OPCUAStatusCode(code: $0.status.code) }
                let firstBad = statuses.firstIndex { $0.isBad }
                read = Read(latencyMs: ms, badValues: statuses.count { $0.isBad },
                            uncertainValues: statuses.count { $0.isUncertain },
                            badStatus: firstBad.map { Self.badStatusText(statuses[$0], node: nodes, at: $0) },
                            error: nil, offset: Self.seconds(clock.now - start), time: Date())
            } catch {
                read = Read(latencyMs: nil, badValues: 0, uncertainValues: 0, badStatus: nil,
                            error: error.localizedDescription, offset: Self.seconds(clock.now - start), time: Date())
                if !client.isConnected { lostConnection = error.localizedDescription }
            }
            pending.withLock { $0.append(read) }
            count += 1
            if lostConnection != nil { break }
        }
        client.disconnect()
        state.withLock { $0 = .finished(error: lostConnection) }
    }

    /// "BadNodeIdUnknown: ns=2;s=Speed" — one entry per status and node.
    static func badStatusText(_ status: OPCUAStatusCode, node nodes: [OPCUANodeId], at index: Int) -> String {
        let node = nodes.indices.contains(index) ? nodes[index].toString() : "?"
        return "\(status.name): \(node)"
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
