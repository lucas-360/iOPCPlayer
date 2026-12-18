//
//  EventPresentation.swift
//  OPC_player
//
//  Event type names, list filters, value formatting and condition state badges
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit

// Standard event types (namespace 0)

enum EventTypeCatalog {
    /// Offered in the OfType picker.
    static let filterChoices: [EventTypeInfo] = ([
        2041, 2052, 2130, 2131, 11436, 2132, 2782, 2881, 2915, 2955, 9341, 9906, 10523, 10637,
    ] as [UInt32]).compactMap { id in
        EventTypeCatalog.names["i=\(id)"].map { EventTypeInfo(nodeId: OPCUANodeId(numericId: id), name: $0) }
    }

    /// Well-known ns0 event types by NodeId string.
    static let names: [String: String] = [
        "i=2041": "BaseEventType", "i=2052": "AuditEventType", "i=2058": "AuditSecurityEventType",
        "i=2069": "AuditSessionEventType", "i=2071": "AuditCreateSessionEventType",
        "i=2075": "AuditActivateSessionEventType", "i=2090": "AuditNodeManagementEventType",
        "i=2099": "AuditUpdateEventType", "i=2100": "AuditWriteUpdateEventType",
        "i=2127": "AuditUpdateMethodEventType", "i=2130": "SystemEventType",
        "i=2131": "DeviceFailureEventType", "i=2132": "BaseModelChangeEventType",
        "i=2133": "GeneralModelChangeEventType", "i=2738": "SemanticChangeEventType",
        "i=2311": "TransitionEventType", "i=2378": "ProgramTransitionEventType",
        "i=11436": "ProgressEventType", "i=11446": "SystemStatusChangeEventType",
        "i=2782": "ConditionType", "i=2787": "RefreshStartEventType", "i=2788": "RefreshEndEventType",
        "i=2789": "RefreshRequiredEventType", "i=2790": "AuditConditionEventType",
        "i=2803": "AuditConditionEnableEventType", "i=2829": "AuditConditionCommentEventType",
        "i=8944": "AuditConditionAcknowledgeEventType", "i=8961": "AuditConditionConfirmEventType",
        "i=11093": "AuditConditionShelvingEventType", "i=2830": "DialogConditionType",
        "i=2881": "AcknowledgeableConditionType", "i=2915": "AlarmConditionType",
        "i=2955": "LimitAlarmType", "i=9341": "ExclusiveLimitAlarmType",
        "i=9906": "NonExclusiveLimitAlarmType", "i=9482": "ExclusiveLevelAlarmType",
        "i=10060": "NonExclusiveLevelAlarmType", "i=9764": "ExclusiveDeviationAlarmType",
        "i=10368": "NonExclusiveDeviationAlarmType", "i=9623": "ExclusiveRateOfChangeAlarmType",
        "i=10214": "NonExclusiveRateOfChangeAlarmType", "i=10523": "DiscreteAlarmType",
        "i=10637": "OffNormalAlarmType", "i=11753": "SystemOffNormalAlarmType",
        "i=10751": "TripAlarmType", "i=13225": "CertificateExpirationAlarmType",
        "i=17080": "DiscrepancyAlarmType", "i=18347": "InstrumentDiagnosticAlarmType",
        "i=18496": "SystemDiagnosticAlarmType", "i=19297": "TrustListOutOfDateAlarmType",
        "i=3035": "EventQueueOverflowEventType",
    ]

    static func name(for typeId: String) -> String? { names[typeId] }

    /// Picker title; BaseEventType selects everything.
    static func pickerTitle(_ type: EventTypeInfo) -> String {
        type == .baseEventType ? String(localized: "BaseEventType (all)") : type.name
    }
}

// List modes and filters

enum EventViewMode: String, CaseIterable, Identifiable {
    case log, alarms
    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .log:    return "Event Log"
        case .alarms: return "Alarms"
        }
    }
}

enum EventStateFilter: String, CaseIterable, Identifiable {
    case all, active, inactive, unacknowledged
    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .all:            return "All States"
        case .active:         return "Active"
        case .inactive:       return "Inactive"
        case .unacknowledged: return "Unacknowledged"
        }
    }

    func matches(_ event: OPCUAEvent) -> Bool {
        switch self {
        case .all:            return true
        case .active:         return event.isActive == true
        case .inactive:       return event.isActive == false
        case .unacknowledged: return event.isAcknowledged == false
        }
    }
}

extension OPCUAEvent {
    /// RefreshStart/RefreshEnd bracket a ConditionRefresh.
    var isRefreshEvent: Bool { eventType == "i=2787" || eventType == "i=2788" }

    /// Shelving state by state id (Unshelved = i=2930); the text only as fallback.
    var isShelvedState: Bool? {
        if case .nodeId(let state)? = value("ShelvingState/CurrentState/Id") {
            return state != "i=2930"
        }
        return shelvingStateText.map { !$0.localizedCaseInsensitiveContains("unshelved") }
    }

