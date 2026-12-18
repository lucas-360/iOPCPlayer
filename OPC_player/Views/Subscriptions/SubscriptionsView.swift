//
//  SubscriptionsView.swift
//  OPC_player
//
//  View for managing OPC UA subscriptions and monitored items
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import Combine

struct SubscriptionsView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(NavigationState.self) private var navigationState
    @State private var editor: SubscriptionEditorRequest?
    /// Monitored items selected in the list (⌘/⇧-click), removed together.
    @State private var selectedItemIDs: Set<OPCUAMonitoredItem.ID> = []
    @State private var confirmStopSelected = false
    /// Structure of the subscriptions; refreshed on plan changes only, not
    /// on every data batch (values come from the monitor store).
    @State private var subscriptions: [OPCUASubscription] = []
    @State private var pending: [PendingRestoreItem] = []
    @State private var defaultTarget: UInt32?

    private var store: MonitorSessionStore { viewModel.monitorStore }

    var body: some View {
        let service = viewModel.opcuaService
        VStack(spacing: 0) {
            toolbar

            Divider()

            if subscriptions.isEmpty && pending.isEmpty && store.isRestoring {
                // A manual reconnect empties the list until the plan is re-created.
                restoringState
            } else if subscriptions.isEmpty && pending.isEmpty {
                emptyState
            } else {
                subscriptionList
            }
        }
        .monitorAddFlow(.subscriptions)
        .sheet(item: $editor) { request in
            SubscriptionEditorSheet(request: request)
                .environment(viewModel)
        }
        // Connection > New Subscription menu hook (Cmd+Shift+N). onChange covers
        // the already-mounted case; onAppear covers the mount case, where the flag
        // was set from another tab before this view existed (onChange never fires
        // for a value set pre-mount, which would otherwise wedge the flag at true).
        .onChange(of: navigationState.showNewSubscriptionSheet) { _, newValue in
            if newValue {
                openCreateSheet()
                navigationState.showNewSubscriptionSheet = false
            }
        }
        .onAppear {
            if navigationState.showNewSubscriptionSheet {
                openCreateSheet()
                navigationState.showNewSubscriptionSheet = false
            }
        }
        .onReceive(service.$planRevision) { _ in
            // willSet: the plan and `subscriptions` are already updated.
            subscriptions = service.subscriptions
        }
        .onReceive(service.$pendingRestore) { pending = $0 }
        .onReceive(service.$defaultSubscriptionId) { defaultTarget = $0 }
        // Re-created items get new server ids: the selection follows them.
        .onReceive(service.$monitoredItemRemap.compactMap { $0 }) { remap in
            selectedItemIDs = remap.map(selectedItemIDs)
        }
    }

    private func openCreateSheet() {
        editor = .create
    }

    // Toolbar

    private var toolbar: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            Image(systemName: "bell.badge")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text("Subscriptions")
                .font(.headline)
                .lineLimit(1)

            if !subscriptions.isEmpty {
                Badge(
                    verbatim: "\(subscriptions.count)",
                    color: .accentColor,
                    style: .subtle
                )
            }

            Spacer(minLength: DesignTokens.Spacing.sm)

            if !selectedItems.isEmpty {
                // Icon only: the bar also holds two text buttons and must fit
                // at the minimum width with longer (German) labels.
                MoveToSubscriptionMenu(items: selectedItems)
                    .labelStyle(.iconOnly)
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel(Text("Move to Subscription"))
                    .controlSize(.small)
                Button(role: .destructive) {
                    if selectedItems.count == 1 { stopSelected() } else { confirmStopSelected = true }
                } label: {
                    Label("Stop Monitoring \(selectedItems.count) Items", systemImage: "eye.slash")
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Removes the selected monitored items from the server (⌫)")
            }

            Button(action: openCreateSheet) {
                Label("New Subscription", systemImage: "plus")
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!viewModel.isConnected)
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.md)
        .background(.bar)
    }

    // Empty State

    private var emptyState: some View {
        EmptyStateView(
            icon: "bell.badge",
            title: "No Subscriptions",
            message: "Create a subscription to monitor data changes and receive events from the server.",
            actionTitle: "Create Subscription"
        ) {
            openCreateSheet()
        }
    }

    private var restoringState: some View {
        VStack(spacing: DesignTokens.Spacing.md) {
            ProgressView()
                .controlSize(.small)
            Text("Restoring subscriptions…")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    // Subscription List

    private var subscriptionList: some View {
        List(selection: $selectedItemIDs) {
            ForEach(subscriptions) { subscription in
                SubscriptionRowView(subscription: subscription,
                                    isDefaultTarget: isDefaultTarget(subscription),
                                    showsTargetMark: subscriptions.count > 1,
                                    onEdit: { editor = .edit(subscription) })
            }
            if !pending.isEmpty {
                pendingSection
            }
        }
        .onDeleteCommand {
            guard !selectedItems.isEmpty else { return }
            if selectedItems.count == 1 { stopSelected() } else { confirmStopSelected = true }
        }
        .confirmationDialog(Text("Stop monitoring \(selectedItems.count) items?"),
                            isPresented: $confirmStopSelected, titleVisibility: .visible) {
            Button("Stop Monitoring", role: .destructive, action: stopSelected)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The monitored items are deleted on the server.")
        }
    }

    /// New items go to the default target, else to the first live subscription.
    private func isDefaultTarget(_ subscription: OPCUASubscription) -> Bool {
        if let defaultTarget { return subscription.id == defaultTarget }
        return subscriptions.first { $0.lostReason == nil }?.id == subscription.id
    }

    /// Items, event monitors and subscriptions the service could not re-create yet.
    private var pendingSection: some View {
        Section {
            ForEach(pending) { item in
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Image(systemName: item.isGivenUp ? "exclamationmark.triangle.fill" : "clock.arrow.circlepath")
                        .foregroundStyle(item.isGivenUp ? Color.statusError : Color.statusConnecting)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.displayName)
                            .font(.subheadline)
                            .lineLimit(1)
                        if let error = item.lastError {
                            Text(verbatim: error)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: DesignTokens.Spacing.sm)
                    if item.attempts > 0 {
                        Text("\(item.attempts) attempts")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        viewModel.opcuaService.discardPendingRestore(item.id)
                    } label: {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Do not re-create this one")
                    .accessibilityLabel(Text("Discard \(item.displayName)"))
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            HStack {
                Text("Waiting to Be Re-created")
                Spacer()
                Button("Retry Now") { viewModel.opcuaService.retryPendingRestore() }
                    .controlSize(.small)
                    .disabled(!viewModel.isConnected)
            }
        }
    }

    /// Selected items that still exist.
    private var selectedItems: [OPCUAMonitoredItem] {
        subscriptions.flatMap(\.monitoredItems).filter { selectedItemIDs.contains($0.id) }
    }

    /// One DeleteMonitoredItems request per subscription, one summary.
    private func stopSelected() {
        let keys = selectedItems.map(\.id)
        selectedItemIDs = []
        let service = viewModel.opcuaService
        Task {
            do {
                try await service.deleteMonitoredItems(keys)
                if keys.count > 1 {
                    ToastManager.shared.success(String(localized: "Stopped monitoring \(keys.count) items"))
                }
            } catch {
                ToastManager.shared.error(String(localized: "Some monitored items could not be removed"),
                                          message: OPCUAError.describe(error))
            }
        }
    }
}

// Create / edit sheet

enum SubscriptionEditorRequest: Identifiable {
    case create
    case edit(OPCUASubscription)

    var id: String {
        switch self {
        case .create: return "create"
        case .edit(let subscription): return "edit-\(subscription.id)"
        }
    }
}

/// Parameters per OPC UA Part 4 §5.13.2. Counts are entered as integers and
/// checked against the UInt32 range before anything is sent, so no input
/// can trap; the sheet stays open until the server accepted the request.
struct SubscriptionEditorSheet: View {
    let request: SubscriptionEditorRequest

    @Environment(MainViewModel.self) private var viewModel
    @Environment(\.dismiss) private var dismiss
    @State private var publishingInterval: Double
    @State private var lifetimeCount: Int
    @State private var maxKeepAliveCount: Int
    @State private var maxNotificationsPerPublish: Int
    @State private var priority: Int
    @State private var publishingEnabled = true
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(request: SubscriptionEditorRequest) {
        self.request = request
        switch request {
        case .create:
            _publishingInterval = State(initialValue: AppSettings.clampedPublishingInterval)
            _lifetimeCount = State(initialValue: Int(AppSettings.defaultLifetimeCount))
            _maxKeepAliveCount = State(initialValue: Int(AppSettings.defaultMaxKeepAliveCount))
            _maxNotificationsPerPublish = State(initialValue: 0)
            _priority = State(initialValue: 0)
        case .edit(let subscription):
            _publishingInterval = State(initialValue: subscription.publishingInterval)
            _lifetimeCount = State(initialValue: Int(subscription.lifetimeCount))
            _maxKeepAliveCount = State(initialValue: Int(subscription.maxKeepAliveCount))
            _maxNotificationsPerPublish = State(initialValue: Int(subscription.maxNotificationsPerPublish))
            _priority = State(initialValue: Int(subscription.priority))
            _publishingEnabled = State(initialValue: subscription.isEnabled)
        }
    }

    private var isEditing: Bool {
        if case .edit = request { return true }
        return false
    }

    static let countRange = 0...Int(UInt32.max)
    static let intervalRange = 0.0...3_600_000.0

    /// Why the request would be invalid.
    enum Problem: Equatable {
        case interval, countRange, keepAlive

        var message: LocalizedStringKey {
            switch self {
            case .interval: return "The publishing interval must be between 0 and 3 600 000 ms."
            case .countRange: return "Counts must be between 0 and 4 294 967 295."
            case .keepAlive: return "The keep-alive count must be at least 1."
            }
        }
    }

    /// Pure validation, so NaN, ±inf and huge inputs are covered by tests.
    static func validate(publishingInterval: Double, lifetimeCount: Int,
                         maxKeepAliveCount: Int, maxNotificationsPerPublish: Int) -> Problem? {
        if !publishingInterval.isFinite || !intervalRange.contains(publishingInterval) { return .interval }
        for value in [lifetimeCount, maxKeepAliveCount, maxNotificationsPerPublish]
        where !countRange.contains(value) {
            return .countRange
        }
        if maxKeepAliveCount < 1 { return .keepAlive }
        return nil
    }

    /// Slider position; any field input (NaN, 1e19) maps into the slider range.
    static func sliderValue(for interval: Double) -> Double {
        guard interval.isFinite else { return 50 }
        return min(max(interval, 50), 10_000)
    }

    /// VoiceOver value of the interval. Formatted, never converted to Int,
    /// because the field accepts values beyond Int.max.
    static func intervalLabel(for interval: Double) -> String {
        guard interval.isFinite else { return "–" }
        return interval.formatted(.number.precision(.fractionLength(0...1))) + " ms"
    }

    /// Blocking problems (the request would be invalid).
    private var problem: LocalizedStringKey? {
        Self.validate(publishingInterval: publishingInterval, lifetimeCount: lifetimeCount,
                      maxKeepAliveCount: maxKeepAliveCount,
                      maxNotificationsPerPublish: maxNotificationsPerPublish)?.message
    }

    /// The server will revise these; shown, not blocking.
    private var warning: LocalizedStringKey? {
        if Self.lifetimeTooShort(lifetimeCount: lifetimeCount, maxKeepAliveCount: maxKeepAliveCount) {
            return "The lifetime count should be at least three times the keep-alive count; the server will raise it."
        }
        return nil
    }

    /// Lifetime < 3 × keep-alive; without overflow for any typed Int.
    static func lifetimeTooShort(lifetimeCount: Int, maxKeepAliveCount: Int) -> Bool {
        let (minimum, overflow) = maxKeepAliveCount.multipliedReportingOverflow(by: 3)
        return overflow ? maxKeepAliveCount > 0 : lifetimeCount < minimum
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "bell.badge")
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                if case .edit(let subscription) = request {
                    Text("Edit Subscription \(String(subscription.id))")
                        .font(.title2.bold())
                } else {
                    Text("New Subscription")
                        .font(.title2.bold())
                }
                Spacer()
            }

            Form {
                Section("Publishing") {
                    HStack {
                        Text("Interval")
                        Slider(value: Binding(get: { Self.sliderValue(for: publishingInterval) },
                                              set: { publishingInterval = $0 }),
                               in: 50...10_000, step: 50)
                            .accessibilityLabel(Text("Publishing Interval"))
                            .accessibilityValue(Text(verbatim: Self.intervalLabel(for: publishingInterval)))
                        TextField("Publishing Interval", value: $publishingInterval, format: .number)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                            .textFieldStyle(.roundedBorder)
                        Text(verbatim: "ms")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if !isEditing {
                        Toggle("Publishing Enabled", isOn: $publishingEnabled)
                    }
                    Stepper(value: $priority, in: 0...255) {
                        HStack {
                            Text("Priority")
                            Spacer()
                            Text(verbatim: "\(priority)")
                                .monospacedDigit()
                        }
                    }
                    .accessibilityLabel(Text("Priority"))
                    .accessibilityValue(Text(verbatim: "\(priority)"))
                }

                Section("Lifetime") {
                    countField("Lifetime Count", value: $lifetimeCount, unit: "publishes")
                    countField("Max KeepAlive Count", value: $maxKeepAliveCount, unit: "publishes")
                    countField("Max Notifications / Publish", value: $maxNotificationsPerPublish, unit: "0 = unlimited")
                }

                if case .edit(let subscription) = request {
                    Section("Granted by the Server") {
                        revisedRow("Publishing Interval",
                                   value: subscription.revisedPublishingInterval.map { "\($0.formatted(.number.precision(.fractionLength(0...1)))) ms" })
                        revisedRow("Lifetime Count", value: subscription.revisedLifetimeCount.map { String($0) })
                        revisedRow("Max KeepAlive Count", value: subscription.revisedMaxKeepAliveCount.map { String($0) })
                    }
                }
            }
            .formStyle(.grouped)

            if let problem {
                Label(problem, systemImage: "xmark.octagon")
                    .font(.callout)
                    .foregroundStyle(.red)
            } else if let warning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "xmark.octagon")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Spacer()

                if isSaving { ProgressView().controlSize(.small) }
                Button(isEditing ? "Apply" : "Create") {
                    Task { await save() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                // Disabled while the request runs: no second subscription from a double click.
                .disabled(isSaving || problem != nil || !viewModel.isConnected)
            }
        }
        .padding(20)
        .frame(minWidth: 500, minHeight: 540)
    }

    private func countField(_ title: LocalizedStringKey, value: Binding<Int>, unit: LocalizedStringKey) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField(title, value: value, format: .number.grouping(.never))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 110)
                .textFieldStyle(.roundedBorder)
            Text(unit)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(minWidth: 70, alignment: .leading)
        }
    }

    private func revisedRow(_ title: LocalizedStringKey, value: String?) -> some View {
        LabeledContent(title) {
            Text(verbatim: value ?? "–")
                .monospacedDigit()
        }
    }

    private func save() async {
        guard !isSaving, problem == nil else { return }
        isSaving = true
        defer { isSaving = false }
        errorMessage = nil
        let lifetime = UInt32(clamping: lifetimeCount)
        let keepAlive = UInt32(clamping: maxKeepAliveCount)
        let notifications = UInt32(clamping: maxNotificationsPerPublish)
        let prio = UInt8(clamping: priority)
        do {
            switch request {
            case .create:
                _ = try await viewModel.opcuaService.createSubscription(
                    publishingInterval: publishingInterval, lifetimeCount: lifetime,
                    maxKeepAliveCount: keepAlive, maxNotificationsPerPublish: notifications,
                    priority: prio, publishingEnabled: publishingEnabled)
            case .edit(let subscription):
                try await viewModel.opcuaService.modifySubscription(
                    subscription.id, publishingInterval: publishingInterval, lifetimeCount: lifetime,
                    maxKeepAliveCount: keepAlive, maxNotificationsPerPublish: notifications, priority: prio)
            }
            dismiss()
        } catch {
            errorMessage = OPCUAError.describe(error)
        }
    }
}

