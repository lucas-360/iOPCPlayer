//
//  BridgeExecutor.swift
//  OPC_player
//
//  Runs blocking bridge calls on a serial queue per connection
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Synchronization

/// A blocking bridge call waits for the network (up to the request timeout)
/// and for the C++ client lock. Running it on a connection's own serial
/// queue keeps those waits off the cooperative thread pool, so a hung server
/// cannot starve other connections, the database actor or parsing tasks.
/// The C++ client serializes service calls anyway, so a serial queue costs
/// no parallelism.
///
/// A call cancelled before its turn never reaches the server; one already
/// running finishes (the bridge cannot be interrupted) and its result is
/// dropped with `CancellationError`.
nonisolated final class BridgeExecutor: Sendable {
    private let queue: DispatchQueue
    /// Set by `invalidate()` (teardown): queued calls fail instead of running.
    private let invalidated = Atomic<Bool>(false)

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    /// Discovery and other calls without a connection: a shared concurrent queue.
    static let discovery = BridgeExecutor(concurrentLabel: "com.opcplayer.bridge.discovery")

    private init(concurrentLabel: String) {
        queue = DispatchQueue(label: concurrentLabel, qos: .userInitiated, attributes: .concurrent)
    }

    /// Queued calls that have not started fail with `CancellationError`.
    func invalidate() {
        invalidated.store(true, ordering: .releasing)
    }

    var isInvalidated: Bool { invalidated.load(ordering: .acquiring) }

    func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let cancelled = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
                queue.async { [self] in
                    if cancelled.isSet || isInvalidated {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    continuation.resume(with: Result { try body() })
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }

    /// Teardown (stop worker, CloseSession) on its own thread: it must not
    /// wait behind queued calls, and the C++ client copes with a call that is
    /// still running.
    static func teardown(_ body: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                body()
                continuation.resume()
            }
        }
    }
}

/// One-way flag shared between a task's cancellation handler and its job.
nonisolated private final class CancelFlag: Sendable {
    private let value = Atomic<Bool>(false)
    var isSet: Bool { value.load(ordering: .acquiring) }
    func set() { value.store(true, ordering: .releasing) }
}
