//
//  AppNotifier.swift
//  OPC_player
//
//  App-level watcher of all server connections: macOS notifications for
//  connection loss, server shutdown announcements and new alarms, optional
//  sound, Dock badge, and the recent-server list (only real connects count)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import AppKit
import Combine
import Observation
import UserNotifications

/// Notification preferences (Settings ▸ Notifications). Everything stays on
/// this Mac: local notifications only, no network.
enum NotificationPreferences {
    nonisolated static let connectionLossKey = "notify.connectionLoss"
    nonisolated static let connectionLossDelayKey = "notify.connectionLossDelay"
    nonisolated static let connectionRestoredKey = "notify.connectionRestored"
    nonisolated static let alarmsKey = "notify.alarms"
    nonisolated static let alarmMinSeverityKey = "notify.alarmMinSeverity"
    nonisolated static let soundKey = "notify.sound"
    nonisolated static let dockBadgeKey = "notify.dockBadge"
    nonisolated static let serverShutdownKey = "notify.serverShutdown"

    nonisolated static let defaultLossDelay = 10
    nonisolated static let lossDelayRange = 0...600
    nonisolated static let defaultMinSeverity = 700

    nonisolated static var connectionLoss: Bool { bool(connectionLossKey, false) }
    nonisolated static var connectionRestored: Bool { bool(connectionRestoredKey, true) }
    nonisolated static var alarms: Bool { bool(alarmsKey, false) }
    nonisolated static var sound: Bool { bool(soundKey, false) }
    nonisolated static var dockBadge: Bool { bool(dockBadgeKey, true) }
    /// On by default: a shutdown announcement is rare and always matters.
    nonisolated static var serverShutdown: Bool { bool(serverShutdownKey, true) }

    /// Short drops that reconnect within this time stay silent.
    nonisolated static var connectionLossDelay: Int {
        let value = (UserDefaults.standard.object(forKey: connectionLossDelayKey) as? NSNumber)?.intValue ?? defaultLossDelay
        return min(max(value, lossDelayRange.lowerBound), lossDelayRange.upperBound)
    }

    nonisolated static var alarmMinSeverity: Int {
        let value = (UserDefaults.standard.object(forKey: alarmMinSeverityKey) as? NSNumber)?.intValue ?? defaultMinSeverity
        return min(max(value, 1), 1000)
    }

    nonisolated private static func bool(_ key: String, _ fallback: Bool) -> Bool {
        (UserDefaults.standard.object(forKey: key) as? NSNumber)?.boolValue ?? fallback
    }

    /// Asks macOS for permission (first time only); false when denied.
    static func requestAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            return false
        }
    }

    static func isAuthorizationDenied() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }
}

/// Rules of the notifier without UI or system services (unit tested).
enum AttentionRules {
    enum Phase: Equatable, Sendable {
        /// Never connected or disconnected on purpose.
        case idle
        case connecting
        case connected
        /// Session lost, automatic reconnect running.
        case reconnecting
        /// Error state without a running reconnect.
        case failed

        /// Down without the user having disconnected.
        var isDisrupted: Bool { self == .reconnecting || self == .failed }
    }

    /// `reconnectStopped`: the automatic reconnect gave up on a permanent
    /// error but the client and its subscriptions are kept, so the state reads
    /// `.disconnected` without the user having disconnected.
    static func phase(state: OPCUAConnectionState, reconnecting: Bool, reconnectStopped: Bool = false) -> Phase {
        if reconnecting { return .reconnecting }
        switch state {
        case .connected: return .connected
        case .connecting: return .connecting
        case .error: return .failed
        case .disconnected: return reconnectStopped ? .failed : .idle
        }
    }

    static func phase(of viewModel: MainViewModel) -> Phase {
        phase(state: viewModel.connectionState, reconnecting: viewModel.isReconnecting,
              reconnectStopped: reconnectStopped(viewModel))
    }

    /// The automatic reconnect stopped (credentials, certificate, too many
    /// sessions …) and waits for Retry Now or Disconnect. Observable mirror
    /// of the service's ReconnectStopped state.
    static func reconnectStopped(_ viewModel: MainViewModel) -> Bool {
        viewModel.isReconnectStopped && !viewModel.isReconnecting
    }

    /// The rule the service state replaced; kept for callers that only have
    /// the separate values.
    static func reconnectStopped(state: OPCUAConnectionState, reconnecting: Bool,
                                 lastError: String?, hasClient: Bool) -> Bool {
        state == .disconnected && !reconnecting && lastError != nil && hasClient
    }