    /// Nothing left to do: no longer retained, or inactive and acknowledged/confirmed.
    var isClearedAlarm: Bool {
        if retain == false { return true }
        return isActive == false && isAcknowledged != false && isConfirmed != false
    }

    /// 0 active+unacked, 1 active, 2 inactive+unacked, 3 other condition, 4 plain event.
    var attentionRank: Int {
        guard isCondition else { return 4 }
        switch (isActive, isAcknowledged) {
        case (true?, false?): return 0
        case (true?, _):      return 1
        case (_, false?):     return 2
        default:              return 3
        }
    }

    var displayTitle: String {
        if !message.isEmpty { return message }
        return conditionName ?? eventType
    }
}

// Formatting, copy and JSON export

enum EventFieldFormatter {
    /// Date and time with milliseconds for the list.
    static let listTimeFormat = Date.FormatStyle()
        .day(.twoDigits).month(.twoDigits)
        .hour().minute().second().secondFraction(.fractional(3))

    static let detailTimeFormat = Date.FormatStyle()
        .year().month(.twoDigits).day(.twoDigits)
        .hour().minute().second().secondFraction(.fractional(3))

    /// Same buckets as `OPCUAEvent.severityLevel`.
    static func severityName(_ severity: Int) -> String {
        switch severity {
        case ..<200: return String(localized: "Low")
        case ..<400: return String(localized: "Medium")
        case ..<600: return String(localized: "Medium-High")
        case ..<800: return String(localized: "High")
        default:     return String(localized: "Critical")
        }
    }

    /// All fields in display order; `includeEmpty` adds fields the server left null.
    static func fields(of event: OPCUAEvent, includeEmpty: Bool) -> [(key: String, value: VariantValue)] {
        guard includeEmpty else { return event.orderedFields }
        return event.fields.map { (key: $0.key, value: $0.value.typedValue) }
            .sorted {
                let a = EventFieldKey.sortIndex($0.key), b = EventFieldKey.sortIndex($1.key)
                return a == b ? $0.key < $1.key : a < b
            }
    }

    /// One-line value text; structures fall back to their description.
    static func text(_ value: VariantValue, key: String, typeName: (String) -> String?) -> String {
        switch value {
        case .null:
            return "—"
        case .dateTime(let date):
            return date.formatted(detailTimeFormat)
        case .byteString(let data):
            return hex(data, limit: 64)
        case .statusCode(let code):
            return OPCUAStatusCode(code: code).description
        case .nodeId(let id):
            if key == "EventType", let name = typeName(id) { return "\(name) (\(id))" }
            return id
        case .uint16(let severity) where key == "Severity" || key == "LastSeverity":
            return "\(severity) (\(severityName(Int(severity))))"
        default:
            return value.description
        }
    }

    static func hex(_ data: Data, limit: Int? = nil) -> String {
        let bytes = limit.map { data.prefix($0) } ?? data[...]
        let text = bytes.map { String(format: "%02x", $0) }.joined()
        guard let limit, data.count > limit else { return text }
        return String(localized: "\(text)… (\(data.count) bytes)")
    }

    static func plainText(of event: OPCUAEvent, includeEmpty: Bool, typeName: (String) -> String?) -> String {
        fields(of: event, includeEmpty: includeEmpty)
            .map { "\(EventFieldKey.label($0.key)): \(text($0.value, key: $0.key, typeName: typeName))" }
            .joined(separator: "\n")
    }

