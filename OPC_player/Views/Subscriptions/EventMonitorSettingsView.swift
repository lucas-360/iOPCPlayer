//
//  EventMonitorSettingsView.swift
//  OPC_player
//
//  Server-side event monitor settings: event type, select fields, severity filter
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct EventMonitorSettingsView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("events.refreshConditionsOnStart") private var refreshOnStart = true
    /// Notifier as typed; applied to the draft once it parses.
    @State private var notifierText = ""
    @State private var notifierError: String?
    @State private var isNotifierTargeted = false

    private let severityOperators: [(Int32, String)] = [
        (4, "≥"), (2, ">"), (0, "="), (5, "≤"), (3, "<"),
    ]

    private var monitor: SubscriptionViewModel { viewModel.subscriptionViewModel }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            statusHeader
            Divider()
            notifierSection
            eventTypeSection
            fieldsSection
            severitySection
            Divider()
            footer
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(width: 460)
        .onAppear {
            monitor.loadServerEventTypes()
            notifierText = monitor.eventMonitorDraft.notifier.toString()
        }
    }

    // Status

    private var statusHeader: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.sm) {
                Text("Event Monitor")
                    .font(.headline)
                Spacer()
                if let active = monitor.eventMonitor {
                    if active.isLive {
                        Badge(text: "Running", color: .statusConnected, style: .subtle)
                            .help(Text("Subscription \(String(active.subscriptionId)), monitored item \(String(active.monitoredItemId))"))
                    } else {
                        Badge(text: "Waiting to be re-created", color: .statusConnecting, style: .subtle)
                    }
                } else {
                    Badge(text: "Stopped", color: .secondary, style: .subtle)
                }
            }
            if let active = monitor.eventMonitor {
                if let error = active.lastError, !active.isLive {
                    Text(verbatim: error)
                        .font(.caption)
                        .foregroundStyle(Color.statusError)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if active.config.notifier != .server {
                    Text("Notifier: \(active.config.notifierName) (\(active.config.notifier.toString()))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let queue = active.revisedQueueSize {
                    Text("Server queue: \(String(queue)) events per publish")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if monitor.eventOverflowCount > 0 {
                Label {
                    if let last = monitor.lastEventOverflow {
                        Text("The server dropped events \(monitor.eventOverflowCount) times (queue overflow), last at \(last.formatted(date: .omitted, time: .standard)).")
                    } else {
                        Text("The server dropped events \(monitor.eventOverflowCount) times (queue overflow).")
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.statusConnecting)
                }
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // Notifier

    /// The node whose events are monitored: the Server object (all events of
    /// the server) or an object or area with its own EventNotifier.
    private var notifierSection: some View {
        let draft = monitor.eventMonitorDraft
        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            sectionTitle("Notifier")
            HStack(spacing: DesignTokens.Spacing.sm) {
                TextField("Notifier", text: $notifierText, prompt: Text(verbatim: "i=2253"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(.callout.monospaced())
                    .onChange(of: notifierText) { _, text in applyNotifierText(text) }
                    .accessibilityLabel(Text("Notifier Node ID"))
                Button("Server") { setNotifier(.server, name: EventMonitorConfig().notifierName) }
                    .disabled(draft.notifier == .server && notifierError == nil)
                    .help("Monitor all events of the server (Server object, i=2253)")
                Button("Use Selected") {
                    if let node = viewModel.selectedNode { setNotifier(node.nodeId, name: node.displayName) }
                }
                .disabled(viewModel.selectedNode == nil)
                .help("Use the node selected in the Node Browser")
            }
            .controlSize(.small)
            Group {
                if let notifierError {
                    Text(verbatim: notifierError)
                        .foregroundStyle(Color.statusError)
                } else {
                    Text("\(draft.notifierName). Select a node in the Node Browser and choose Use Selected, type its NodeId, or drop a node on the event monitor button.")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DesignTokens.Spacing.xs)
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.sm)
                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                .opacity(isNotifierTargeted ? 1 : 0)
        }
        .onDrop(of: NodeDragPayload.types, isTargeted: $isNotifierTargeted) { providers in
            NodeDragPayload.load(providers) { nodes in
                guard let node = nodes.first else { return }
                setNotifier(node.nodeId, name: node.displayName)
            }
        }
        .help("Node whose events are monitored: the Server object or an object with the EventNotifier attribute (for example an area)")
    }

    /// Typed text: applied when it is a valid NodeId (also nsu= form).
    private func applyNotifierText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == monitor.eventMonitorDraft.notifier.toString() {
            notifierError = nil
            return
        }
        guard let nodeId = OPCUANodeId.parse(trimmed, namespaces: viewModel.namespaceArray), !nodeId.isNull else {
            notifierError = String(localized: "Enter a NodeId such as i=2253 or ns=2;s=Area1.")
            return
        }
        notifierError = nil
        monitor.eventMonitorDraft.notifier = nodeId
        monitor.eventMonitorDraft.notifierName = nodeId == .server ? EventMonitorConfig().notifierName : nodeId.toString()
    }

    private func setNotifier(_ nodeId: OPCUANodeId, name: String) {
        monitor.eventMonitorDraft.notifier = nodeId
        monitor.eventMonitorDraft.notifierName = name.isEmpty ? nodeId.toString() : name
        notifierError = nil
        // The text follows; applyNotifierText sees the same id and keeps the name.
        notifierText = nodeId.toString()
    }

    // Event type

    private var eventTypeSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            sectionTitle("Event Type")

            Picker("Event Type", selection: eventTypeBinding) {
                Section("Standard Types") {
                    ForEach(EventTypeCatalog.filterChoices) { type in
                        Text(verbatim: EventTypeCatalog.pickerTitle(type)).tag(type)
                    }
                }
                if !monitor.serverEventTypes.isEmpty {
                    Section("Server Types") {
                        ForEach(monitor.serverEventTypes) { type in
                            Text(verbatim: serverTypeTitle(type)).tag(type)
                        }
                    }
                }
                if !isListed(monitor.eventMonitorDraft.eventType) {
                    Text(verbatim: monitor.eventMonitorDraft.eventType.name)
                        .tag(monitor.eventMonitorDraft.eventType)
                }
            }
            .labelsHidden()
            .help("Server-side OfType filter: the server only sends events of this type and its subtypes")

            HStack(spacing: DesignTokens.Spacing.sm) {
                if monitor.isLoadingEventTypes {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading server event types…")
                } else if monitor.hasLoadedEventTypes {
                    if monitor.serverEventTypes.isEmpty {
                        Text("The server defines no event types of its own.")
                    } else {
                        Text("\(monitor.serverEventTypes.count) server-specific event types")
                    }
                    Button {
                        monitor.loadServerEventTypes(force: true)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Reload server event types")
                    .accessibilityLabel(Text("Reload server event types"))
                }
                Spacer(minLength: 0)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var eventTypeBinding: Binding<EventTypeInfo> {
        Binding(get: { monitor.eventMonitorDraft.eventType },
                set: { monitor.selectDraftEventType($0) })
    }

    private func isListed(_ type: EventTypeInfo) -> Bool {
        EventTypeCatalog.filterChoices.contains(type) || monitor.serverEventTypes.contains(type)
    }

    /// Duplicate display names get their NodeId appended.
    private func serverTypeTitle(_ type: EventTypeInfo) -> String {
        let duplicates = monitor.serverEventTypes.lazy.filter { $0.name == type.name }.count > 1
        return duplicates ? "\(type.name) (\(type.id))" : type.name
    }

    // Fields

    private var fieldsSection: some View {
        let draft = monitor.eventMonitorDraft
        let customType = draft.eventType.nodeId.namespaceIndex != 0 ? draft.eventType : nil
        let customKeys = customType.flatMap { monitor.customFieldKeys[$0.id] } ?? []
        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack {
                sectionTitle("Fields")
                Text("\(draft.selectFields.count) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Defaults") { monitor.resetDraftFields() }
                    .controlSize(.small)
                    .help("Select the default fields (and all fields of the chosen server type)")
            }

            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                    fieldGroup("Standard", keys: EventFieldKey.defaults)
                    fieldGroup("Optional", keys: EventFieldKey.optional)
                    if let customType {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                            Text(verbatim: customType.name)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            if monitor.loadingFieldKeysTypeId == customType.id {
                                HStack(spacing: DesignTokens.Spacing.sm) {
                                    ProgressView().controlSize(.small)
                                    Text("Loading fields of this event type…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } else if customKeys.isEmpty {
                                Text("This event type adds no fields of its own.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(customKeys, id: \.self) { fieldToggle($0) }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(DesignTokens.Spacing.sm)
            }
            .frame(height: 220)
            .background(Color.primary.opacity(0.03))
            .clipShape(.rect(cornerRadius: DesignTokens.Radius.sm))
        }
    }

    private func fieldGroup(_ title: LocalizedStringKey, keys: [String]) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(keys, id: \.self) { fieldToggle($0) }
        }
    }

    private func fieldToggle(_ key: String) -> some View {
        let required = EventMonitorConfig.requiredFields.contains(key)
        let label = EventFieldKey.label(key)
        return Toggle(isOn: fieldBinding(key, required: required)) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Text(verbatim: label)
                if label != key {
                    Text(verbatim: key)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .toggleStyle(.checkbox)
        .controlSize(.small)
        .disabled(required)
        .help(required ? Text("Always selected: needed for the list and for condition methods") : Text(verbatim: key))
    }

    private func fieldBinding(_ key: String, required: Bool) -> Binding<Bool> {
        Binding(
            get: { required || monitor.eventMonitorDraft.fields.contains(key) },
            set: { isOn in
                if isOn { monitor.eventMonitorDraft.fields.insert(key) }
                else { monitor.eventMonitorDraft.fields.remove(key) }
            }
        )
    }

    // Severity where clause

    private var severitySection: some View {
        @Bindable var draftOwner = monitor
        let enabled = draftOwner.eventMonitorDraft.severityFilterEnabled
        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Toggle("Only events with severity", isOn: $draftOwner.eventMonitorDraft.severityFilterEnabled)
                    .toggleStyle(.checkbox)
                Picker("Operator", selection: $draftOwner.eventMonitorDraft.severityOperator) {
                    ForEach(severityOperators, id: \.0) { Text(verbatim: $0.1).tag($0.0) }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(!enabled)
                TextField("Severity Threshold", text: $draftOwner.eventMonitorDraft.severityThreshold,
                          prompt: Text(verbatim: "500"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)
                    .disabled(!enabled)
            }
            .help("Server-side WhereClause, combined with the event type filter")

            if let problem = draftOwner.eventMonitorDraft.validationMessage {
                Text(verbatim: problem)
                    .font(.caption)
                    .foregroundStyle(Color.statusError)
            }

            Toggle("Refresh conditions after starting", isOn: $refreshOnStart)
                .toggleStyle(.checkbox)
                .help("Call ConditionRefresh after the monitor is created so the current alarm states are sent")
        }
    }

    // Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            Text("Applying replaces the running event monitor instead of adding a second one, so events are not received twice. Events already in the list keep the fields they were received with.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                if monitor.eventMonitor != nil {
                    Button("Stop Monitoring", role: .destructive) {
                        Task { await monitor.stopEventMonitor() }
                    }
                    .disabled(monitor.isUpdatingEventMonitor)
                }
                Spacer()
                if monitor.isUpdatingEventMonitor {
                    ProgressView().controlSize(.small)
                }
                Button(applyTitle) {
                    Task {
                        if await monitor.applyEventMonitor(refreshConditions: refreshOnStart) {
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canApply)
            }
        }
    }

    private var applyTitle: LocalizedStringKey {
        monitor.eventMonitor == nil ? "Start Monitoring" : "Apply Changes"
    }

    private var canApply: Bool {
        guard viewModel.isConnected, !monitor.isUpdatingEventMonitor,
              monitor.loadingFieldKeysTypeId == nil, notifierError == nil,
              monitor.eventMonitorDraft.validationMessage == nil else { return false }
        return monitor.eventMonitor == nil || monitor.hasPendingEventMonitorChanges
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
    }
}
