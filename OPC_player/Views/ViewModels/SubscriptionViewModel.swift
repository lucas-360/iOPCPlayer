//
//  SubscriptionViewModel.swift
//  OPC_player
//
//  Handles OPC UA subscriptions, monitored items, and events
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Combine
import Observation
import os.log

private let logger = Logger(subsystem: "com.LucasAapps.iOPCPlayer", category: "Subscriptions")

/// Server-side settings of the event monitor: OfType, select and where clauses.
struct EventMonitorConfig: Equatable, Sendable {
    /// Node whose events are monitored (EventNotifier attribute set): the
    /// Server object by default, or an area/object that reports its own events.
    var notifier: OPCUANodeId = .server
    /// Shown name of `notifier` (not sent to the server).
    var notifierName = String(localized: "Server")
    /// OfType filter; BaseEventType means "no filter".
    var eventType = EventTypeInfo.baseEventType
    /// Selected field keys (standard, optional and type-specific ones).
    var fields: Set<String> = Set(EventFieldKey.defaults)
    var severityFilterEnabled = false
    var severityOperator: Int32 = 4     // GreaterThanOrEqual
    var severityThreshold = "500"

    /// Always selected: event identity, list columns and A&C method arguments.
    static let requiredFields: Set<String> = [
        "EventId", "EventType", "SourceNode", "Time", "Message", "Severity", "ConditionId",
    ]

    static func isStandardField(_ key: String) -> Bool {
        EventFieldKey.defaults.contains(key) || EventFieldKey.optional.contains(key)
    }

    /// Select clauses in display order.
    var selectFields: [String] {
        fields.union(Self.requiredFields).sorted {
            let a = EventFieldKey.sortIndex($0), b = EventFieldKey.sortIndex($1)
            return a == b ? $0 < $1 : a < b
        }
    }

    var ofType: OPCUANodeId? {
        eventType.nodeId == EventTypeInfo.baseEventType.nodeId ? nil : eventType.nodeId
    }

    var trimmedThreshold: String { severityThreshold.trimmingCharacters(in: .whitespaces) }

    /// Nil when the configuration can be sent to the server.
    var validationMessage: String? {
        if severityFilterEnabled, UInt16(trimmedThreshold) == nil {
            return String(localized: "Enter a severity threshold between 0 and 65535.")
        }
        return nil
    }

    /// Same filter on the wire (ignores where-clause details while disabled).
    func isEquivalent(to other: EventMonitorConfig) -> Bool {
        guard notifier == other.notifier, ofType == other.ofType, selectFields == other.selectFields,
              severityFilterEnabled == other.severityFilterEnabled else { return false }
        return !severityFilterEnabled
            || (severityOperator == other.severityOperator && trimmedThreshold == other.trimmedThreshold)
    }
}

/// The event monitor this view model created. The service keeps it in its
/// plan and re-creates it after a reconnect; the ids follow it there.
struct ActiveEventMonitor: Equatable, Sendable {
    /// Id in the service's plan (stable across reconnects).
    let localId: UUID
    var subscriptionId: UInt32
    var monitoredItemId: UInt32
    let config: EventMonitorConfig
    let startedAt: Date
    /// What the server granted; events beyond it are dropped per publish.
    var revisedQueueSize: UInt32?
    /// False while it waits to be re-created after a reconnect.
    var isLive = true
    /// Why the last re-create failed.
    var lastError: String?
}

extension EventTypeInfo {
    static let baseEventType = EventTypeInfo(nodeId: OPCUANodeId(numericId: 2041), name: "BaseEventType")
}

@MainActor
@Observable
final class SubscriptionViewModel {
    /// Held strongly (it does not reference this view model); `main` is weak
    /// so a task still running after the connection closed cannot crash.
    @ObservationIgnored let service: OPCUAService
    @ObservationIgnored private weak var main: MainViewModel?

    // Event monitor state (one tracked monitor; applying replaces it)

    /// Settings edited in the UI; sent to the server by `applyEventMonitor`.
    var eventMonitorDraft = EventMonitorConfig()
    private(set) var eventMonitor: ActiveEventMonitor?
    private(set) var isUpdatingEventMonitor = false
    private(set) var isRefreshingConditions = false

    /// Server-specific event types, loaded on demand.
    private(set) var serverEventTypes: [EventTypeInfo] = []
    private(set) var serverEventTypeNames: [String: String] = [:]
    private(set) var isLoadingEventTypes = false
    private(set) var hasLoadedEventTypes = false
    /// Extra field keys per server event type id.
    private(set) var customFieldKeys: [String: [String]] = [:]
    private(set) var loadingFieldKeysTypeId: String?