    static func json(of event: OPCUAEvent, includeEmpty: Bool) -> String {
        let object = EventJSONValue.object(fields(of: event, includeEmpty: includeEmpty).map {
            ($0.key, jsonValue($0.value))
        })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        guard let data = try? encoder.encode(object) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    static func jsonValue(_ value: VariantValue) -> EventJSONValue {
        switch value.resolved {
        case .null: return .null
        case .boolean(let v): return .bool(v)
        case .sbyte(let v): return .int(Int64(v))
        case .byte(let v): return .int(Int64(v))
        case .int16(let v): return .int(Int64(v))
        case .uint16(let v): return .int(Int64(v))
        case .int32(let v): return .int(Int64(v))
        case .uint32(let v): return .int(Int64(v))
        case .int64(let v): return .int(v)
        case .uint64(let v): return .uint(v)
        case .float(let v): return .double(Double(v))
        case .double(let v): return .double(v)
        case .string(let s), .localizedText(let s), .qualifiedName(let s),
             .nodeId(let s), .guid(let s), .opaque(let s):
            return .string(s)
        case .dateTime(let date):
            return .string(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        case .byteString(let data): return .string(hex(data))
        case .statusCode(let code): return .string(String(format: "0x%08X", code))
        case .array(let items): return .array(items.map(jsonValue))
        case .structure(let s): return .object(s.fields.map { ($0.name, jsonValue($0.value)) })
        case .enumeration(let e):
            return .object([("value", .int(Int64(e.value))), ("name", e.name.map { .string($0) } ?? .null)])
        case .extensionObject(let eo):
            return .object([("encodingId", .string(eo.encodingId)),
                            ("body", .string(eo.body.base64EncodedString()))])
        }
    }

    static func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}

/// Minimal JSON tree for "Copy as JSON".
nonisolated indirect enum EventJSONValue: Encodable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([EventJSONValue])
    case object([(String, EventJSONValue)])

    private nonisolated struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    func encode(to encoder: any Encoder) throws {
        switch self {
        case .null:
            var c = encoder.singleValueContainer(); try c.encodeNil()
        case .bool(let v):
            var c = encoder.singleValueContainer(); try c.encode(v)
        case .int(let v):
            var c = encoder.singleValueContainer(); try c.encode(v)
        case .uint(let v):
            var c = encoder.singleValueContainer(); try c.encode(v)
        case .double(let v):
            var c = encoder.singleValueContainer(); try c.encode(v)
        case .string(let v):
            var c = encoder.singleValueContainer(); try c.encode(v)
        case .array(let items):
            var c = encoder.unkeyedContainer()
            for item in items { try c.encode(item) }
        case .object(let pairs):
            var c = encoder.container(keyedBy: Key.self)
            for (key, value) in pairs { try c.encode(value, forKey: Key(stringValue: key)) }
        }
    }
}

// Condition state badges

enum EventConditionBadge: Hashable, Identifiable {
    case active, inactive, unacknowledged, acknowledged, unconfirmed, confirmed
    case disabled, shelved, suppressed

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .active:         return "Active"
        case .inactive:       return "Inactive"
        case .unacknowledged: return "Unacknowledged"
        case .acknowledged:   return "Acknowledged"
        case .unconfirmed:    return "Unconfirmed"
        case .confirmed:      return "Confirmed"
        case .disabled:       return "Disabled"
        case .shelved:        return "Shelved"
        case .suppressed:     return "Suppressed"
        }
    }

    var color: Color {
        switch self {
        case .active:                       return .statusError
        case .inactive, .disabled:          return .secondary
        case .unacknowledged, .unconfirmed: return .statusConnecting
        case .acknowledged, .confirmed:     return .statusConnected
        case .shelved:                      return .purple
        case .suppressed:                   return .indigo
        }
    }

    var style: Badge.BadgeStyle {
        switch self {
        case .active:                   return .filled
        case .unacknowledged, .disabled: return .outlined
        default:                        return .subtle
        }
    }

    /// Compact lists skip the "all good" states (Acknowledged, Confirmed).
    static func badges(for event: OPCUAEvent, compact: Bool) -> [Self] {
        guard event.isCondition else { return [] }
        var result: [Self] = []
        if event.isEnabled == false { result.append(.disabled) }
        switch event.isActive {
        case true?:  result.append(.active)
        case false?: result.append(.inactive)
        case nil:    break
        }
        switch event.isAcknowledged {
        case false?: result.append(.unacknowledged)
        case true?:
            if !compact { result.append(.acknowledged) }
            if event.isConfirmed == false { result.append(.unconfirmed) }
            else if event.isConfirmed == true, !compact { result.append(.confirmed) }
        case nil: break
        }
        if event.isShelvedState == true { result.append(.shelved) }
        if event.isSuppressed == true { result.append(.suppressed) }
        return result
    }
}

extension EventConditionBadge {
    var name: String {
        switch self {
        case .active:         return String(localized: "Active")
        case .inactive:       return String(localized: "Inactive")
        case .unacknowledged: return String(localized: "Unacknowledged")
        case .acknowledged:   return String(localized: "Acknowledged")
        case .unconfirmed:    return String(localized: "Unconfirmed")
        case .confirmed:      return String(localized: "Confirmed")
        case .disabled:       return String(localized: "Disabled")
        case .shelved:        return String(localized: "Shelved")
        case .suppressed:     return String(localized: "Suppressed")
        }
    }

    /// All state names of a condition, for export ("Active, Unacknowledged").
    static func stateText(for event: OPCUAEvent) -> String {
        badges(for: event, compact: false).map(\.name).joined(separator: ", ")
    }
}

struct EventStateBadges: View {
    let event: OPCUAEvent
    var compact = true