    /// A drop of a live session (not a failed first attempt, not a manual
    /// disconnect). Retry Now after a stopped reconnect (failed → reconnecting)
    /// is the same outage, not a new loss; the stop itself (reconnecting →
    /// failed) is reported at once.
    static func isLoss(from old: Phase, to new: Phase) -> Bool {
        (new == .reconnecting && old != .reconnecting && old != .failed)
            || (new == .failed && (old == .connected || old == .reconnecting))
    }

    /// Events newer than `lastSeen` (events come newest first) that deserve a
    /// notification: conditions that just became active and unacknowledged,
    /// or plain events, both at `minSeverity` or above. `notified` remembers
    /// conditions already announced until they clear or get acknowledged.
    static func newAlarms(in events: [OPCUAEvent], after lastSeen: UUID?, minSeverity: Int,
                          notified: inout Set<String>) -> [OPCUAEvent] {
        var fresh: [OPCUAEvent] = []
        for event in events {
            if event.id == lastSeen { break }
            fresh.append(event)
            if fresh.count >= 200 { break }
        }
        var result: [OPCUAEvent] = []
        for event in fresh.reversed() where !event.isRefreshEvent {
            if let key = event.conditionKey ?? (event.isCondition ? event.sourceNode.toString() : nil) {
                if event.isActive == true && event.isAcknowledged != true {
                    guard Int(event.severity) >= minSeverity, notified.insert(key).inserted else { continue }
                    result.append(event)
                } else {
                    notified.remove(key)
                }
            } else if Int(event.severity) >= minSeverity {
                result.append(event)
            }
        }
        return result
    }

    /// Active, unacknowledged conditions.
    static func activeAlarmCount(_ conditions: some Collection<OPCUAEvent>) -> Int {
        conditions.count { $0.isActive == true && $0.isAcknowledged != true }
    }

    /// A shutdown notice that deserves a notification: a new announcement,
    /// not the countdown of one already announced (servers lower
    /// SecondsTillShutdown every second, each value is a new notice).
    static func isNewShutdown(from old: ServerShutdownNotice?, to new: ServerShutdownNotice?) -> Bool {
        old == nil && new != nil
    }

    /// Alarm count, else "!" while a connection is down.
    static func badgeLabel(alarms: Int, disrupted: Int, enabled: Bool) -> String? {
        guard enabled else { return nil }
        if alarms > 0 { return alarms > 999 ? "999+" : "\(alarms)" }
        return disrupted > 0 ? "!" : nil
    }
}

/// Watches every connection of the pool (also those in the background).
@MainActor
final class AppNotifier {
    nonisolated static let categoryConnection = "connection"
    nonisolated static let categoryAlarm = "alarm"
    nonisolated static let showActionId = "show"
    nonisolated static let connectionKey = "connection"
    nonisolated static let kindKey = "kind"

    private struct Track {
        var phase: AttentionRules.Phase
        var lastEventId: UUID?
        var notifiedConditions: Set<String> = []
        var lossTask: Task<Void, Never>?
        var lossNotified = false
    }

    private let pool: ConnectionPool
    private let navigationState: NavigationState
    private var tracks: [UUID: Track] = [:]
    /// Every shutdown notice of the service (Combine): the observable mirror
    /// `MainViewModel.serverShutdown` would coalesce a quick end and restart.
    private var shutdownWatches: [UUID: AnyCancellable] = [:]
    private var lastShutdown: [UUID: ServerShutdownNotice] = [:]
    private var lastBadge: String?
    private var lastCounts = (alarms: 0, disrupted: 0)
    private var isStarted = false

    /// A notification ready for macOS.
    struct Delivery: Equatable, Sendable {
        let category: String
        let connection: UUID
        let title: String
        let body: String
    }

    /// Tests receive the notifications here instead of macOS.
    var deliveryOverride: ((Delivery) -> Void)?
    /// Replaceable so tests neither depend on the user's settings nor ask
    /// macOS for permission.
    var isShutdownNotificationEnabled: () -> Bool = { NotificationPreferences.serverShutdown }
    var requestAuthorization: () async -> Bool = { await NotificationPreferences.requestAuthorization() }

    init(pool: ConnectionPool, navigationState: NavigationState) {
        self.pool = pool
        self.navigationState = navigationState
    }

    /// `registerCategories: false` only watches (tests, no system services).
    func start(registerCategories: Bool = true) {
        guard !isStarted else { return }
        isStarted = true
        if registerCategories { registerNotificationCategories() }
        observe()
    }