    /// Latest event per condition branch (`conditionKey`), independent of the
    /// rolling event log cap. Cleared together with the event log.
    private(set) var conditionStates: [String: OPCUAEvent] = [:]

    /// Events the server dropped from a full queue (EventQueueOverflowEventType).
    private(set) var eventOverflowCount = 0
    private(set) var lastEventOverflow: Date?

    @ObservationIgnored private var lastProcessedEventId: UUID?
    /// Condition keys re-sent since a RefreshStartEvent; nil outside a refresh.
    @ObservationIgnored private var refreshedConditionKeys: Set<String>?
    /// The server dropped events during the running refresh: its RefreshEnd
    /// must not remove conditions that were merely lost in the overflow.
    @ObservationIgnored private var refreshOverflowed = false
    /// Conditions with Retain=false (no longer of interest) and since when.
    @ObservationIgnored private var clearedSince: [String: Date] = [:]
    @ObservationIgnored private var clearedSweepTask: Task<Void, Never>?
    @ObservationIgnored private var refreshRequiredTask: Task<Void, Never>?
    @ObservationIgnored private var lastOverflowNotice: Date?
    @ObservationIgnored private var eventScopeURL: String?
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()

    private static let maxConditionStates = 10_000
    /// A condition that left the retained set stays visible this long, so
    /// the row does not vanish under the cursor when it is acknowledged.
    static let clearedConditionGrace: TimeInterval = 120

    init(main: MainViewModel) {
        self.main = main
        let service = main.opcuaService
        self.service = service

        // The plan changes on start/stop, reconnects and disconnects: follow
        // the event monitor there (new ids, waiting, dropped).
        service.$planRevision
            .sink { [weak self] _ in self?.syncEventMonitor() }
            .store(in: &cancellables)

        service.$connectionState
            .sink { [weak self] in self?.connectionStateChanged($0) }
            .store(in: &cancellables)

        service.$recentEvents
            .sink { [weak self] in self?.trackConditionStates($0) }
            .store(in: &cancellables)
    }

    private func presentError(_ message: String) {
        if let main { main.presentError(message) } else { ToastManager.postError(message) }
    }

    /// Follows the tracked monitor in the service's plan (planRevision fires
    /// before the value is stored; the plan itself is already updated).
    private func syncEventMonitor() {
        guard let monitor = eventMonitor else { return }
        guard let status = service.eventMonitorStatus(monitor.localId) else {
            // No longer planned: deleted, or the connection was closed.
            eventMonitor = nil
            return
        }
        var updated = monitor
        if let key = status.key {
            updated.subscriptionId = key.subscriptionId
            updated.monitoredItemId = key.monitoredItemId
        }
        updated.isLive = status.key != nil
        updated.revisedQueueSize = status.revisedQueueSize ?? monitor.revisedQueueSize
        updated.lastError = status.lastError
        if updated != monitor { eventMonitor = updated }
    }

    func createSubscription(publishingInterval: Double = AppSettings.clampedPublishingInterval,
                            lifetimeCount: UInt32 = AppSettings.defaultLifetimeCount,
                            maxKeepAliveCount: UInt32 = AppSettings.defaultMaxKeepAliveCount,
                            maxNotificationsPerPublish: UInt32 = 0,
                            priority: UInt8 = 0,
                            publishingEnabled: Bool = true) async {
        do {
            let subscriptionId = try await service.createSubscription(
                publishingInterval: publishingInterval,
                lifetimeCount: lifetimeCount,
                maxKeepAliveCount: maxKeepAliveCount,
                maxNotificationsPerPublish: maxNotificationsPerPublish,
                priority: priority,
                publishingEnabled: publishingEnabled)
            logger.info("Created subscription: \(subscriptionId)")
        } catch {
            presentError(error.localizedDescription)
        }
    }

    func deleteSubscription(_ subscription: OPCUASubscription) async {
        do {
            try await service.deleteSubscription(subscription.id)
        } catch {
            presentError(error.localizedDescription)
        }
    }

    func stopMonitoring(_ item: OPCUAMonitoredItem, from subscriptionId: UInt32) async {
        do {
            try await service.deleteMonitoredItem(item.monitoredItemId, from: subscriptionId)
        } catch {
            presentError(error.localizedDescription)
        }
    }

