//
//  MonitorItemActions.swift
//  OPC_player
//
//  Data Monitor item actions: copy/export, write value, item settings, target subscription
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

// Copy and export

/// Tab-separated text for the pasteboard (pastes into spreadsheets as
/// columns) and CSV files of monitored items and trends.
enum MonitorExport {
    static var itemColumns: [String] {
        ["Name", "NodeId", "ExpandedNodeId", "Value", "DataType", "Status", "StatusCode",
         "SourceTimestamp", "ServerTimestamp", "Updated", "Subscription", "MonitoredItemId",
         "SamplingInterval", "MonitoringMode"]
    }

    private static let isoFormat = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    static func timestamp(_ date: Date?) -> String {
        date.map { $0.formatted(isoFormat) } ?? ""
    }

    static func row(for item: OPCUAMonitoredItem, namespaces: [String]) -> [String] {
        let value = item.lastValue
        let status = value?.status
        return [
            item.displayName,
            item.monitorNodeIdKey,
            namespaces.isEmpty ? item.monitorNodeIdKey : item.nodeId.expandedString(namespaces: namespaces),
            value.map { $0.value.description } ?? "",
            value.map { EnhancedDataMonitorView.typeName(of: $0.value) } ?? "",
            status?.name ?? "",
            status.map { String(format: "0x%08X", $0.code) } ?? "",
            timestamp(value?.sourceTimestamp),
            timestamp(value?.serverTimestamp),
            timestamp(item.lastUpdateTime),
            String(item.subscriptionId),
            String(item.monitoredItemId),
            item.samplingInterval.formatted(.number.grouping(.never)),
            MonitoringModeDot.name(for: item.monitoringMode),
        ]
    }

