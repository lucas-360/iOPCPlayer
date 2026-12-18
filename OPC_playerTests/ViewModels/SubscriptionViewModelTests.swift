//
//  SubscriptionViewModelTests.swift
//  OPC_playerTests
//
//  Event monitor settings (validation and "same filter on the wire") and the
//  condition-state folding of the Alarms view: refresh markers across batches,
//  branches, the main-branch id i=0 and the state cap. More folding cases
//  (overflow, Retain=false, RefreshRequired) are in SubscriptionPlanTests.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Testing
import Foundation
@testable import OPC_player

@MainActor
@Suite("Event monitor configuration")
struct EventMonitorConfigTests {

    private func config(filter: Bool, threshold: String, op: Int32 = 4) -> EventMonitorConfig {
        var config = EventMonitorConfig()
        config.severityFilterEnabled = filter
        config.severityThreshold = threshold
        config.severityOperator = op
        return config
    }

    @Test("A threshold must be a UInt16 while the filter is on", arguments: [
        ("500", true), (" 500 ", true), ("0", true), ("65535", true),
        ("65536", false), ("-1", false), ("", false), ("5e2", false), ("abc", false)
    ])
    func thresholdValidation(threshold: String, valid: Bool) {
        #expect((config(filter: true, threshold: threshold).validationMessage == nil) == valid)
        #expect(config(filter: false, threshold: threshold).validationMessage == nil,
                "An inactive filter is never invalid")
    }

    @Test func whereClauseDetails_onlyCountWhileTheFilterIsOn() {
        #expect(config(filter: false, threshold: "100", op: 2).isEquivalent(to: config(filter: false, threshold: "900")))
        #expect(!config(filter: true, threshold: "100").isEquivalent(to: config(filter: true, threshold: "900")))
        #expect(!config(filter: true, threshold: "500", op: 2).isEquivalent(to: config(filter: true, threshold: "500")))
        #expect(config(filter: true, threshold: " 500").isEquivalent(to: config(filter: true, threshold: "500 ")),
                "Whitespace around the threshold is ignored")
        #expect(!config(filter: true, threshold: "500").isEquivalent(to: config(filter: false, threshold: "500")))
    }

    @Test func requiredFields_areAlwaysSelected() {
        var withoutId = EventMonitorConfig()
        withoutId.fields.remove("EventId")
        var withId = withoutId
        withId.fields.insert("EventId")
        #expect(withoutId.isEquivalent(to: withId))
        #expect(EventMonitorConfig.requiredFields.isSubset(of: Set(withoutId.selectFields)))
        #expect(Set(withoutId.selectFields).count == withoutId.selectFields.count, "No field is selected twice")

        var extra = withId
        extra.fields.insert("2:Pressure")
        #expect(!extra.isEquivalent(to: withId), "Another selected field changes the filter")
    }

    @Test func baseEventType_meansNoTypeFilter() {
        var config = EventMonitorConfig()
        #expect(config.ofType == nil)
        config.eventType = EventTypeInfo(nodeId: OPCUANodeId(numericId: 2915), name: "AlarmConditionType")
        #expect(config.ofType == OPCUANodeId(numericId: 2915))
        #expect(!config.isEquivalent(to: EventMonitorConfig()))
    }

    @Test func onlyDisabledMonitoringCountsAsOff() {
        let node = OPCUANodeId(namespaceIndex: 2, numericId: 100)
        #expect(OPCUAMonitoredItem(id: 1, nodeId: node, displayName: "T").isEnabled)
        #expect(OPCUAMonitoredItem(id: 2, nodeId: node, displayName: "T", monitoringMode: .sampling).isEnabled)
        #expect(!OPCUAMonitoredItem(id: 2, nodeId: node, displayName: "T", monitoringMode: .sampling).isReporting)
        #expect(!OPCUAMonitoredItem(id: 3, nodeId: node, displayName: "T", monitoringMode: .disabled).isEnabled)
    }
}

@MainActor
@Suite("Condition state folding")
struct ConditionFoldingTests {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func condition(_ id: UInt32, branch: String? = nil, at offset: TimeInterval = 0,
                           message: String = "") -> OPCUAEvent {
        var fields: [String: OPCUAVariant] = ["Retain": OPCUAVariant(typedValue: .boolean(true), type: .boolean)]
        if let branch { fields["BranchId"] = OPCUAVariant(typedValue: .nodeId(branch), type: .nodeId) }
        return OPCUAEvent(sourceNode: OPCUANodeId(numericId: 2253), eventType: "i=2915", message: message,
                          timestamp: start.addingTimeInterval(offset), fields: fields,
                          conditionId: OPCUANodeId(namespaceIndex: 1, numericId: id))
    }