    /// Multi-select stop: one DeleteMonitoredItems request per subscription
    /// instead of one per item.
    func stopMonitoring(_ items: [OPCUAMonitoredItem]) async {
        guard !items.isEmpty else { return }
        do {
            try await service.deleteMonitoredItems(items.map(\.id))
        } catch {
            presentError(error.localizedDescription)
        }
    }

    // Event monitor (tracked)

    /// True while the draft differs from the running monitor.
    var hasPendingEventMonitorChanges: Bool {
        guard let eventMonitor else { return false }
        return !eventMonitorDraft.isEquivalent(to: eventMonitor.config)
    }

    /// (Re)starts the server event monitor with `eventMonitorDraft`. The new
    /// monitor is created first and the previous one deleted right after: a
    /// rejected filter keeps the old monitor running, and only that short
    /// overlap could deliver an event twice.
    @discardableResult
    func applyEventMonitor(refreshConditions: Bool) async -> Bool {
        guard !isUpdatingEventMonitor else { return false }
        let config = eventMonitorDraft
        if let problem = config.validationMessage {
            ToastManager.postWarning(problem)
            return false
        }
        isUpdatingEventMonitor = true
        defer { isUpdatingEventMonitor = false }

        let status: EventMonitorStatus
        do {
            // The running monitor's subscription, else the default one (created
            // once when there is none, also with concurrent callers).
            let preferred = eventMonitor.flatMap { $0.isLive ? $0.subscriptionId : nil }
            let subscriptionId = try await service.ensureSubscription(preferred: preferred)
            status = try await service.startEventMonitor(
                EventMonitorRequest(nodeId: config.notifier, ofType: config.ofType, selectFields: config.selectFields,
                                    whereField: config.severityFilterEnabled ? "Severity" : nil,
                                    whereOp: config.severityFilterEnabled ? config.severityOperator : -1,
                                    whereValue: config.severityFilterEnabled ? config.trimmedThreshold : nil),
                in: subscriptionId)
        } catch {
            presentError(error.localizedDescription)
            return false
        }
        guard let key = status.key else { return false }
        await replaceEventMonitor(with: ActiveEventMonitor(
            localId: status.localId, subscriptionId: key.subscriptionId, monitoredItemId: key.monitoredItemId,
            config: config, startedAt: .now, revisedQueueSize: status.revisedQueueSize))
        logger.info("Event monitor \(key.monitoredItemId) started in subscription \(key.subscriptionId)")

        // Current alarm states; servers without A&C reject the call, which is fine here.
        if refreshConditions {
            do {
                try await service.conditionRefresh(subscriptionId: key.subscriptionId)
            } catch {
                logger.info("ConditionRefresh after start failed: \(error.localizedDescription)")
            }
        }
        return true
    }

    /// Deletes the tracked event monitor on the server (and from the plan,
    /// so a reconnect does not bring it back).
    func stopEventMonitor() async {
        guard let monitor = eventMonitor, !isUpdatingEventMonitor else { return }
        isUpdatingEventMonitor = true
        defer { isUpdatingEventMonitor = false }
        do {
            try await service.stopEventMonitor(monitor.localId)
        } catch {
            ToastManager.postWarning(String(localized: "The event monitor could not be removed on the server."),
                                     message: error.localizedDescription)
        }
        if eventMonitor?.localId == monitor.localId { eventMonitor = nil }
    }

    /// ConditionRefresh on the subscription holding the event monitor: the
    /// server re-sends the current state of all retained conditions.
    func refreshConditions() async {
        guard let monitor = eventMonitor, monitor.isLive else {
            ToastManager.postWarning(String(localized: "Start event monitoring first."))
            return
        }
        guard !isRefreshingConditions else { return }
        isRefreshingConditions = true
        defer { isRefreshingConditions = false }
        do {
            try await service.conditionRefresh(subscriptionId: monitor.subscriptionId)
            ToastManager.postSuccess(String(localized: "Condition refresh requested"))
        } catch {
            ToastManager.postError(String(localized: "Condition refresh failed"),
                                   message: error.localizedDescription)
        }
    }

    private func replaceEventMonitor(with monitor: ActiveEventMonitor) async {
        let previous = eventMonitor
        eventMonitor = monitor
        guard let previous, previous.localId != monitor.localId else { return }
        do {
            try await service.stopEventMonitor(previous.localId)
        } catch {
            logger.info("Previous event monitor not deleted: \(error.localizedDescription)")
        }
    }

    // Event types and fields