    var body: some View {
        let badges = EventConditionBadge.badges(for: event, compact: compact)
        if !badges.isEmpty {
            HStack(spacing: DesignTokens.Spacing.xs) {
                ForEach(badges) { badge in
                    Badge(text: badge.title, color: badge.color, style: badge.style)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }
}

/// Coloured severity number; the level name is spoken by VoiceOver.
struct EventSeverityLabel: View {
    let severity: Int

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Circle()
                .fill(Color.eventSeverity(severity))
                .frame(width: 8, height: 8)
            Text(verbatim: "\(severity)")
                .monospacedDigit()
                .foregroundStyle(Color.eventSeverity(severity))
        }
        .help(Text(verbatim: EventFieldFormatter.severityName(severity)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Severity \(severity), \(EventFieldFormatter.severityName(severity))"))
    }
}

// Alarms & Conditions actions

/// Comment sheet request for a specific event.
struct EventCommentRequest: Identifiable {
    let id = UUID()
    let action: ConditionCommentAction
    let event: OPCUAEvent
}

/// Condition changes that suppress alarms on the plant; confirmed first.
enum ConditionStateAction: Equatable {
    case disable
    case oneShotShelve
    case timedShelve(minutes: Double)

    var title: String {
        switch self {
        case .disable: return String(localized: "Disable this condition?")
        case .oneShotShelve: return String(localized: "Shelve this alarm?")
        case .timedShelve(let minutes):
            return String(localized: "Shelve this alarm for \(Self.durationText(minutes))?")
        }
    }

    var confirmLabel: String {
        switch self {
        case .disable: return String(localized: "Disable")
        case .oneShotShelve, .timedShelve: return String(localized: "Shelve")
        }
    }

    func message(for event: OPCUAEvent) -> String {
        switch self {
        case .disable:
            return String(localized: "“\(event.displayTitle)” raises no alarms until it is enabled again.")
        case .oneShotShelve:
            return String(localized: "“\(event.displayTitle)” is suppressed until the alarm clears or is unshelved.")
        case .timedShelve:
            return String(localized: "“\(event.displayTitle)” is suppressed for this time unless it is unshelved earlier.")
        }
    }

    private static func durationText(_ minutes: Double) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide))
    }
}

/// Confirmation request for a ConditionStateAction.
struct ConditionStateRequest: Identifiable {
    let id = UUID()
    let action: ConditionStateAction
    let event: OPCUAEvent
}

/// Menu items for condition methods, shared by the context menu and the inspector.
struct EventConditionActionItems: View {
    @Environment(MainViewModel.self) private var viewModel
    let event: OPCUAEvent
    var includeAcknowledge = true
    let requestComment: (ConditionCommentAction) -> Void
    /// Disable and shelve are confirmed by the host view first.
    let requestStateChange: (ConditionStateAction) -> Void

    var body: some View {
        // Read-only connections refuse every condition method centrally;
        // the items say so instead of failing on click.
        let readOnly = viewModel.isReadOnly
        let hasCondition = event.conditionId != nil && !readOnly
        if readOnly {
            Text("Read-only connection: alarm actions are turned off")
        }
        if includeAcknowledge {
            Button("Acknowledge…") { requestComment(.acknowledge) }
                .disabled(!event.isAcknowledgeable || event.isAcknowledged == true || readOnly)
            Button("Confirm…") { requestComment(.confirm) }
                .disabled(!event.isAcknowledgeable || event.isConfirmed == true || readOnly)
        }
        Button("Add Comment…") { requestComment(.addComment) }
            .disabled(!event.isAcknowledgeable || readOnly)
        Divider()
        if event.isEnabled != true {
            Button("Enable") {
                Task { await viewModel.setEventConditionEnabled(event, enabled: true) }
            }
            .disabled(!hasCondition)
        }
        if event.isEnabled != false {
            Button("Disable…") { requestStateChange(.disable) }
                .disabled(!hasCondition)
        }
        Divider()
        Button("One-Shot Shelve…") { requestStateChange(.oneShotShelve) }
            .disabled(!hasCondition)
        Menu("Shelve for…") {
            Button("15 Minutes") { requestStateChange(.timedShelve(minutes: 15)) }
            Button("1 Hour") { requestStateChange(.timedShelve(minutes: 60)) }
            Button("8 Hours") { requestStateChange(.timedShelve(minutes: 480)) }
        }
        .disabled(!hasCondition)
        Button("Unshelve") {
            Task { await viewModel.unshelveEvent(event) }
        }
        .disabled(!hasCondition || event.isShelvedState == false)
    }
}

extension MainViewModel {
    /// Runs a confirmed ConditionStateAction.
    func perform(_ request: ConditionStateRequest) async {
        switch request.action {
        case .disable:
            await setEventConditionEnabled(request.event, enabled: false)
        case .oneShotShelve:
            await shelveEventOneShot(request.event)
        case .timedShelve(let minutes):
            // TimedShelve takes the shelving time in milliseconds.
            await shelveEventTimed(request.event, duration: minutes * 60_000)
        }
    }
}