// Subscription Row View

struct SubscriptionRowView: View {
    @Environment(MainViewModel.self) private var viewModel
    let subscription: OPCUASubscription
    var isDefaultTarget = false
    var showsTargetMark = false
    var onEdit: () -> Void = {}
    @State private var isExpanded: Bool = true
    @State private var showDeleteConfirmation = false
    @State private var isTogglingPublishing = false

    private var isLost: Bool { subscription.lostReason != nil }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            if subscription.monitoredItems.isEmpty {
                Text("No monitored items")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                let store = viewModel.monitorStore
                ForEach(subscription.monitoredItems) { item in
                    // Values from the monitor store (throttled, never frozen by
                    // the Data Monitor's pause), structure from the plan.
                    MonitoredItemRowView(item: store.liveItem(for: item.id) ?? item, subscriptionId: subscription.id)
                        .tag(item.id)
                }
            }
        } label: {
            header
        }
        // Dropped nodes go into this subscription.
        .monitorNodeDropTarget(viewModel: viewModel, origin: .subscriptions, subscriptionId: subscription.id)
        .contextMenu {
            Button("Edit Subscription…", action: onEdit)
                .disabled(isLost || !viewModel.isConnected)
            Button(subscription.isEnabled ? "Pause Publishing" : "Resume Publishing") {
                togglePublishing()
            }
            .disabled(isLost || !viewModel.isConnected)
            if showsTargetMark && !isDefaultTarget {
                Button("Add New Items Here") {
                    viewModel.opcuaService.defaultSubscriptionId = subscription.id
                }
                .disabled(isLost)
            }
            Divider()
            Button("Delete Subscription…", role: .destructive) {
                showDeleteConfirmation = true
            }
        }
        .confirmationDialog(
            "Delete this subscription?",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete Subscription", role: .destructive) {
                Task {
                    await viewModel.deleteSubscription(subscription)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Subscription #\(String(subscription.id)) and its \(subscription.monitoredItems.count) monitored items will be deleted on the server.")
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Text("Subscription #\(String(subscription.id))")
                        .font(.headline)
                        .lineLimit(1)
                    if showsTargetMark && isDefaultTarget {
                        Image(systemName: "tray.and.arrow.down.fill")
                            .foregroundStyle(Color.accentColor)
                            .help("New monitored items are added here")
                            .accessibilityLabel(Text("Target for new items"))
                    }
                    if let reason = subscription.lostReason {
                        Badge(text: "Lost", color: .statusError, style: .filled)
                            .help(Text(verbatim: reason))
                    }
                }

                ViewThatFits(in: .horizontal) {
                    parameters(spacing: 12)
                    VStack(alignment: .leading, spacing: 2) {
                        parameters(spacing: 8)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if let reason = subscription.lostReason {
                    Text("The server dropped this subscription: \(reason). It is re-created automatically.")
                        .font(.caption)
                        .foregroundStyle(Color.statusError)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: DesignTokens.Spacing.sm)

            Toggle(isOn: Binding(get: { subscription.isEnabled }, set: { _ in togglePublishing() })) {
                Text("Publishing")
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .disabled(isLost || isTogglingPublishing || !viewModel.isConnected)
            .help(subscription.isEnabled ? "Publishing enabled; switch off to pause notifications"
                                         : "Publishing paused; switch on to resume notifications")
            .accessibilityLabel(Text("Publishing"))
        }
    }

    /// Requested values, and what the server granted when it differs.
    @ViewBuilder
    private func parameters(spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            Label {
                Text(verbatim: Self.revisedText(requested: subscription.publishingInterval,
                                                revised: subscription.revisedPublishingInterval, unit: " ms"))
            } icon: {
                Image(systemName: "timer")
            }
            .help("Publishing interval (requested value in parentheses when the server changed it)")
            Label("\(subscription.monitoredItems.count) items", systemImage: "number")
        }
        HStack(spacing: spacing) {
            Label {
                Text("KeepAlive \(Self.revisedText(requested: Double(subscription.maxKeepAliveCount), revised: subscription.revisedMaxKeepAliveCount.map(Double.init), unit: ""))")
            } icon: {
                Image(systemName: "heart.text.square")
            }
            Label {
                Text("Lifetime \(Self.revisedText(requested: Double(subscription.lifetimeCount), revised: subscription.revisedLifetimeCount.map(Double.init), unit: ""))")
            } icon: {
                Image(systemName: "clock.arrow.circlepath")
            }
            if subscription.priority > 0 {
                Label("Prio \(subscription.priority)", systemImage: "flag")
            }
        }
    }

    /// "1000 ms (requested 50 ms)" when the server revised the value.
    static func revisedText(requested: Double, revised: Double?, unit: String) -> String {
        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...1))
        let requestedText = requested.formatted(format) + unit
        guard let revised, revised != requested else { return requestedText }
        return String(localized: "\(revised.formatted(format) + unit) (requested \(requestedText))")
    }

    private func togglePublishing() {
        guard !isTogglingPublishing else { return }
        isTogglingPublishing = true
        let enable = !subscription.isEnabled
        Task {
            defer { isTogglingPublishing = false }
            do {
                try await viewModel.opcuaService.setPublishingMode(subscriptionId: subscription.id, enabled: enable)
            } catch {
                ToastManager.postError(String(localized: "toast.publishingModeFailed"),
                                       message: OPCUAError.describe(error))
            }
        }
    }
}

