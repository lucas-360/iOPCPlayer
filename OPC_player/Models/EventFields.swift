//
//  EventFields.swift
//  OPC_player
//
//  Event field keys, condition state accessors and event type discovery
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

/// Select-clause keys: "Severity", "ActiveState/Id", or "7:Custom" for
/// fields of server-specific event types.
enum EventFieldKey {
    /// Same set the C++ layer selects by default (incl. condition states).
    static let defaults: [String] = [
        "EventId", "EventType", "SourceNode", "SourceName", "Time", "ReceiveTime",
        "Message", "Severity", "ConditionId", "ConditionName", "BranchId", "Retain",
        "EnabledState", "EnabledState/Id", "ActiveState", "ActiveState/Id",
        "AckedState", "AckedState/Id", "ConfirmedState", "ConfirmedState/Id",
        "SuppressedState/Id", "ShelvingState/CurrentState", "ShelvingState/CurrentState/Id",
        "Quality", "LastSeverity",
        "Comment", "ClientUserId",
    ]

    /// Optional extras offered in the field picker.
    static let optional: [String] = [
        "LocalTime", "ConditionClassName", "InputNode", "HighHighLimit", "HighLimit",
        "LowLimit", "LowLowLimit", "SuppressedOrShelved", "MaxTimeShelved",
    ]

    /// Display order: base event, condition, states, then custom keys.
    static func sortIndex(_ key: String) -> Int {
        if let i = defaults.firstIndex(of: key) { return i }
        if let i = optional.firstIndex(of: key) { return defaults.count + i }
        return defaults.count + optional.count
    }

    /// Readable label: "ActiveState/Id" -> "ActiveState › Id", "7:Speed" -> "Speed".
    static func label(_ key: String) -> String {
        key.split(separator: "/").map { segment -> String in
            guard let colon = segment.firstIndex(of: ":"), segment[..<colon].allSatisfy(\.isNumber) else {
                return String(segment)
            }
            return String(segment[segment.index(after: colon)...])
        }.joined(separator: " › ")
    }
}

extension OPCUAEvent {
    func value(_ key: String) -> VariantValue? {
        guard let v = fields[key]?.typedValue, !v.isNull else { return nil }
        return v
    }

    private func bool(_ key: String) -> Bool? {
        if case .boolean(let b)? = value(key) { return b }
        return nil
    }

    private func text(_ key: String) -> String? {
        guard let v = value(key) else { return nil }
        let t = v.plainText
        return t.isEmpty ? nil : t
    }

    /// True for condition (alarm) events; plain events have no states.
    var isCondition: Bool { conditionId != nil || value("ActiveState/Id") != nil || value("AckedState/Id") != nil }

    var isActive: Bool? { bool("ActiveState/Id") }
    var isAcknowledged: Bool? { bool("AckedState/Id") }
    var isConfirmed: Bool? { bool("ConfirmedState/Id") }
    var isEnabled: Bool? { bool("EnabledState/Id") }
    var isSuppressed: Bool? { bool("SuppressedState/Id") }
    var retain: Bool? { bool("Retain") }

    var conditionName: String? { text("ConditionName") }
    var sourceName: String? { text("SourceName") }
    var activeStateText: String? { text("ActiveState") }
    var shelvingStateText: String? { text("ShelvingState/CurrentState") }
    var comment: String? { text("Comment") }

    var receiveTime: Date? {
        if case .dateTime(let d)? = value("ReceiveTime") { return d }
        return nil
    }

    /// Identity of a condition branch, for "current state" views.
    var conditionKey: String? {
        guard let conditionId else { return nil }
        let branch = value("BranchId")?.plainText ?? ""
        return branch.isEmpty || branch == "i=0" ? conditionId.toString() : conditionId.toString() + "#" + branch
    }

    /// Non-empty fields in display order (well-known first, custom after).
    var orderedFields: [(key: String, value: VariantValue)] {
        fields.compactMap { key, v in v.typedValue.isNull ? nil : (key, v.typedValue) }
            .sorted {
                let a = EventFieldKey.sortIndex($0.key), b = EventFieldKey.sortIndex($1.key)
                return a == b ? $0.key < $1.key : a < b
            }
    }
}

/// Event type offered in the filter: ns0 standard types plus server types.
struct EventTypeInfo: Identifiable, Hashable, Sendable {
    let nodeId: OPCUANodeId
    let name: String
    var id: String { nodeId.toString() }
}

extension OPCUAService {
    /// Server-specific event types (subtypes of BaseEventType, ns != 0).
    func discoverEventTypes(limit: Int = 500) async -> [EventTypeInfo] {
        var queue = [OPCUANodeId(numericId: 2041)]
        var seen: Set<String> = []
        var found: [EventTypeInfo] = []
        while let node = queue.popLast(), found.count < limit {
            guard let refs = try? await browse(node, referenceType: OPCUANodeId(numericId: 45)) else { continue }
            for ref in refs where seen.insert(ref.nodeId.toString()).inserted {
                queue.append(ref.nodeId)
                if ref.nodeId.namespaceIndex != 0 {
                    found.append(EventTypeInfo(nodeId: ref.nodeId,
                                               name: ref.displayName.isEmpty ? ref.browseName : ref.displayName))
                }
            }
        }
        return found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Field keys an event type adds beyond the standard set: its own and
    /// inherited properties/variables down to the first ns0 supertype, with
    /// one level of sub-variables (e.g. "7:State/7:Id").
    func eventFieldKeys(for eventType: OPCUANodeId) async -> [String] {
        var keys: [String] = []
        var type: OPCUANodeId? = eventType
        var depth = 0
        while let current = type, current.namespaceIndex != 0, depth < 10 {
            // HasComponent and HasProperty both derive from Aggregates (44).
            if let children = try? await browse(current, referenceType: OPCUANodeId(numericId: 44)) {
                for child in children where child.nodeClass == .variable {
                    let key = Self.qualifiedKey(child)
                    keys.append(key)
                    if let subs = try? await browse(child.nodeId, referenceType: OPCUANodeId(numericId: 44)) {
                        for sub in subs where sub.nodeClass == .variable {
                            keys.append(key + "/" + Self.qualifiedKey(sub))
                        }
                    }
                }
            }
            type = try? await browse(current, referenceType: OPCUANodeId(numericId: 45),
                                     direction: .inverse, includeSubtypes: false).first?.nodeId
            depth += 1
        }
        var seen: Set<String> = []
        return keys.filter { !EventFieldKey.defaults.contains($0) && seen.insert($0).inserted }
    }

    /// "ns:Name" for namespaced browse names, plain name for ns0.
    private static func qualifiedKey(_ ref: OPCUAReferenceDescription) -> String {
        ref.browseName
    }

    /// ConditionRefresh: the server re-sends the state of all retained
    /// conditions to the subscription (OPC UA Part 9).
    func conditionRefresh(subscriptionId: UInt32) async throws {
        _ = try await callMethod(methodId: OPCUANodeId(numericId: 3875),
                                 objectId: OPCUANodeId(numericId: 2782),
                                 arguments: [OPCUAVariant(value: subscriptionId, type: .uint32)])
    }
}