    private func registerNotificationCategories() {
        let show = UNNotificationAction(identifier: Self.showActionId, title: String(localized: "Show"), options: [.foreground])
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: Self.categoryConnection, actions: [show], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.categoryAlarm, actions: [show], intentIdentifiers: []),
            UNNotificationCategory(identifier: PerformanceNotifier.category, actions: [show], intentIdentifiers: []),
        ])
    }

    /// One observation pass over everything that matters; re-armed after each change.
    private func observe() {
        let snapshot = withObservationTracking {
            pool.connections.map { connection in
                let viewModel = connection.viewModel
                return (id: connection.id, viewModel: viewModel,
                        phase: AttentionRules.phase(of: viewModel),
                        events: viewModel.events,
                        serverName: viewModel.serverInfo?.applicationName,
                        alarms: viewModel.unacknowledgedAlarmCount)
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        let ids = Set(snapshot.map(\.id))
        for (id, track) in tracks where !ids.contains(id) {
            track.lossTask?.cancel()
            tracks[id] = nil
        }
        watchShutdowns(snapshot.map { ($0.id, $0.viewModel) }, keeping: ids)
        var disrupted = 0
        for entry in snapshot {
            process(id: entry.id, viewModel: entry.viewModel, phase: entry.phase, events: entry.events)
            // The name arrives after the session: kept for File ▸ Open Recent.
            if entry.phase == .connected, let name = entry.serverName {
                ServerAliasStore.shared.rememberName(name, for: entry.viewModel.serverUrl)
            }
            if entry.phase.isDisrupted { disrupted += 1 }
        }
        updateBadge(alarms: snapshot.reduce(0) { $0 + $1.alarms }, disrupted: disrupted)
    }

    private func process(id: UUID, viewModel: MainViewModel, phase: AttentionRules.Phase, events: [OPCUAEvent]) {
        guard var track = tracks[id] else {
            // First sight: existing events and states are not news.
            tracks[id] = Track(phase: phase, lastEventId: events.first?.id)
            if phase == .connected { noteConnected(viewModel) }
            return
        }
        if track.phase != phase {
            let old = track.phase
            track.phase = phase
            if phase == .connected {
                track.lossTask?.cancel()
                track.lossTask = nil
                if track.lossNotified, NotificationPreferences.connectionRestored {
                    post(category: Self.categoryConnection, connection: id,
                         title: String(localized: "Connection restored"),
                         body: ServerNaming.displayName(for: viewModel, in: pool))
                }
                track.lossNotified = false
                if old != .reconnecting { noteConnected(viewModel) }
            } else if AttentionRules.isLoss(from: old, to: phase) {
                scheduleLossNotification(&track, id: id, viewModel: viewModel, immediately: phase == .failed)
            } else if phase == .idle {
                // Disconnected on purpose: nothing to report.
                track.lossTask?.cancel()
                track.lossTask = nil
                track.lossNotified = false
            }
        }
        if events.first?.id != track.lastEventId {
            var notified = track.notifiedConditions
            let alarms = AttentionRules.newAlarms(in: events, after: track.lastEventId,
                                                  minSeverity: NotificationPreferences.alarmMinSeverity,
                                                  notified: &notified)
            track.notifiedConditions = notified
            track.lastEventId = events.first?.id
            if !alarms.isEmpty { announce(alarms, connection: id, viewModel: viewModel) }
        } else if events.isEmpty, !track.notifiedConditions.isEmpty {
            // Event log cleared: conditions may be announced again.
            track.notifiedConditions = []
        }
        tracks[id] = track
    }

    /// One Combine watch per connection on the service's shutdown notice.
    private func watchShutdowns(_ connections: [(UUID, MainViewModel)], keeping ids: Set<UUID>) {
        for id in shutdownWatches.keys where !ids.contains(id) {
            shutdownWatches[id] = nil
            lastShutdown[id] = nil
        }
        for (id, viewModel) in connections where shutdownWatches[id] == nil {
            lastShutdown[id] = viewModel.opcuaService.serverShutdown
            shutdownWatches[id] = viewModel.opcuaService.$serverShutdown
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak viewModel] notice in
                    MainActor.assumeIsolated {
                        guard let self, let viewModel else { return }
                        self.shutdownChanged(notice, connection: id, viewModel: viewModel)
                    }
                }
        }
    }

    private func shutdownChanged(_ notice: ServerShutdownNotice?, connection id: UUID, viewModel: MainViewModel) {
        let old = lastShutdown[id]
        lastShutdown[id] = notice
        guard AttentionRules.isNewShutdown(from: old, to: notice), let notice,
              isShutdownNotificationEnabled() else { return }
        let name = ServerNaming.displayName(for: viewModel, in: pool)
        let title = String(localized: "Server shutting down: \(name)")
        let body = ServerShutdownText.detail(notice, now: .now)
        // On by default, so permission may not have been asked yet; macOS
        // asks only once and answers at once afterwards.
        Task { @MainActor [weak self] in
            guard let self, await self.requestAuthorization() else { return }
            self.post(category: Self.categoryConnection, connection: id, title: title, body: body)
            if NotificationPreferences.sound { Self.playSound() }
        }
    }

    /// A real connect: the server becomes a recent one and its name is kept.
    private func noteConnected(_ viewModel: MainViewModel) {
        let url = viewModel.serverUrl
        guard !url.isEmpty else { return }
        navigationState.pushRecent(url)
    }

    private func scheduleLossNotification(_ track: inout Track, id: UUID, viewModel: MainViewModel, immediately: Bool) {
        track.lossTask?.cancel()
        guard NotificationPreferences.connectionLoss else { return }
        let delay = immediately ? 0 : NotificationPreferences.connectionLossDelay
        // The loss was already announced: a later stop of the reconnect gets its own title.
        let alreadyNotified = track.lossNotified
        track.lossTask = Task { @MainActor [weak self, weak viewModel] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self, let viewModel, !viewModel.isConnected else { return }
            let name = ServerNaming.displayName(for: viewModel, in: self.pool)
            let stopped = !viewModel.isReconnecting
            let detail = viewModel.lastReconnectError ?? (stopped
                ? String(localized: "The automatic reconnect stopped.")
                : String(localized: "Reconnecting automatically…"))
            let title = stopped && alreadyNotified
                ? String(localized: "Automatic reconnect stopped: \(name)")
                : String(localized: "Connection lost: \(name)")
            self.post(category: Self.categoryConnection, connection: id, title: title, body: detail)
            self.tracks[id]?.lossNotified = true
            if NotificationPreferences.sound { Self.playSound() }
        }
    }

    private func announce(_ alarms: [OPCUAEvent], connection id: UUID, viewModel: MainViewModel) {
        guard NotificationPreferences.alarms else { return }
        let name = ServerNaming.displayName(for: viewModel, in: pool)
        if alarms.count > 3 {
            post(category: Self.categoryAlarm, connection: id,
                 title: String(localized: "\(alarms.count) new alarms: \(name)"),
                 body: alarms.prefix(3).map(Self.summary).joined(separator: "\n"))
        } else {
            for alarm in alarms {
                post(category: Self.categoryAlarm, connection: id,
                     title: String(localized: "Alarm (severity \(Int(alarm.severity))): \(name)"),
                     body: Self.summary(alarm))
            }
        }
        if NotificationPreferences.sound { Self.playSound() }
    }

    private static func summary(_ event: OPCUAEvent) -> String {
        let source = event.sourceName ?? event.conditionName ?? event.sourceNode.toString()
        return event.message.isEmpty ? source : "\(source): \(event.message)"
    }

    /// In the background the system plays the notification's own sound
    /// (`content.sound`); only an active app, where `willPresent` shows the
    /// notification silently, plays it here, so there is never a double sound.
    private static func playSound() {
        guard NSApp.isActive else { return }
        (NSSound(named: NSSound.Name("Funk")) ?? NSSound(named: NSSound.Name("Ping")))?.play()
    }

    private func post(category: String, connection: UUID, title: String, body: String) {
        if let deliveryOverride {
            deliveryOverride(Delivery(category: category, connection: connection, title: title, body: body))
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = category
        content.userInfo = [Self.connectionKey: connection.uuidString, Self.kindKey: category]
        if NotificationPreferences.sound { content.sound = .default }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    private func updateBadge(alarms: Int, disrupted: Int) {
        lastCounts = (alarms, disrupted)
        let label = AttentionRules.badgeLabel(alarms: alarms, disrupted: disrupted,
                                              enabled: NotificationPreferences.dockBadge)
        guard label != lastBadge else { return }
        lastBadge = label
        NSApp.dockTile.badgeLabel = label
    }

    /// Settings changed (badge switched off): apply without waiting for the next event.
    func preferencesChanged() {
        updateBadge(alarms: lastCounts.alarms, disrupted: lastCounts.disrupted)
    }

    /// Window scene a notification of `kind` opens instead of the main
    /// window (the long-run result lives in the Performance Test window).
    static func windowID(forKind kind: String?) -> String? {
        kind == PerformanceNotifier.category ? WindowID.performanceTest : nil
    }

    /// A click on a notification: show the connection (and its events).
    func handleResponse(connectionId: String?, kind: String?) {
        NSApp.activate()
        if let windowID = Self.windowID(forKind: kind), MainWindow.openWindow(id: windowID) { return }
        if let connectionId, let id = UUID(uuidString: connectionId), pool.connections.contains(where: { $0.id == id }) {
            pool.activate(id, navigationState: navigationState)
        }
        if kind == Self.categoryAlarm { navigationState.selectedTab = .events }
        MainWindow.show()
    }
}
