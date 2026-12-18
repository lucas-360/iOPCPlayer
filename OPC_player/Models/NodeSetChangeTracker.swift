//
//  NodeSetChangeTracker.swift
//  OPC_player
//
//  Change signal of the NodeSet editing models. Every model property reports
//  its edits here; the editors react once per burst of edits (after a short
//  pause) to refresh the unsaved-changes state and to record an undo step
//  for field edits. Which document changed is decided by comparing snapshots,
//  so a single app-wide counter is enough.
//  Author: Lucas Abdulwahed
//

import Foundation

@MainActor
@Observable
final class NodeSetChangeTracker {

    static let shared = NodeSetChangeTracker()

    /// Updated once per burst of edits, after `settleDelay` without further
    /// edits. Editors observe it (cheap: one notification per burst).
    private(set) var settledRevision = 0

    /// Bumped on every single model edit (not observed).
    @ObservationIgnored private(set) var revision = 0

    @ObservationIgnored private var lastChange = ContinuousClock.now
    @ObservationIgnored private var settleTask: Task<Void, Never>?

    /// Pause after the last edit before the burst counts as finished.
    static let settleDelay: Duration = .milliseconds(450)

    @ObservationIgnored private var ignoreDepth = 0

    /// Run `body` without reporting edits (building temporary objects such
    /// as the exported form of a project, which no document owns).
    func ignoringChanges<Result>(_ body: () throws -> Result) rethrows -> Result {
        ignoreDepth += 1
        defer { ignoreDepth -= 1 }
        return try body()
    }

    /// Called by the model classes for every edit.
    func noteChange() {
        guard ignoreDepth == 0 else { return }
        revision &+= 1
        lastChange = .now
        guard settleTask == nil else { return }
        settleTask = Task { [weak self] in
            await self?.waitForPause()
        }
    }

    private func waitForPause() async {
        while true {
            let remaining = lastChange.advanced(by: Self.settleDelay) - .now
            if remaining <= .zero { break }
            try? await Task.sleep(for: remaining)
        }
        settleTask = nil
        settledRevision = revision
    }
}

/// Shorthand for the `didSet` observers of the model classes.
@MainActor
func noteNodeSetModelChange() {
    NodeSetChangeTracker.shared.noteChange()
}