    /// Loads the server's own event types (BaseEventType subtypes, ns != 0).
    /// Runs unstructured so closing the UI that asked for it can't cancel the
    /// browse half-way and cache an incomplete list.
    func loadServerEventTypes(force: Bool = false) {
        guard service.isConnected, !isLoadingEventTypes, force || !hasLoadedEventTypes else { return }
        isLoadingEventTypes = true
        let scope = eventScopeURL
        Task { [weak self] in
            guard let self else { return }
            let types = await self.service.discoverEventTypes()
            self.isLoadingEventTypes = false
            guard scope == self.eventScopeURL else { return }    // server changed meanwhile
            self.serverEventTypes = types
            self.serverEventTypeNames = Dictionary(types.map { ($0.id, $0.name) },
                                                   uniquingKeysWith: { first, _ in first })
            self.hasLoadedEventTypes = true
        }
    }

    /// Display name of an event type NodeId string, nil when unknown.
    func eventTypeName(for typeId: String) -> String? {
        EventTypeCatalog.name(for: typeId) ?? serverEventTypeNames[typeId]
    }

    /// Sets the OfType filter of the draft. Fields of the previous server type
    /// are dropped; a server type adds its own fields once they are loaded.
    func selectDraftEventType(_ type: EventTypeInfo) {
        guard type != eventMonitorDraft.eventType else { return }
        eventMonitorDraft.eventType = type
        eventMonitorDraft.fields = eventMonitorDraft.fields.filter(EventMonitorConfig.isStandardField)
        guard type.nodeId.namespaceIndex != 0 else { return }
        Task { [weak self] in
            guard let self else { return }
            let keys = await self.loadCustomFieldKeys(for: type)
            guard self.eventMonitorDraft.eventType == type else { return }
            self.eventMonitorDraft.fields.formUnion(keys)
        }
    }

    /// Extra field keys of a server event type (cached per server).
    func loadCustomFieldKeys(for type: EventTypeInfo) async -> [String] {
        if let cached = customFieldKeys[type.id] { return cached }
        loadingFieldKeysTypeId = type.id
        let scope = eventScopeURL
        let keys = await service.eventFieldKeys(for: type.nodeId)
        if loadingFieldKeysTypeId == type.id { loadingFieldKeysTypeId = nil }
        guard scope == eventScopeURL else { return [] }
        customFieldKeys[type.id] = keys
        return keys
    }

    /// Restores the default select clauses (keeps the current type's fields).
    func resetDraftFields() {
        var fields = Set(EventFieldKey.defaults)
        if let custom = customFieldKeys[eventMonitorDraft.eventType.id] {
            fields.formUnion(custom)
        }
        eventMonitorDraft.fields = fields
    }

    // Bookkeeping

    /// Server-specific caches and draft parts are reset when another server connects.
    private func connectionStateChanged(_ state: OPCUAConnectionState) {
        guard state.isConnected, let url = main?.serverUrl ?? service.endpointUrl else { return }
        guard url != eventScopeURL else { return }
        let hadScope = eventScopeURL != nil
        eventScopeURL = url
        guard hadScope else { return }

        if !serverEventTypes.isEmpty || hasLoadedEventTypes {
            serverEventTypes = []
            serverEventTypeNames = [:]
            hasLoadedEventTypes = false
        }
        if !customFieldKeys.isEmpty { customFieldKeys = [:] }
        if eventMonitorDraft.eventType.nodeId.namespaceIndex != 0 {
            eventMonitorDraft.eventType = .baseEventType
            eventMonitorDraft.fields = eventMonitorDraft.fields.filter(EventMonitorConfig.isStandardField)
        }
        // A notifier node of the previous server means nothing here.
        if eventMonitorDraft.notifier != .server {
            eventMonitorDraft.notifier = .server
            eventMonitorDraft.notifierName = EventMonitorConfig().notifierName
        }
    }

    /// Folds newly received events (newest first) into `conditionStates`.
    private func trackConditionStates(_ events: [OPCUAEvent], now: Date = .now) {
        guard !events.isEmpty else {
            lastProcessedEventId = nil
            if !conditionStates.isEmpty { conditionStates = [:] }
            clearedSince = [:]
            return
        }
        var fresh: [OPCUAEvent] = []
        for event in events {
            if event.id == lastProcessedEventId { break }
            fresh.append(event)
        }
        lastProcessedEventId = events.first?.id
        let relevant = fresh.contains {
            $0.conditionKey != nil || $0.isRefreshEvent || Self.isOverflowEvent($0) || $0.eventType == "i=2789"
        }
        guard relevant || !clearedSince.isEmpty else { return }
        conditionStates = Self.foldConditionEvents(fresh.reversed(), into: conditionStates, now: now, tracker: &trackerState)
        scheduleClearedSweep()
    }

