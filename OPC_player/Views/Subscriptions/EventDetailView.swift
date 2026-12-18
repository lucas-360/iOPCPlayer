//
//  EventDetailView.swift
//  OPC_player
//
//  Inspector listing every received field of an event, with condition actions
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct EventDetailView: View {
    let event: OPCUAEvent
    /// The condition's latest notification, when `event` is an older one
    /// from the log; actions use it (servers want the current EventId).
    var currentState: OPCUAEvent? = nil
    let typeName: String
    /// Notifications of the same condition branch, newest first.
    let history: [OPCUAEvent]
    let typeNameLookup: (String) -> String?
    let requestComment: (ConditionCommentAction, OPCUAEvent) -> Void
    let requestStateChange: (ConditionStateAction, OPCUAEvent) -> Void
    let showInLog: (OPCUAEvent) -> Void
    var showInAlarms: ((OPCUAEvent) -> Void)? = nil

    @Environment(MainViewModel.self) private var viewModel
    @AppStorage("events.showEmptyFields") private var showEmptyFields = false

    private static let maxHistory = 50

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                header

                if event.isCondition {
                    conditionSection
                }

                fieldsSection

                if history.count > 1 {
                    historySection
                }
            }
            .padding(DesignTokens.Spacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // Header

    private var header: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.sm) {
                Circle()
                    .fill(Color.eventSeverity(Int(event.severity)))
                    .frame(width: 10, height: 10)
                    .accessibilityHidden(true)
                Text(verbatim: event.displayTitle)
                    .font(.headline)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Grid(alignment: .leading, horizontalSpacing: DesignTokens.Spacing.md,
                 verticalSpacing: DesignTokens.Spacing.xs) {
                summaryRow("Event Type") {
                    Text(verbatim: typeName).help(Text(verbatim: event.eventType))
                }
                summaryRow("Time") {
                    if event.hasTimestamp {
                        Text(event.timestamp, format: EventFieldFormatter.detailTimeFormat)
                    } else {
                        Text(verbatim: EventRow.noTimeText)
                            .foregroundStyle(.secondary)
                            .help(Text("The server sent no time for this event; received \(event.timestamp.formatted(EventFieldFormatter.detailTimeFormat))"))
                    }
                }
                summaryRow("Severity") {
                    EventSeverityLabel(severity: Int(event.severity))
                }
                summaryRow("Source") {
                    Text(verbatim: event.sourceName ?? event.sourceNode.toString())
                        .help(Text(verbatim: event.sourceNode.toString()))
                }
            }
            .font(.callout)
        }
    }

    private func summaryRow<Content: View>(_ label: LocalizedStringKey,
                                           @ViewBuilder content: () -> Content) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            content()
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }

    // Condition

    private var conditionSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            sectionTitle("Condition")

            if let name = event.conditionName {
                Text(verbatim: name)
                    .font(.callout.weight(.medium))
                    .textSelection(.enabled)
            }

            EventStateBadges(event: event, compact: false)

            if let current = currentState, current.id != event.id {
                currentStateNote(current)
            }

            if let comment = event.comment {
                Label {
                    Text(verbatim: comment).textSelection(.enabled)
                } icon: {
                    Image(systemName: "text.bubble")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }

            if event.conditionId != nil {
                actionButtons
            }
        }
    }

    /// A log entry is a past notification: its state may be outdated.
    private func currentStateNote(_ current: OPCUAEvent) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Text("Current state:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                EventStateBadges(event: current)
            }
            .accessibilityElement(children: .combine)
            Group {
                if event.hasTimestamp {
                    Text("This notification is from \(event.timestamp.formatted(date: .omitted, time: .standard)). Actions use the latest one.")
                } else {
                    Text("This is an earlier notification. Actions use the latest one.")
                }
            }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let showInAlarms {
                Button("Show in Alarms") { showInAlarms(current) }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
    }

    /// Where condition actions go: the latest notification of the condition.
    private var actionTarget: OPCUAEvent { currentState ?? event }

    private var actionButtons: some View {
        let target = actionTarget
        return HStack(spacing: DesignTokens.Spacing.sm) {
            Button {
                requestComment(.acknowledge, target)
            } label: {
                Label("Acknowledge…", systemImage: "checkmark.circle")
            }
            .disabled(!target.isAcknowledgeable || target.isAcknowledged == true || viewModel.isReadOnly)
            .help(viewModel.isReadOnly ? Text("Read-only connection: acknowledging is turned off") : Text("Acknowledge with an optional comment"))

            Button {
                requestComment(.confirm, target)
            } label: {
                Label("Confirm…", systemImage: "checkmark.seal")
            }
            .disabled(!target.isAcknowledgeable || target.isConfirmed == true || viewModel.isReadOnly)
            .help(viewModel.isReadOnly ? Text("Read-only connection: confirming is turned off") : Text("Confirm with an optional comment"))

            Menu {
                EventConditionActionItems(event: target, includeAcknowledge: false,
                                          requestComment: { requestComment($0, target) },
                                          requestStateChange: { requestStateChange($0, target) })
            } label: {
                Label("Condition", systemImage: "ellipsis.circle")
            }
            .fixedSize()
            .help("Comment, enable/disable or shelve the condition")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    // Fields

    private var fieldsSection: some View {
        let fields = EventFieldFormatter.fields(of: event, includeEmpty: showEmptyFields)
        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                sectionTitle("Fields")
                Badge(verbatim: "\(fields.count)", color: .secondary, style: .subtle)
                Spacer(minLength: DesignTokens.Spacing.sm)
                Toggle("Show Empty Fields", isOn: $showEmptyFields)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .help("Also list fields the server returned without a value")
                copyMenu
            }

            if fields.isEmpty {
                Text("The server sent no field values for this event.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(fields.enumerated()), id: \.element.key) { index, field in
                        fieldRow(key: field.key, value: field.value)
                            .padding(.vertical, DesignTokens.Spacing.xs + 2)
                            .padding(.horizontal, DesignTokens.Spacing.sm)
                            .background(index.isMultiple(of: 2) ? Color.primary.opacity(0.03) : .clear)
                    }
                }
                .clipShape(.rect(cornerRadius: DesignTokens.Radius.sm))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.sm)
                        .strokeBorder(Color.separator, lineWidth: 1)
                )
            }
        }
    }

    private var copyMenu: some View {
        Menu {
            Button("Copy as Text") {
                EventFieldFormatter.copy(EventFieldFormatter.plainText(
                    of: event, includeEmpty: showEmptyFields, typeName: typeNameLookup))
            }
            Button("Copy as JSON") {
                EventFieldFormatter.copy(EventFieldFormatter.json(of: event, includeEmpty: showEmptyFields))
            }
        } label: {
            Image(systemName: "doc.on.doc")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Copy all fields")
        .accessibilityLabel(Text("Copy all fields"))
    }

    @ViewBuilder
    private func fieldRow(key: String, value: VariantValue) -> some View {
        let label = EventFieldKey.label(key)
        let text = EventFieldFormatter.text(value, key: key, typeName: typeNameLookup)
        Group {
            if value.resolved.hasChildren {
                // Structures and arrays expand; VoiceOver reaches each element.
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                    fieldLabel(label, key: key)
                    VariantValueTree(value: value, initiallyExpanded: false)
                }
            } else {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                    fieldLabel(label, key: key)
                    Text(verbatim: text)
                        .font(.callout.monospaced())
                        .foregroundStyle(value.isNull ? HierarchicalShapeStyle.tertiary : .primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: label))
                .accessibilityValue(Text(verbatim: text))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu {
            Button("Copy Value") {
                EventFieldFormatter.copy(value.isNull ? "" : text)
            }
            Button("Copy Field Key") {
                EventFieldFormatter.copy(key)
            }
        }
    }

    private func fieldLabel(_ label: String, key: String) -> some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Text(verbatim: label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            if label != key {
                Text(verbatim: key)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
            }
        }
    }

    // Condition history

    private var historySection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                sectionTitle("Condition History")
                Badge(verbatim: "\(history.count)", color: .secondary, style: .subtle)
            }

            ForEach(history.prefix(Self.maxHistory)) { entry in
                Button {
                    showInLog(entry)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.sm) {
                        Group {
                            if entry.hasTimestamp {
                                Text(entry.timestamp, format: EventFieldFormatter.listTimeFormat)
                            } else {
                                Text(verbatim: EventRow.noTimeText)
                            }
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        EventStateBadges(event: entry)
                        Text(verbatim: entry.message.isEmpty ? EventRow.noMessageText : entry.message)
                            .font(.caption)
                            .foregroundStyle(entry.message.isEmpty ? .tertiary : .primary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .contentShape(.rect)
                    .opacity(entry.id == event.id ? 1 : 0.8)
                }
                .buttonStyle(.plain)
                .help("Show this notification in the Event Log")
            }

            if history.count > Self.maxHistory {
                Text("\(history.count - Self.maxHistory) older notifications in the Event Log")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
    }
}