    /// Header plus one line per item; `separator` "\t" for the pasteboard.
    static func table(_ items: [OPCUAMonitoredItem], namespaces: [String], separator: Character) -> String {
        var lines = [line(itemColumns, separator: separator)]
        lines.reserveCapacity(items.count + 1)
        for item in items {
            lines.append(line(row(for: item, namespaces: namespaces), separator: separator))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Samples of several items as "Time,Name,NodeId,Value" rows.
    static func trendTable(_ series: [(name: String, nodeId: String, samples: [MonitorSample])],
                           separator: Character = ",") -> String {
        var lines = [line(["Time", "Name", "NodeId", "Value"], separator: separator)]
        for entry in series {
            for sample in entry.samples {
                lines.append(line([timestamp(sample.time), entry.name, entry.nodeId,
                                   sample.value.formatted(.number.grouping(.never).precision(.significantDigits(1...17)))],
                                  separator: separator))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func line(_ fields: [String], separator: Character) -> String {
        // Server text that a spreadsheet would run as a formula is defused.
        fields.map { SessionExportWriter.csvField($0, separator: separator, guardFormulas: true) }
            .joined(separator: String(separator))
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// NodeIds, one per line.
    static func nodeIdList(_ items: [OPCUAMonitoredItem]) -> String {
        items.map(\.monitorNodeIdKey).joined(separator: "\n")
    }

    /// ⌘C: plain text is the NodeIds (one per line, for the browser's
    /// address bar or a script); spreadsheets also get the rows as TSV.
    static func copyProvider(_ items: [OPCUAMonitoredItem], namespaces: [String]) -> NSItemProvider {
        let provider = NSItemProvider(object: nodeIdList(items) as NSString)
        let rows = Data(table(items, namespaces: namespaces, separator: "\t").utf8)
        provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8TabSeparatedText.identifier,
                                            visibility: .all) { completion in
            completion(rows, nil)
            return nil
        }
        return provider
    }

    /// Asks for a file name and writes `data`; errors become a toast.
    static func save(_ data: Data, suggestedName: String, type: UTType) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.allowedContentTypes = [type]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
            ToastManager.shared.success(String(localized: "Exported \(url.lastPathComponent)"))
        } catch {
            ToastManager.shared.error(String(localized: "Export failed"), message: error.localizedDescription)
        }
    }

    static func fileStamp(_ date: Date = .now) -> String {
        date.formatted(.iso8601.year().month().day().dateSeparator(.dash)
            .time(includingFractionalSeconds: false).timeSeparator(.omitted))
    }
}

// Write value

/// Writes a new value to a monitored node. Scalars and arrays of built-in
/// types are entered as text; structures go to the Attributes view.
struct MonitorWriteValueSheet: View {
    let item: OPCUAMonitoredItem
    var onShowAttributes: (() -> Void)?

    @Environment(MainViewModel.self) private var viewModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var info: OPCUANodeInfo?
    @State private var isLoading = true
    @State private var isWriting = false
    @State private var errorMessage: String?

    private var isArray: Bool {
        if let info, info.valueRank >= 1 { return true }
        return item.lastValue?.value.isArray == true
    }

    private var isStructured: Bool {
        guard let info else { return false }
        return OPCUADataTypeRegistry.inputBuiltinType(for: info.dataType) == nil
            && item.lastValue?.value.typedValue.isStructured == true
    }

    private var validation: String? {
        guard let info, !isStructured else { return nil }
        return OPCUADataTypeRegistry.validationMessage(for: text, dataType: info.dataType, isArray: isArray,
                                                       current: item.lastValue?.value.typedValue)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                Text("Write Value")
                    .font(.headline)
                Text(verbatim: item.displayName)
                    .font(.callout.weight(.medium))
                Text(verbatim: item.monitorNodeIdKey)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            if isLoading {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    ProgressView().controlSize(.small)
                    Text("Reading the data type…")
                        .foregroundStyle(.secondary)
                }
            } else if isStructured {
                Text("Structured values are edited field by field in the Attributes view.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Grid(alignment: .leading, horizontalSpacing: DesignTokens.Spacing.md,
                     verticalSpacing: DesignTokens.Spacing.xs) {
                    GridRow {
                        Text("Current Value").foregroundStyle(.secondary)
                        Text(verbatim: item.lastValue?.value.description ?? "-")
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                    GridRow {
                        Text("Data Type").foregroundStyle(.secondary)
                        Text(verbatim: item.lastValue.map { EnhancedDataMonitorView.typeName(of: $0.value) } ?? "-")
                    }
                }
                .font(.callout)

                TextField("New Value", text: $text,
                          prompt: isArray ? Text("Elements separated by \";\"") : Text("New value"),
                          axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await write() } }

                if let validation, !text.isEmpty {
                    Label(validation, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if viewModel.isReadOnly {
                    Label("Read-only connection: writing is turned off for this server.", systemImage: "lock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let info, !info.isWritable {
                    Label("The server reports this node as not writable for this user.", systemImage: "lock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "xmark.octagon")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if isStructured, let onShowAttributes {
                    Button("Open Attributes") {
                        dismiss()
                        onShowAttributes()
                    }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if !isStructured {
                    if isWriting { ProgressView().controlSize(.small) }
                    Button("Write") { Task { await write() } }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(isLoading || isWriting || text.isEmpty || validation != nil || !viewModel.isConnected
                                  || viewModel.isReadOnly)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
        .task { await load() }
    }

    private func load() async {
        defer { isLoading = false }
        if let value = item.lastValue, !value.value.typedValue.isStructured {
            text = value.value.description
        }
        do {
            info = try await viewModel.opcuaService.readNodeInfo(of: item.nodeId)
        } catch {
            errorMessage = OPCUAError.describe(error)
        }
    }

    private func write() async {
        guard let info, !isWriting, validation == nil, !text.isEmpty else { return }
        isWriting = true
        defer { isWriting = false }
        errorMessage = nil
        do {
            let variant = isArray
                ? try OPCUADataTypeRegistry.parseArrayVariant(from: text, dataType: info.dataType)
                : try OPCUADataTypeRegistry.parseVariant(from: text, dataType: info.dataType)
            try OPCUADataTypeRegistry.checkElementCount(of: variant, replacing: item.lastValue?.value.typedValue)
            try await viewModel.opcuaService.writeValue(variant, to: item.nodeId)
            ToastManager.shared.success(String(localized: "Value written"), message: item.displayName)
            dismiss()
        } catch {
            errorMessage = OPCUAError.describe(error)
        }
    }
}

// Item settings

/// Sampling interval, queue, data change filter and monitoring mode of one
/// live item. Edits a draft; Apply sends ModifyMonitoredItems and
/// SetMonitoringMode and shows what the server granted.
struct MonitorItemSettingsSheet: View {
    let item: OPCUAMonitoredItem

    @Environment(MainViewModel.self) private var viewModel
    @Environment(\.dismiss) private var dismiss
    @State private var samplingInterval: Double
    @State private var queueSize: Int
    @State private var discardOldest: Bool
    @State private var filter: OPCUADataChangeFilter
    @State private var mode: OPCMonitoringMode
    @State private var isApplying = false
    @State private var errorMessage: String?

    init(item: OPCUAMonitoredItem) {
        self.item = item
        _samplingInterval = State(initialValue: item.samplingInterval)
        _queueSize = State(initialValue: Int(item.queueSize))
        _discardOldest = State(initialValue: item.discardOldest)
        _filter = State(initialValue: item.dataChangeFilter)
        _mode = State(initialValue: item.monitoringMode)
    }

    /// The live item (its values change after Apply).
    private var current: OPCUAMonitoredItem {
        viewModel.monitorStore.liveItem(for: item.id) ?? item
    }

    private var clampedSampling: Double {
        samplingInterval.isFinite ? min(max(samplingInterval, -1), 86_400_000) : current.samplingInterval
    }

    private var clampedQueue: UInt32 { UInt32(clamping: max(queueSize, 1)) }

    private var parametersChanged: Bool {
        clampedSampling != current.samplingInterval || clampedQueue != current.queueSize
            || discardOldest != current.discardOldest || filter != current.dataChangeFilter
    }

    private var deadbandProblem: LocalizedStringKey? {
        guard filter.deadbandType != .none else { return nil }
        if !filter.deadbandValue.isFinite || filter.deadbandValue < 0 { return "The deadband must be 0 or more." }
        if filter.deadbandType == .percent && filter.deadbandValue > 100 { return "A percent deadband must be 100 or less." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                Text("Monitored Item Settings")
                    .font(.headline)
                Text(verbatim: "\(item.displayName) · \(item.monitorNodeIdKey)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("Subscription \(String(item.subscriptionId)), monitored item \(String(item.monitoredItemId))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Form {
                Section("Sampling") {
                    LabeledContent("Sampling Interval") {
                        HStack {
                            TextField("Sampling Interval", value: $samplingInterval, format: .number)
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .frame(width: 90)
                            Text(verbatim: "ms").foregroundStyle(.secondary)
                        }
                    }
                    .help("0 = as fast as the server can, -1 = the publishing interval")
                    LabeledContent("Queue Size") {
                        TextField("Queue Size", value: $queueSize, format: .number)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                    Toggle("Discard Oldest", isOn: $discardOldest)
                    Text("Granted by the server: \(current.samplingInterval.formatted(.number.precision(.fractionLength(0...1)))) ms, queue \(String(current.queueSize))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Monitoring Mode") {
                    Picker("Monitoring Mode", selection: $mode) {
                        Text("Reporting").tag(OPCMonitoringMode.reporting)
                        Text("Sampling").tag(OPCMonitoringMode.sampling)
                        Text("Disabled").tag(OPCMonitoringMode.disabled)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Text("Sampling keeps the queue filled without sending values; Disabled stops sampling.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("DataChange Filter") {
                    Picker("Trigger", selection: $filter.trigger) {
                        ForEach(OPCUADataChangeTrigger.allCases) { Text($0.displayName).tag($0) }
                    }
                    Picker("Deadband", selection: $filter.deadbandType) {
                        ForEach(OPCUADeadbandType.allCases) { Text($0.displayName).tag($0) }
                    }
                    if filter.deadbandType != .none {
                        LabeledContent(filter.deadbandType == .percent ? "Value (%)" : "Value") {
                            TextField("Deadband Value", value: $filter.deadbandValue, format: .number)
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .frame(width: 90)
                        }
                        if let deadbandProblem {
                            Text(deadbandProblem)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
            .formStyle(.grouped)

            if let errorMessage {
                Label(errorMessage, systemImage: "xmark.octagon")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if isApplying { ProgressView().controlSize(.small) }
                Button("Apply") { Task { await apply() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isApplying || deadbandProblem != nil || !viewModel.isConnected
                              || (!parametersChanged && mode == current.monitoringMode))
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func apply() async {
        isApplying = true
        defer { isApplying = false }
        errorMessage = nil
        let target = current
        do {
            if parametersChanged {
                try await viewModel.opcuaService.modifyMonitoredItem(
                    subscriptionId: target.subscriptionId, monitoredItemId: target.monitoredItemId,
                    samplingInterval: clampedSampling, queueSize: clampedQueue,
                    discardOldest: discardOldest, dataChangeFilter: filter)
            }
            if mode != target.monitoringMode {
                try await viewModel.opcuaService.setMonitoringMode(
                    subscriptionId: target.subscriptionId, monitoredItemId: target.monitoredItemId, mode: mode)
            }
            ToastManager.shared.success(String(localized: "Monitored item updated"), message: item.displayName)
            dismiss()
        } catch {
            errorMessage = OPCUAError.describe(error)
        }
    }
}

// Target subscription

/// Where "Add to Data Monitor" and drops put new items, when there is more
/// than one subscription.
struct MonitorTargetSubscriptionPicker: View {
    @Environment(MainViewModel.self) private var viewModel
    @State private var choices: [OPCUASubscription] = []
    @State private var target: UInt32?

    var body: some View {
        let service = viewModel.opcuaService
        Group {
            if choices.count > 1 {
                Menu {
                    Picker("Add New Items To", selection: Binding(
                        get: { target ?? choices.first?.id },
                        set: { service.defaultSubscriptionId = $0 })) {
                        ForEach(choices) { subscription in
                            Text("Subscription \(String(subscription.id)) (\(Self.interval(subscription)))")
                                .tag(Optional(subscription.id))
                        }
                    }
                    .pickerStyle(.inline)
                    Divider()
                    // The choice is remembered per server (position and
                    // interval) and comes back after a relaunch.
                    Text(target == nil ? "New items go to the first subscription"
                                       : "Remembered for this server")
                } label: {
                    Label {
                        Text("Target")
                    } icon: {
                        Image(systemName: "tray.and.arrow.down")
                    }
                    .labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(Text(targetDescription))
                .accessibilityLabel(Text("Target Subscription"))
                .accessibilityValue(Text(verbatim: targetDescription))
            }
        }
        .onReceive(service.$planRevision) { _ in
            // Structure only; `subscriptions` republishes on every value.
            choices = service.subscriptions.filter { $0.lostReason == nil }
        }
        .onReceive(service.$defaultSubscriptionId) { target = $0 }
    }

    /// "New items go to Subscription 3 (500 ms)".
    private var targetDescription: String {
        guard let shown = choices.first(where: { $0.id == target }) ?? choices.first else {
            return String(localized: "Subscription that receives new monitored items")
        }
        return String(localized: "New items go to Subscription \(String(shown.id)) (\(Self.interval(shown)))")
    }

    static func interval(_ subscription: OPCUASubscription) -> String {
        let interval = subscription.revisedPublishingInterval ?? subscription.publishingInterval
        return "\(interval.formatted(.number.precision(.fractionLength(0...1)))) ms"
    }
}

/// Menu titles of subscriptions (move and ⌥-drop choices).
enum MonitorSubscriptionText {
    /// "Subscription 3 (500 ms)", marked when it is the add target.
    static func title(_ subscription: OPCUASubscription, isTarget: Bool) -> String {
        let interval = MonitorTargetSubscriptionPicker.interval(subscription)
        return isTarget
            ? String(localized: "Subscription \(String(subscription.id)) (\(interval)), target for new items")
            : String(localized: "Subscription \(String(subscription.id)) (\(interval))")
    }
}

// Moving items

/// "Move to Subscription" for monitored items (Data Monitor, Subscriptions).
/// The items are re-created in the target with their parameters, then
/// removed from their source; selection, pause and trends follow the remap.
struct MoveToSubscriptionMenu: View {
    @Environment(MainViewModel.self) private var viewModel
    let items: [OPCUAMonitoredItem]
    /// Kept current by planRevision: `subscriptions` lives on an
    /// ObservableObject and is not observed by this body. Nil until the first
    /// update (context menus may never get one), then the direct read is used.
    @State private var liveChoices: [OPCUASubscription]?

    var body: some View {
        let service = viewModel.opcuaService
        let choices = liveChoices ?? Self.choices(in: service)
        let sources = Set(items.map(\.subscriptionId))
        Menu {
            ForEach(choices) { subscription in
                Button(MonitorSubscriptionText.title(subscription,
                                                     isTarget: subscription.id == service.defaultSubscriptionId)) {
                    MonitorItemMover.move(items, to: subscription.id, using: viewModel)
                }
                // Every item is there already.
                .disabled(sources == [subscription.id])
            }
        } label: {
            if items.count == 1 {
                Label("Move to Subscription", systemImage: "arrow.right.square")
            } else {
                Label("Move \(items.count) Items to Subscription", systemImage: "arrow.right.square")
            }
        }
        .disabled(items.isEmpty || choices.count < 2 || !viewModel.isConnected)
        .help("Re-creates the items in another subscription with the same settings, then removes them here")
        .onReceive(service.$planRevision) { _ in
            // Structure only; `subscriptions` republishes on every value.
            liveChoices = Self.choices(in: service)
        }
    }

    private static func choices(in service: OPCUAService) -> [OPCUASubscription] {
        service.subscriptions.filter { $0.lostReason == nil }
    }
}

@MainActor
enum MonitorItemMover {
    static func move(_ items: [OPCUAMonitoredItem], to subscriptionId: UInt32, using viewModel: MainViewModel) {
        let keys = items.map(\.id).filter { $0.subscriptionId != subscriptionId }
        guard !keys.isEmpty else { return }
        let names = Dictionary(items.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        let service = viewModel.opcuaService
        Task {
            do {
                let results = try await service.moveMonitoredItems(keys, to: subscriptionId)
                let failures = zip(keys, results).compactMap { key, result -> String? in
                    guard case .failure(let error) = result else { return nil }
                    return "\(names[key] ?? String(key.monitoredItemId)): \(OPCUAError.describe(error))"
                }
                report(moved: keys.count - failures.count, failures: failures, subscriptionId: subscriptionId)
            } catch {
                ToastManager.shared.error(String(localized: "Could not move the monitored items"),
                                          message: OPCUAError.describe(error))
            }
        }
    }

    private static func report(moved: Int, failures: [String], subscriptionId: UInt32) {
        let target = String(subscriptionId)
        if failures.isEmpty {
            ToastManager.shared.success(String(localized: "Moved \(moved) items to Subscription \(target)"))
        } else {
            let details = failures.prefix(3).joined(separator: "\n") + (failures.count > 3 ? "\n…" : "")
            if moved == 0 {
                ToastManager.shared.error(String(localized: "Could not move the monitored items"), message: details)
            } else {
                ToastManager.shared.warning(String(localized: "Moved \(moved) of \(moved + failures.count) items to Subscription \(target)"),
                                            message: details)
            }
        }
    }
}