    /// Bookkeeping of `foldConditionEvents` between batches.
    struct ConditionTracker {
        var refreshedKeys: Set<String>?
        var refreshOverflowed = false
        var clearedSince: [String: Date] = [:]
        var overflowEvents = 0
        var refreshRequired = false
    }

    private var trackerState: ConditionTracker {
        get {
            ConditionTracker(refreshedKeys: refreshedConditionKeys, refreshOverflowed: refreshOverflowed,
                             clearedSince: clearedSince)
        }
        set {
            refreshedConditionKeys = newValue.refreshedKeys
            refreshOverflowed = newValue.refreshOverflowed
            clearedSince = newValue.clearedSince
            if newValue.overflowEvents > 0 { noteEventOverflow(newValue.overflowEvents) }
            if newValue.refreshRequired { scheduleRequiredRefresh() }
        }
    }

    /// Folds events (oldest first) into the condition states. Part 9: a
    /// RefreshEnd removes conditions not re-sent since RefreshStart, unless
    /// the server dropped events meanwhile (queue overflow). Branches with
    /// Retain=false go at once; a condition with Retain=false stays for
    /// `clearedConditionGrace` seconds.
    static func foldConditionEvents(_ events: some Sequence<OPCUAEvent>, into current: [String: OPCUAEvent],
                                    now: Date, tracker: inout ConditionTracker) -> [String: OPCUAEvent] {
        var states = current
        for event in events {
            if isOverflowEvent(event) {
                tracker.overflowEvents += 1
                if tracker.refreshedKeys != nil { tracker.refreshOverflowed = true }
                continue
            }
            switch event.eventType {
            case "i=2787":      // RefreshStartEventType
                tracker.refreshedKeys = []
                tracker.refreshOverflowed = false
                continue
            case "i=2788":      // RefreshEndEventType
                if let kept = tracker.refreshedKeys, !tracker.refreshOverflowed {
                    states = states.filter { kept.contains($0.key) }
                    tracker.clearedSince = tracker.clearedSince.filter { kept.contains($0.key) }
                }
                tracker.refreshedKeys = nil
                tracker.refreshOverflowed = false
                continue
            case "i=2789":      // RefreshRequiredEventType
                tracker.refreshRequired = true
                continue
            default:
                break
            }
            guard let key = event.conditionKey else { continue }
            tracker.refreshedKeys?.insert(key)
            if event.retain == false {
                if key.contains("#") {
                    // A branch that is no longer retained never comes back.
                    states.removeValue(forKey: key)
                    tracker.clearedSince.removeValue(forKey: key)
                    continue
                }
                tracker.clearedSince[key] = tracker.clearedSince[key] ?? now
            } else {
                tracker.clearedSince.removeValue(forKey: key)
            }
            states[key] = event
        }
        // Conditions no longer retained, after their grace period.
        for (key, since) in tracker.clearedSince where now.timeIntervalSince(since) >= clearedConditionGrace {
            states.removeValue(forKey: key)
            tracker.clearedSince.removeValue(forKey: key)
        }
        if states.count > maxConditionStates {
            let overflow = states.values.sorted { $0.timestamp < $1.timestamp }
                .prefix(states.count - maxConditionStates)
            for event in overflow {
                if let key = event.conditionKey { states.removeValue(forKey: key) }
            }
        }
        return states
    }

    /// EventQueueOverflowEventType (i=3035). Some servers send it with just
    /// one field holding the type, under whatever key was selected first.
    static func isOverflowEvent(_ event: OPCUAEvent) -> Bool {
        if event.eventType == "i=3035" { return true }
        guard event.fields.count <= 1 else { return false }
        return event.fields.values.contains {
            if case .nodeId(let id) = $0.typedValue { return id == "i=3035" }
            return false
        }
    }