    private func marker(_ type: String) -> OPCUAEvent {
        OPCUAEvent(sourceNode: OPCUANodeId(numericId: 2253), eventType: type)
    }

    private func fold(_ events: [OPCUAEvent], into states: [String: OPCUAEvent] = [:],
                      _ tracker: inout SubscriptionViewModel.ConditionTracker) -> [String: OPCUAEvent] {
        SubscriptionViewModel.foldConditionEvents(events, into: states, now: start, tracker: &tracker)
    }

    @Test func latestEventPerCondition_wins() {
        var tracker = SubscriptionViewModel.ConditionTracker()
        let states = fold([condition(1, message: "old"), condition(2), condition(1, message: "new")], &tracker)
        #expect(states.count == 2)
        #expect(states["ns=1;i=1"]?.message == "new")
    }

    @Test func refreshEnd_withoutStart_removesNothing() {
        var tracker = SubscriptionViewModel.ConditionTracker()
        var states = fold([condition(1), condition(2)], &tracker)
        states = fold([marker("i=2788")], into: states, &tracker)
        #expect(states.count == 2)
        #expect(tracker.refreshedKeys == nil)
    }

    @Test func refreshMarkers_spanSeveralBatches() {
        var tracker = SubscriptionViewModel.ConditionTracker()
        var states = fold([condition(1), condition(2), condition(3)], &tracker)
        states = fold([marker("i=2787"), condition(1)], into: states, &tracker)
        #expect(tracker.refreshedKeys == ["ns=1;i=1"], "The refresh is still running")
        #expect(states.count == 3, "Nothing goes before RefreshEnd")
        states = fold([condition(3)], into: states, &tracker)
        states = fold([marker("i=2788")], into: states, &tracker)
        #expect(Set(states.keys) == ["ns=1;i=1", "ns=1;i=3"])
        #expect(tracker.refreshedKeys == nil)
    }

    @Test func branches_areSeparateFromTheirCondition_andI0IsTheMainBranch() {
        var tracker = SubscriptionViewModel.ConditionTracker()
        let states = fold([condition(1), condition(1, branch: "i=77"), condition(2, branch: "i=0")], &tracker)
        #expect(Set(states.keys) == ["ns=1;i=1", "ns=1;i=1#i=77", "ns=1;i=2"])
    }

    @Test func refreshEnd_dropsBranchesThatWereNotResent() {
        var tracker = SubscriptionViewModel.ConditionTracker()
        var states = fold([condition(1), condition(1, branch: "i=77")], &tracker)
        states = fold([marker("i=2787"), condition(1), marker("i=2788")], into: states, &tracker)
        #expect(Set(states.keys) == ["ns=1;i=1"])
    }

    @Test func eventsWithoutCondition_areIgnored() {
        var tracker = SubscriptionViewModel.ConditionTracker()
        let plain = OPCUAEvent(sourceNode: OPCUANodeId(numericId: 2253), eventType: "i=2041")
        #expect(fold([plain], &tracker).isEmpty)
    }

    @Test func refolding_theSameEvents_isIdempotent() {
        // The log cap can drop the last processed event; everything is then folded again.
        var tracker = SubscriptionViewModel.ConditionTracker()
        let events = [condition(1), condition(2, branch: "i=5"), condition(1, message: "later")]
        let once = fold(events, &tracker)
        let twice = fold(events, into: once, &tracker)
        #expect(Set(once.keys) == Set(twice.keys))
        #expect(twice["ns=1;i=1"]?.message == "later")
    }

    @Test func stateCap_evictsTheOldestConditions() {
        var tracker = SubscriptionViewModel.ConditionTracker()
        let cap = 10_000
        let events = (0..<(cap + 5)).map { condition(UInt32($0), at: TimeInterval($0)) }
        let states = fold(events, &tracker)
        #expect(states.count == cap)
        for id in 0..<5 { #expect(states["ns=1;i=\(id)"] == nil, "The oldest go first") }
        #expect(states["ns=1;i=\(cap + 4)"] != nil)
    }
}