// Monitored Item Row View

struct MonitoredItemRowView: View {
    @Environment(MainViewModel.self) private var viewModel
    let item: OPCUAMonitoredItem
    let subscriptionId: UInt32
    @State private var showSettings = false

    init(item: OPCUAMonitoredItem, subscriptionId: UInt32) {
        self.item = item
        self.subscriptionId = subscriptionId
    }

    /// Sampling, queue and filter in one caption line.
    private var parameterSummary: String {
        let filter = item.dataChangeFilter
        var parts = [String(localized: "\(item.samplingInterval.formatted(.number.precision(.fractionLength(0...1)))) ms"),
                     String(localized: "Queue \(String(item.queueSize))")]
        switch filter.deadbandType {
        case .none:
            if filter.trigger != .statusValue { parts.append(filter.trigger.displayName) }
        case .absolute:
            parts.append(String(localized: "Deadband \(filter.deadbandValue.formatted(.number.precision(.fractionLength(0...3))))"))
        case .percent:
            parts.append(String(localized: "Deadband \(filter.deadbandValue.formatted(.number.precision(.fractionLength(0...2)))) %"))
        }
        return parts.joined(separator: " · ")
    }

    /// Bound to the live item, so a failed change snaps back.
    private var modeBinding: Binding<OPCMonitoringMode> {
        Binding(get: { item.monitoringMode }, set: { newValue in
            guard newValue != item.monitoringMode else { return }
            Task {
                do {
                    try await viewModel.opcuaService.setMonitoringMode(
                        subscriptionId: subscriptionId, monitoredItemId: item.monitoredItemId, mode: newValue)
                } catch {
                    ToastManager.postError(String(localized: "toast.setMonitoringModeFailed"),
                                           message: OPCUAError.describe(error))
                }
            }
        })
    }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayName)
                    .font(.subheadline)
                    .lineLimit(1)

                Text(item.monitorNodeIdKey)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(verbatim: parameterSummary)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: DesignTokens.Spacing.sm)

            if let value = item.lastValue {
                VStack(alignment: .trailing, spacing: 2) {
                    // Same number format as the Data Monitor; raw value on hover.
                    Text(verbatim: MonitorNumberFormat.text(value.value.typedValue))
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(value.status.monitorValueColor)
                        .lineLimit(1)
                        .help(Text(verbatim: value.value.description))

                    if let timestamp = item.lastUpdateTime {
                        Text(timestamp.formatted(date: .omitted, time: .standard))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Menu {
                Picker("Monitoring Mode", selection: modeBinding) {
                    Text("Reporting").tag(OPCMonitoringMode.reporting)
                    Text("Sampling").tag(OPCMonitoringMode.sampling)
                    Text("Disabled").tag(OPCMonitoringMode.disabled)
                }

                Divider()
                Section("DataChange Filter") {
                    Text(verbatim: parameterSummary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Button("Item Settings…") {
                        showSettings = true
                    }
                }

                Divider()
                Button("Stop Monitoring", role: .destructive) {
                    Task {
                        await viewModel.stopMonitoring(item, from: subscriptionId)
                    }
                }
            } label: {
                // 24-pt hit target around the small status dot.
                MonitoringModeDot(mode: item.monitoringMode, size: 8)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 28, height: 28)
            .disabled(!viewModel.isConnected)
            .help("Monitoring mode and actions")
            .accessibilityLabel(Text("Monitoring options for \(item.displayName)"))
            .accessibilityValue(Text(MonitoringModeDot.label(for: item.monitoringMode)))
        }
        .padding(.vertical, 4)
        .sheet(isPresented: $showSettings) {
            MonitorItemSettingsSheet(item: item)
                .environment(viewModel)
        }
        .contextMenu {
            Button("Item Settings…") { showSettings = true }
                .disabled(!viewModel.isConnected)
            MoveToSubscriptionMenu(items: [item])
            Button("Stop Monitoring") {
                Task {
                    await viewModel.stopMonitoring(item, from: subscriptionId)
                }
            }
        }
    }
}

// DataChange Filter Editor

/// Compact filter editor. It edits the bound filter; `onApply` decides what
/// happens on Done (MonitorItemSettingsSheet modifies the live item with
/// ModifyMonitoredItems). Bind it to a draft copy so closing without Done
/// leaves the item unchanged.
struct DataChangeFilterEditor: View {
    @Binding var filter: OPCUADataChangeFilter
    var onApply: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("DataChange Filter")
                    .font(.headline)
                Spacer()
            }

            Form {
                Picker("Trigger", selection: $filter.trigger) {
                    ForEach(OPCUADataChangeTrigger.allCases) {
                        Text($0.displayName).tag($0)
                    }
                }

                Picker("Deadband", selection: $filter.deadbandType) {
                    ForEach(OPCUADeadbandType.allCases) {
                        Text($0.displayName).tag($0)
                    }
                }

                if filter.deadbandType != .none {
                    HStack {
                        Text(filter.deadbandType == .percent ? "Value (%)" : "Value")
                        TextField("Deadband Value", value: $filter.deadbandValue, format: .number,
                                  prompt: Text(verbatim: "0.0"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.trailing)
                    }
                    Text(filter.deadbandType == .percent
                         ? "Server reports notification only when |change| exceeds N% of the variable's EURange."
                         : "Server reports notification only when |change| exceeds the absolute value (in DataType units).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Done") { onApply() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

#Preview {
    SubscriptionsView()
        .environment(MainViewModel())
        .environment(NavigationState())
}