    /// Without new events nothing would remove a cleared condition after its
    /// grace period: a light sweep runs while there are any.
    private func scheduleClearedSweep() {
        guard !clearedSince.isEmpty, clearedSweepTask == nil else { return }
        clearedSweepTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, !Task.isCancelled else { return }
                let now = Date.now
                let expired = self.clearedSince.filter { now.timeIntervalSince($0.value) >= Self.clearedConditionGrace }
                if !expired.isEmpty {
                    var states = self.conditionStates
                    for key in expired.keys {
                        states.removeValue(forKey: key)
                        self.clearedSince.removeValue(forKey: key)
                    }
                    self.conditionStates = states
                }
                if self.clearedSince.isEmpty {
                    self.clearedSweepTask = nil
                    return
                }
            }
        }
    }

    /// The server dropped events; told once per half minute, not per event.
    private func noteEventOverflow(_ count: Int) {
        eventOverflowCount += count
        lastEventOverflow = .now
        if let last = lastOverflowNotice, Date.now.timeIntervalSince(last) < 30 { return }
        lastOverflowNotice = .now
        logger.info("Event queue overflow reported by the server")
        ToastManager.postWarning(String(localized: "The server discarded events"),
                                 message: String(localized: "Its event queue overflowed. Alarm states may be incomplete; a condition refresh brings them up to date."))
    }

    /// RefreshRequiredEventType: the server asks for a ConditionRefresh (at
    /// most one per few seconds).
    private func scheduleRequiredRefresh() {
        guard refreshRequiredTask == nil else { return }
        refreshRequiredTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self else { return }
            self.refreshRequiredTask = nil
            guard let monitor = self.eventMonitor, monitor.isLive else { return }
            try? await self.service.conditionRefresh(subscriptionId: monitor.subscriptionId)
        }
    }

    /// A&C: Acknowledge (`confirm == false`) or Confirm an alarm condition,
    /// forwarding the operator's comment (may be empty, UA Part 9 §5.7.3).
    func acknowledge(_ event: OPCUAEvent, comment: String, confirm: Bool = false) async {
        let text = Self.normalizedComment(comment)
        do {
            try await service.acknowledgeCondition(event, comment: text, confirm: confirm)
            ToastManager.postSuccess(confirm
                ? String(localized: "ac.confirmed") : String(localized: "ac.acknowledged"))
        } catch {
            presentError(error.localizedDescription)
        }
    }

    /// A&C: Confirm an alarm condition with the operator's comment.
    func confirm(_ event: OPCUAEvent, comment: String) async {
        await acknowledge(event, comment: comment, confirm: true)
    }

    /// A&C: add a comment to a condition (no state change). An empty comment
    /// is rejected locally instead of sending a pointless AddComment call.
    func addComment(_ event: OPCUAEvent, comment: String) async {
        let text = Self.normalizedComment(comment)
        guard !text.isEmpty else {
            ToastManager.postWarning(String(localized: "Enter a comment first."))
            return
        }
        do {
            try await service.addConditionComment(event, comment: text)
            ToastManager.postSuccess(String(localized: "ac.commentAdded"))
        } catch { presentError(error.localizedDescription) }
    }

    private static func normalizedComment(_ comment: String) -> String {
        comment.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A&C: enable or disable a condition.
    func setEnabled(_ event: OPCUAEvent, enable: Bool) async {
        do {
            try await service.setConditionEnabled(event, enable: enable)
            ToastManager.postSuccess(enable
                ? String(localized: "ac.enabled") : String(localized: "ac.disabled"))
        } catch { presentError(error.localizedDescription) }
    }

    /// A&C: shelving. action 1 = OneShotShelve, 2 = TimedShelve (duration ms), else Unshelve.
    func shelve(_ event: OPCUAEvent, action: Int32, duration: Double = 0) async {
        if action == 2, !(duration.isFinite && duration > 0) {
            ToastManager.postWarning(String(localized: "Enter a shelving duration greater than zero."))
            return
        }
        do {
            try await service.shelveCondition(event, action: action, duration: duration)
            ToastManager.postSuccess(String(localized: "ac.shelvingApplied"))
        } catch { presentError(error.localizedDescription) }
    }

    /// A&C: OneShotShelve until the alarm returns to normal.
    func oneShotShelve(_ event: OPCUAEvent) async {
        await shelve(event, action: 1)
    }

    /// A&C: TimedShelve for `duration` milliseconds (UA Duration, > 0).
    func timedShelve(_ event: OPCUAEvent, duration: Double) async {
        await shelve(event, action: 2, duration: duration)
    }

    /// A&C: Unshelve.
    func unshelve(_ event: OPCUAEvent) async {
        await shelve(event, action: 0)
    }

    func clearDataChanges() {
        service.clearRecentDataChanges()
    }

    func clearEvents() {
        service.clearRecentEvents()
    }
}
