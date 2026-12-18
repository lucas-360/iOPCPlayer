//
//  ImprovedConnectionView.swift
//  OPC_player
//
//  Connection dialog: remembered server profiles, endpoint discovery on a
//  draft URL, reverse connect, login, read-only sessions, server-certificate
//  trust and inline failure causes with the stack's diagnostics.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ImprovedConnectionView: View {
    @Environment(MainViewModel.self) private var viewModel
    // Optional so the view still works where no NavigationState / pool is
    // injected (e.g. previews); NavigationState carries File > Open Recent's
    // pending URL, the pool adds parallel connections.
    @Environment(NavigationState.self) private var navigationState: NavigationState?
    @Environment(ConnectionPool.self) private var pool: ConnectionPool?
    @Environment(\.dismiss) private var dismiss

    /// Open the server discovery (FindServers / LDS) as soon as the dialog
    /// appears (Connection > Discover Servers).
    let autoDiscover: Bool

    init(autoDiscover: Bool = false) {
        self.autoDiscover = autoDiscover
    }

    /// Connection this dialog configures when it is not the visible one: a
    /// connection added in the background (`addConnection(activate: false)`)
    /// stays hidden until it has connected.
    @State private var addedTarget: MainViewModel?

    // Draft server URL. The running connection's URL changes only on connect.
    @State private var serverUrl: String = ""
    @State private var urlProblem: String?

    /// Dial the server, or wait for the server to dial in (reverse connect).
    @State private var connectMode: ConnectMode = .direct
    @State private var reversePort = Int(ConnectionViewModel.ReverseSettings.defaultPort)
    @State private var expectedServerUri = ""
    @State private var reverseTimeout = Self.defaultReverseTimeout
    @State private var reverseSecurity: OPCUAEndpoint.SecurityMode = .none

    // Discovery results of the draft URL; never written to the view model
    // before a connect, so discovering another server leaves the running
    // connection (sidebar, Server Info, Reconnect) alone.
    @State private var endpoints: [OPCUAEndpoint] = []
    /// URL the shown endpoints were discovered for; endpoints of another URL
    /// are hidden and never used for a connect.
    @State private var discoveredUrl: String?
    /// When the shown endpoints were fetched; nil for endpoints taken over
    /// from the running session (their certificate may be days old).
    @State private var endpointsFetchedAt: Date?
    @State private var selectedEndpoint: OPCUAEndpoint?
    @State private var isDiscovering = false
    @State private var discoveryTask: Task<Void, Never>?
    /// Only the newest discovery may update the dialog.
    @State private var discoveryGeneration = 0
    /// Security of the loaded profile or live session, used to pick the same
    /// endpoint again after discovery.
    @State private var rememberedMode: OPCUAEndpoint.SecurityMode?
    @State private var rememberedPolicy: String?
    /// Server the remembered security belongs to; another server's choice
    /// never steers the endpoint of this one.
    @State private var rememberedUrl: String?
    @State private var showServerDiscovery = false

    // Connect flow
    @State private var connectAttempt: Task<Void, Never>?
    /// Unattended connect at launch; its Keychain lookup can wait on a
    /// prompt, so Cancel, closing the sheet or editing the login stops it.
    @State private var autoConnectTask: Task<Void, Never>?
    /// Connection the running/paused flow configures (the active one, or a
    /// connection added for "Connect as Additional Server").
    @State private var connectTarget: MainViewModel?
    /// Connect flows still running (a restarted flow overlaps briefly).
    @State private var runningConnects = 0
    @State private var connectionStep: ConnectionStep = .idle
    /// The footer's Disconnect is still tearing the session down.
    @State private var isDisconnecting = false
    @State private var failure: ConnectionFailure?

    // Server certificate decisions (the connect resumes afterwards).
    @State private var pendingTrust: CertificateDisplayInfo?
    @State private var pendingChange: CertificateChange?
    @State private var pendingTrustUrl = ""
    /// ApplicationUri the endpoint of the pending decision announced.
    @State private var pendingTrustServerUri: String?
    @State private var showDiagnostics = false
    @State private var showCommunicationLog = false
    /// Settings of the connect waiting for a certificate decision.
    @State private var pausedDraft: ConnectionViewModel.ConnectionDraft?

    // Authentication
    @State private var authType: OPCUAClientConfiguration.AuthenticationType = .anonymous
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var rememberPassword = false
    /// Password used when the field stays empty (Keychain or live session).
    @State private var storedSecret: StoredSecret?
    @State private var clientCertPath = ""
    @State private var clientKeyPath = ""
    /// "Read only (live plant)": stored in the profile, applied to
    /// `MainViewModel.isReadOnly` before the connect.
    @State private var readOnly = false
    /// The toggle was switched on only because the typed server has a saved
    /// read-only profile; it goes off again when the URL no longer matches,
    /// unless the user touched it in between.
    @State private var readOnlyFromSavedProfile = false
    /// Popover explaining Open as Additional Connection and Replace.
    @State private var showParallelInfo = false

    // Advanced (seeded from the profile, the live session or Settings)
    @State private var showAdvanced: Bool = false
    @State private var connectTimeout: Double = Double(AppSettings.connectTimeout)
    @State private var sessionTimeout: Double = Double(AppSettings.sessionTimeout)

    // Profiles ("Recent Servers"; cleared together with File > Open Recent)
    @AppStorage(NavigationState.recentServersKey) private var recentServersData: Data = Data()
    @State private var selectedProfileID: UUID?
    @State private var renameTarget: ConnectionProfile?
    @State private var renameText = ""

    enum ConnectionStep: Equatable {
        case idle
        case validating
        case discovering
        case connecting
        /// Reverse connect: listening until the server dials in.
        case waitingForServer
        case connected
        case error(String)
    }

    /// Seconds a reverse connect waits for the server unless a profile says otherwise.
    static let defaultReverseTimeout = 60

    enum ConnectMode: Hashable {
        case direct
        case reverse
    }

    struct StoredSecret: Equatable {
        enum Source { case keychain, session }
        let url: String
        let username: String
        let password: String
        let source: Source
    }

    private enum ScrollTarget: Hashable {
        case endpoints
    }

    struct CertificateChange: Identifiable {
        let id = UUID()
        let previous: CertificateDisplayInfo
        let presented: CertificateDisplayInfo
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            ScrollViewReader { scroller in
                ScrollView {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xl) {
                        if !recentProfiles.isEmpty {
                            recentServersSection
                        }

                        serverUrlSection

                        if connectionStep != .idle {
                            connectionStatusSection
                        }

                        // Endpoints (only those discovered for the current URL)
                        if connectMode == .direct && !endpoints.isEmpty && discoveredUrl == trimmedUrl {
                            endpointsSection
                                .id(ScrollTarget.endpoints)
                        }

                        authenticationSection

                        readOnlySection

                        advancedSection
                    }
                    .padding(DesignTokens.Spacing.xl)
                }
                .onChange(of: failure?.stage) { _, stage in
                    // Only weaker endpoints are offered: the way on is to pick
                    // one of them, so bring the list into view below the warning.
                    guard stage == .weakerSecurity, !endpoints.isEmpty else { return }
                    // After the list is laid out with the new state.
                    Task { withAnimation { scroller.scrollTo(ScrollTarget.endpoints, anchor: .bottom) } }
                }
            }

            Divider()
            footer
        }
        .frame(minWidth: 560, minHeight: 650)
        .onAppear(perform: prefillOnAppear)
        .onDisappear {
            discoveryTask?.cancel()
            autoConnectTask?.cancel()
        }
        .task(id: credentialKey) { await loadStoredPassword() }
        .sheet(item: $pendingTrust) { info in
            CertificateTrustSheet(
                info: info,
                serverUrl: pendingTrustUrl,
                onTrust: { trustAndContinue(info) },
                onReject: {
                    pendingTrust = nil
                    pausedDraft = nil
                    fail(certificateRejection(info, fallback: String(localized: "Server certificate not trusted")))
                },
                endpointApplicationUri: pendingTrustServerUri)
        }
        .sheet(item: $pendingChange) { change in
            CertificateChangedSheet(
                previous: change.previous,
                presented: change.presented,
                serverUrl: pendingTrustUrl,
                onReplace: { replaceAndContinue(change) },
                onCancel: {
                    pendingChange = nil
                    pausedDraft = nil
                    fail(certificateRejection(change.presented,
                                              fallback: String(localized: "The server certificate has changed. The connection was cancelled.")))
                })
        }
        .sheet(isPresented: $showCommunicationLog) {
            CommunicationLogView(viewModel: connectTarget ?? subject)
        }
        .sheet(isPresented: $showServerDiscovery) {
            ServerDiscoverySheet { url in
                adoptURL(url)
                startDiscovery()
            }
        }
        .alert("Rename Server", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let target = renameTarget {
                    // An entry known only from File › Open Recent is stored now.
                    var list = storedProfiles
                    if !list.contains(where: { $0.id == target.id }) { list.append(target) }
                    saveProfiles(ConnectionProfileStore.renaming(target.id, to: renameText, in: list))
                }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        } message: {
            Text("Leave the name empty to show the server's own name.")
        }
    }

    // Derived state

    private var trimmedUrl: String {
        serverUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isValidUrl: Bool { !trimmedUrl.isEmpty && urlProblem == nil }

    private func sameServer(_ lhs: String, _ rhs: String) -> Bool {
        ConnectionProfile.normalizedURL(lhs) == ConnectionProfile.normalizedURL(rhs)
    }

    /// The connection the dialog configures: one added in the background,
    /// else the visible one.
    private var subject: MainViewModel { addedTarget ?? viewModel }

    /// Connected, connecting, or reconnecting with its subscriptions kept.
    private var subjectInUse: Bool {
        // A stopped reconnect keeps its client and subscriptions: in use.
        subject.isConnected || subject.isReconnecting || subject.connectionState == .connecting
            || subject.isReconnectStopped || subject.opcuaService.hasClient
    }

    private var safeReversePort: UInt16 { UInt16(clamping: max(reversePort, 0)) }

    /// The draft names the server this connection talks to: the same URL,
    /// or the same reverse listener (port, wait and expected server URI).
    /// The same check as the connect flow, so "Reconnect" only shows where
    /// the subscriptions are really kept.
    private var draftMatchesSubject: Bool {
        ConnectionViewModel.targetsSameServer(liveUrl: subject.serverUrl,
                                              liveReverse: subject.opcuaService.reverseParameters,
                                              draft: currentDraft())
    }

    /// The automatic reconnect of this connection runs (or stopped with the
    /// client kept).
    private var subjectWaitsForReconnect: Bool {
        !subject.isConnected && (subject.isReconnecting || subject.opcuaService.hasClient)
    }

    /// The dialog shows the server of the running connection.
    private var showsLiveServer: Bool {
        subject.isConnected && draftMatchesSubject
    }

    /// The automatic reconnect to the draft's server with the same login is
    /// running (or stopped with the client kept): Connect only makes it try
    /// at once. The same decision as the connect flow.
    private var retriesLiveServer: Bool {
        let draft = currentDraft()
        return ConnectionViewModel.shouldRetryReconnect(
            isConnected: subject.isConnected, waiting: subjectWaitsForReconnect, liveUrl: subject.serverUrl,
            liveReverse: subject.opcuaService.reverseParameters, config: subject.configuration, draft: draft,
            password: secret(typed: password, user: draft.username, url: draft.url))
    }

    /// The automatic reconnect to the draft's server runs, but with another
    /// login or timeouts: Connect starts a new session instead.
    private var replacesReconnectingSession: Bool {
        subjectWaitsForReconnect && draftMatchesSubject && !retriesLiveServer
    }

    /// The reverse settings can't start a connect; nil when they can.
    private var reverseProblem: String? {
        ConnectionViewModel.reverseProblem(port: reversePort, expectedServerUri: expectedServerUri,
                                           authType: authType, securityMode: reverseSecurity)
    }

    /// The draft can be connected (URL or reverse settings, and the login).
    private var canStart: Bool {
        let target = connectMode == .direct ? isValidUrl : reverseProblem == nil
        return target && canConnectWithSelectedAuth
    }

    /// Another server while this connection is in use: offer a parallel one.
    private var canAddParallelConnection: Bool {
        guard pool != nil, navigationState != nil, canStart else { return false }
        return subjectInUse && !draftMatchesSubject
    }

    /// Another open connection already talks to the draft URL.
    private var otherConnectionServingUrl: ServerConnection? {
        guard connectMode == .direct, let pool, isValidUrl, let existing = pool.connection(serving: trimmedUrl),
              existing.viewModel !== subject else { return nil }
        return existing
    }

    /// Name of this connection as the sidebar shows it.
    private var subjectName: String {
        ServerNaming.displayName(for: subject, in: pool)
    }

    private var storedProfiles: [ConnectionProfile] { ConnectionProfileStore.decode(recentServersData) }

    /// Profiles plus the URLs File › Open Recent knows, newest first.
    private var recentProfiles: [ConnectionProfile] {
        ConnectionProfileStore.merged(storedProfiles, withRecentURLs: navigationState?.recentConnections ?? [])
    }

    /// Saved settings for a typed URL that are not loaded yet.
    private var unappliedProfile: ConnectionProfile? {
        guard isValidUrl, let profile = ConnectionProfileStore.profile(for: trimmedUrl, in: storedProfiles),
              profile.id != selectedProfileID, profile.authType != nil else { return nil }
        return profile
    }

    /// The typed server has a saved profile with Read only that is not
    /// loaded: a connect keeps it read only, whatever the toggle shows.
    private var savedReadOnlyApplies: Bool {
        connectMode == .direct && isValidUrl && ConnectionProfileStore.keepsSavedReadOnly(for: trimmedUrl, loaded: selectedProfileID,
                                                                in: storedProfiles)
    }

    private var matchingSecret: StoredSecret? {
        guard let storedSecret, storedSecret.username == username, sameServer(storedSecret.url, trimmedUrl) else { return nil }
        return storedSecret
    }

    /// Security remembered for `url`: the loaded profile or live session
    /// when it belongs to that server, else the server's saved profile. A
    /// connect never silently uses a weaker mode than this.
    private func rememberedSecurity(for url: String, profileID: UUID? = nil)
        -> (mode: OPCUAEndpoint.SecurityMode?, policy: String?) {
        if let rememberedUrl, sameServer(rememberedUrl, url) { return (rememberedMode, rememberedPolicy) }
        let profile = ConnectionProfileStore.profile(for: url, preferring: profileID ?? selectedProfileID, in: storedProfiles)
        return (profile?.securityMode, profile?.securityPolicyUri)
    }

    private var credentialKey: String {
        authType == .userPassword ? "\(ConnectionProfile.normalizedURL(serverUrl))|\(username)" : ""
    }

    private var safeConnectTimeout: UInt32 { UInt32(min(max(connectTimeout.isFinite ? connectTimeout : 0, 1000), 120_000)) }
    private var safeSessionTimeout: UInt32 { UInt32(min(max(sessionTimeout.isFinite ? sessionTimeout : 0, 10_000), 3_600_000)) }

    // Prefill

    /// Initial state: File > Open Recent's pending URL with its profile, else
    /// the running connection's settings (so Reconnect keeps login and
    /// security), else the most recent profile, else the Settings default.
    private func prefillOnAppear() {
        connectTimeout = Double(AppSettings.connectTimeout)
        sessionTimeout = Double(AppSettings.sessionTimeout)
        // "Add Server…" may have added a connection in the background; it is
        // configured here while the visible one keeps running.
        if addedTarget == nil { addedTarget = pool?.pendingConnection?.viewModel }
        let viewModel = subject

        var shouldDiscover = false
        var showsLiveConfiguration = false
        if let pending = navigationState?.pendingConnectionURL {
            // The entry the user picked wins over another profile of the same URL.
            let preferred = navigationState?.pendingConnectionProfileID
            let autoConnect = navigationState?.pendingAutoConnect ?? false
            navigationState?.pendingConnectionURL = nil
            navigationState?.pendingConnectionProfileID = nil
            navigationState?.pendingAutoConnect = false
            let profile = ConnectionProfileStore.profile(for: pending, preferring: preferred, in: storedProfiles)
            if let profile {
                applyProfile(profile)
            }
            serverUrl = pending
            if autoConnect, let profile, !autoDiscover {
                validateUrl()
                connectAutomaticallyIfPossible(profile)
                return
            }
            shouldDiscover = true
        } else if (viewModel.hasUsedServerUrl || viewModel.isConnected), !viewModel.serverUrl.isEmpty {
            adoptLiveConfiguration()
            showsLiveConfiguration = true
        } else if let last = storedProfiles.first {
            applyProfile(last)
        } else {
            serverUrl = AppSettings.defaultServerUrl
        }
        validateUrl()

        if autoDiscover {
            showServerDiscovery = true
        } else if shouldDiscover, isValidUrl {
            startDiscovery()
        } else if showsLiveConfiguration {
            checkRenewedCertificateOfStoppedReconnect()
        }
    }

    /// Opened for a secure connection whose automatic reconnect stopped on
    /// a certificate check ("Retry Now" opens the dialog then): retrying
    /// would fail the same way, so the certificate the server presents now
    /// is fetched and the trust or change prompt shown for it. Confirming
    /// reconnects with a new trust list and keeps the subscriptions; when
    /// the certificate is not the cause, the failure is shown with Retry.
    private func checkRenewedCertificateOfStoppedReconnect() {
        let target = subject
        guard ConnectionTrust.retryOpensConnectionDialog(reconnectStopped: target.isReconnectStopped,
                                                         reverse: target.opcuaService.reverseParameters != nil,
                                                         mode: target.configuration.securityMode,
                                                         reconnectError: target.lastReconnectError),
              let message = target.lastReconnectError, isValidUrl, runningConnects == 0 else { return }
        let draft = currentDraft()
        let failure = ConnectionFailure(stage: .connect, message: message, url: draft.url)
        connectAttempt?.cancel()
        discoveryTask?.cancel()
        connectTarget = target
        connectionStep = .connecting
        runningConnects += 1
        connectAttempt = Task {
            defer { runningConnects -= 1 }
            if await askAboutRenewedCertificate(of: target, draft: draft, failure: failure) { return }
            guard !Task.isCancelled else { return }
            fail(failure)
        }
    }

    /// Settings ▸ Connection ▸ connect at launch without asking: connects
    /// only when the profile needs no input (anonymous or a Keychain password,
    /// no security or a server certificate trusted before). Otherwise the
    /// dialog stays prefilled for the user, as without the setting.
    private func connectAutomaticallyIfPossible(_ profile: ConnectionProfile) {
        let user = profile.username ?? ""
        let url = profile.url
        let needsPassword = profile.authType == .userPassword
        // The login the profile filled in; a user edit meanwhile wins.
        let filledAuth = authType
        let filledUser = username
        autoConnectTask?.cancel()
        autoConnectTask = Task {
            var hasPassword = false
            if needsPassword, profile.rememberPassword, !user.isEmpty {
                let key = ConnectionProfile.normalizedURL(url)
                let found = await Task.detached(priority: .userInitiated) {
                    (try? KeychainService.shared.loadPassword(for: key, username: user))
                        ?? (try? KeychainService.shared.loadPassword(for: url, username: user))
                }.value
                guard !Task.isCancelled else { return }
                if let found {
                    storedSecret = StoredSecret(url: url, username: user, password: found, source: .keychain)
                    hasPassword = true
                }
            }
            guard !Task.isCancelled else { return }
            let trusted = CertificateTrustStore.hasTrustedCertificate(forServer: url)
            let loginUnchanged = authType == filledAuth && username == filledUser && password.isEmpty
            guard sameServer(url, trimmedUrl), loginUnchanged, runningConnects == 0, isValidUrl,
                  ConnectionActions.connectsWithoutInput(profile, hasStoredPassword: hasPassword,
                                                         hasTrustedCertificate: trusted) else {
                if isValidUrl, runningConnects == 0 { startDiscovery() }
                return
            }
            primaryAction()
        }
    }

    /// The running connection's endpoint, login and timeouts.
    private func adoptLiveConfiguration() {
        let viewModel = subject
        let config = viewModel.configuration
        readOnly = viewModel.isReadOnly
        readOnlyFromSavedProfile = false
        if let reverse = viewModel.opcuaService.reverseParameters {
            connectMode = .reverse
            reversePort = Int(reverse.port)
            expectedServerUri = reverse.expectedServerUri ?? ""
            reverseTimeout = Int(reverse.timeout.components.seconds)
            reverseSecurity = config.securityMode == .invalid ? .none : config.securityMode
        } else {
            connectMode = .direct
        }
        serverUrl = viewModel.serverUrl
        authType = config.authType
        username = config.username
        connectTimeout = Double(config.connectTimeout)
        sessionTimeout = Double(config.sessionTimeout)
        rememberedMode = config.securityMode
        rememberedPolicy = config.securityPolicy
        rememberedUrl = viewModel.serverUrl
        if config.authType == .certificate {
            clientCertPath = config.certificatePath
            clientKeyPath = config.privateKeyPath
        }
        if !config.password.isEmpty {
            storedSecret = StoredSecret(url: viewModel.serverUrl, username: config.username,
                                        password: config.password, source: .session)
        }
        let profile = ConnectionProfileStore.profile(for: viewModel.serverUrl, in: storedProfiles)
        selectedProfileID = profile?.id
        rememberPassword = profile?.rememberPassword ?? false
        if !viewModel.availableEndpoints.isEmpty {
            endpoints = viewModel.availableEndpoints
            discoveredUrl = trimmedUrl
            // Not fresh: a secure connect fetches the certificate again.
            endpointsFetchedAt = nil
            let remembered = rememberedSecurity(for: trimmedUrl)
            selectedEndpoint = viewModel.selectedEndpoint.flatMap { live in endpoints.first { $0 == live } }
                ?? ConnectionViewModel.bestEndpoint(in: endpoints, mode: remembered.mode,
                                                    policy: remembered.policy, auth: authType)
        }
        if authType == .certificate, clientCertPath.isEmpty { loadCertificateFiles(for: serverUrl) }
    }

    /// Loads a remembered server: URL, endpoint choice, login, timeouts.
    private func applyProfile(_ profile: ConnectionProfile) {
        selectedProfileID = profile.id
        serverUrl = profile.url
        authType = profile.authType ?? .anonymous
        username = profile.username ?? ""
        password = ""
        rememberPassword = profile.rememberPassword
        rememberedMode = profile.securityMode
        rememberedPolicy = profile.securityPolicyUri
        rememberedUrl = profile.url
        connectTimeout = Double(profile.connectTimeout ?? UInt32(clamping: AppSettings.connectTimeout))
        sessionTimeout = Double(profile.sessionTimeout ?? UInt32(clamping: AppSettings.sessionTimeout))
        readOnly = profile.readOnly
        readOnlyFromSavedProfile = false
        if let port = profile.reversePort {
            connectMode = .reverse
            reversePort = Int(port)
            expectedServerUri = profile.reverseServerUri ?? ""
            reverseTimeout = profile.reverseTimeout ?? Self.defaultReverseTimeout
            reverseSecurity = profile.securityMode.flatMap { $0 == .invalid ? nil : $0 } ?? .none
        } else {
            connectMode = .direct
        }
        clientCertPath = ""
        clientKeyPath = ""
        if authType == .certificate { loadCertificateFiles(for: profile.url) }
        validateUrl()
    }

    /// A URL from Find Servers: its profile if there is one.
    private func adoptURL(_ url: String) {
        if let profile = ConnectionProfileStore.profile(for: url, in: storedProfiles) {
            applyProfile(profile)
        }
        // A server found by discovery is dialled, never waited for.
        connectMode = .direct
        serverUrl = url
        validateUrl()
    }

    /// Remembered certificate/key files (security-scoped bookmarks in the
    /// Keychain) for certificate login.
    private func loadCertificateFiles(for url: String) {
        let accounts = [
            (ConnectionProfile.certificateAccount(.certificate, url: url),
             ConnectionProfile.legacyCertificateAccount(.certificate, url: url)),
            (ConnectionProfile.certificateAccount(.privateKey, url: url),
             ConnectionProfile.legacyCertificateAccount(.privateKey, url: url)),
        ]
        Task {
            let paths = await Task.detached(priority: .userInitiated) {
                accounts.map { account, legacy in
                    (try? KeychainService.shared.loadCertificatePath(for: account))
                        ?? (try? KeychainService.shared.loadCertificatePath(for: legacy))
                }
            }.value
            guard sameServer(url, trimmedUrl), paths.count == 2 else { return }
            if clientCertPath.isEmpty, let cert = paths[0] { clientCertPath = cert }
            if clientKeyPath.isEmpty, let key = paths[1] { clientKeyPath = key }
        }
    }

    /// Keychain password for the draft server and user (debounced while
    /// typing). The live session's password wins for its own server.
    private func loadStoredPassword() async {
        let user = username
        let url = trimmedUrl
        guard authType == .userPassword, !user.isEmpty, !url.isEmpty else { return }
        if matchingSecret?.source == .session { return }
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        let key = ConnectionProfile.normalizedURL(url)
        let found = await Task.detached(priority: .userInitiated) {
            (try? KeychainService.shared.loadPassword(for: key, username: user))
                ?? (try? KeychainService.shared.loadPassword(for: url, username: user))
        }.value
        guard !Task.isCancelled else { return }
        if let found {
            storedSecret = StoredSecret(url: url, username: user, password: found, source: .keychain)
            rememberPassword = true
        } else if storedSecret?.source == .keychain {
            storedSecret = nil
        }
    }

    // Header

    private var header: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            ZStack {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                    .fill(Color.accentColor.opacity(0.1))
                    .frame(width: 44, height: 44)

                Image(systemName: "server.rack")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                Text("Connect to Server")
                    .font(.title3)
                    .fontWeight(.semibold)

                Text("Enter server URL or select from recent connections")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            connectionStatusBadge

            HelpLink(topic: .connecting)
        }
        .padding(.horizontal, DesignTokens.Spacing.xl)
        .padding(.vertical, DesignTokens.Spacing.lg)
    }

    @ViewBuilder
    private var connectionStatusBadge: some View {
        if subject.isReconnecting {
            // The workspace is kept while the automatic reconnect runs.
            Badge(text: "Reconnecting…", color: .orange)
                .help(subject.lastReconnectError ?? subject.serverUrl)
        } else {
            connectionStateBadge
        }
    }

    @ViewBuilder
    private var connectionStateBadge: some View {
        switch subject.connectionState {
        case .connected:
            Badge(text: "Connected", color: .statusConnected)
                .help(subject.serverUrl)
        case .connecting:
            HStack(spacing: DesignTokens.Spacing.xs) {
                ProgressView()
                    .controlSize(.small)
                Text("Connecting…")
                    .font(.caption)
            }
        case .error(let msg):
            Badge(text: "Error", color: .statusError)
                .help(msg)
        default:
            EmptyView()
        }
    }

    // Recent Servers Section

    private var recentServersSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            SectionHeader("Recent Servers", icon: "clock")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    ForEach(recentProfiles) { profile in
                        RecentServerCard(
                            profile: profile,
                            isSelected: profile.id == selectedProfileID
                                || (selectedProfileID == nil && sameServer(profile.url, trimmedUrl)),
                            onSelect: {
                                applyProfile(profile)
                                startDiscovery()
                            },
                            onConnect: {
                                applyProfile(profile)
                                startConnect()
                            },
                            onRemove: { removeProfile(profile) },
                            onRename: {
                                renameText = profile.customName ?? ""
                                renameTarget = profile
                            },
                            onDuplicate: {
                                var list = storedProfiles
                                if !list.contains(where: { $0.id == profile.id }) { list.append(profile) }
                                saveProfiles(ConnectionProfileStore.duplicating(profile.id, in: list))
                            }
                        )
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func saveProfiles(_ profiles: [ConnectionProfile]) {
        recentServersData = ConnectionProfileStore.encode(profiles)
    }

    /// Removes the card and the same server from File › Open Recent, so the
    /// two lists don't diverge. The password saved for the entry goes too
    /// (asking first when other entries share it), and the remembered
    /// certificate files once no entry of the server is left.
    private func removeProfile(_ profile: ConnectionProfile) {
        var remaining = ConnectionProfileStore.removing(profile.id, from: storedProfiles)
        var forgotten: ConnectionActions.SavedLogin?
        switch ConnectionActions.passwordCleanup(removing: profile, remaining: remaining) {
        case .none:
            break
        case .delete(let login):
            forgotten = login
        case .ask(let login, let others):
            if ConnectionActions.confirmDeletingSharedPassword(username: login.username, sharedWith: others) {
                forgotten = login
            }
        }
        if let forgotten {
            remaining = remaining.map { entry in
                guard entry.key == forgotten.key, entry.username == forgotten.username else { return entry }
                var updated = entry
                updated.rememberPassword = false
                return updated
            }
            if let storedSecret, storedSecret.source == .keychain, storedSecret.username == forgotten.username,
               ConnectionProfile.normalizedURL(storedSecret.url) == forgotten.key {
                self.storedSecret = nil
            }
            if username == forgotten.username, ConnectionProfile.normalizedURL(trimmedUrl) == forgotten.key {
                rememberPassword = false
            }
        }
        saveProfiles(remaining)
        let stillListed = remaining.contains { $0.key == profile.key }
        if forgotten != nil || !stillListed {
            let removed = profile
            let passwords = forgotten != nil
            Task.detached(priority: .utility) {
                ConnectionActions.deleteSavedCredentials(of: [removed], passwords: passwords, certificateFiles: !stillListed)
            }
        }
        if !stillListed, let navigationState {
            navigationState.recentConnections.removeAll { sameServer($0, profile.url) }
        }
        if selectedProfileID == profile.id { selectedProfileID = nil }
    }

    // Server URL Section

    private var serverUrlSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            SectionHeader(connectMode == .direct ? "Server URL" : "Reverse Connect",
                          icon: connectMode == .direct ? "link" : "arrow.down.left.circle")

            Picker("Connection Type", selection: $connectMode) {
                Text("Connect to Server").tag(ConnectMode.direct)
                Text("Wait for Server (Reverse)").tag(ConnectMode.reverse)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(runningConnects > 0)
            .help(Text("Reverse connect: the server opens the connection to this Mac, e.g. when a firewall only allows connections out of the plant network."))
            .onChange(of: connectMode) { _, _ in
                if case .error = connectionStep {
                    connectionStep = .idle
                    failure = nil
                }
            }

            if connectMode == .direct {
                directServerFields
            } else {
                reverseServerFields
            }
        }
    }

    private var directServerFields: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Image(systemName: validationIcon)
                        .font(.caption)
                        .foregroundStyle(validationColor)
                        .accessibilityHidden(true)

                    // Real title for VoiceOver; the URL pattern is only the prompt.
                    TextField("Server URL", text: $serverUrl,
                              prompt: Text(verbatim: "opc.tcp://hostname:port"))
                        .labelsHidden()
                        .textFieldStyle(.plain)
                        .font(.system(.body, design: .monospaced))
                        .onChange(of: serverUrl) { _, _ in
                            validateUrl()
                            // Endpoints belong to the URL they were discovered
                            // for; never keep another server's selection.
                            if trimmedUrl != discoveredUrl { selectedEndpoint = nil }
                            if let selectedProfileID,
                               let profile = storedProfiles.first(where: { $0.id == selectedProfileID }),
                               !sameServer(profile.url, trimmedUrl) {
                                self.selectedProfileID = nil
                            }
                            if case .error = connectionStep {
                                connectionStep = .idle
                                failure = nil
                            }
                        }
                }
                .padding(DesignTokens.Spacing.sm)
                .background(.quaternary.opacity(0.5))
                .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                        .strokeBorder(isValidUrl || trimmedUrl.isEmpty ? Color.clear : Color.red.opacity(0.5), lineWidth: 1)
                )

                Button {
                    startDiscovery()
                } label: {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        if isDiscovering {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                        }
                        Text("Discover")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isDiscovering || !isValidUrl)
                .help(Text("Fetch the endpoints (security modes and login methods) of this server"))
            }

            if let urlProblem, !trimmedUrl.isEmpty {
                Text(urlProblem)
                    .font(.caption)
                    .foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let profile = unappliedProfile {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Image(systemName: "person.crop.circle.badge.clock")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("Saved settings exist for this server.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Use Saved Settings") {
                        let url = serverUrl
                        applyProfile(profile)
                        serverUrl = url
                    }
                    .controlSize(.small)
                }
            }

            HStack {
                DisclosureGroup("URL Format Help") {
                    // Two aligned columns instead of a separator character.
                    Grid(alignment: .leading, horizontalSpacing: DesignTokens.Spacing.md,
                         verticalSpacing: DesignTokens.Spacing.xs) {
                        urlFormatExample("opc.tcp://localhost:4840", "Local server (default port)")
                        urlFormatExample("opc.tcp://192.168.1.100:4840", "Server by IP")
                        urlFormatExample("opc.tcp://[fe80::1%en0]:4840", "Server by IPv6 address")
                        urlFormatExample("opc.tcp://server.example.com:4840", "Server by hostname")
                        urlFormatExample("opc.tcp://server:4840/path", "Server with path")
                    }
                    .padding(.top, DesignTokens.Spacing.sm)
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                Spacer()

                Button {
                    showServerDiscovery = true
                } label: {
                    Label("Find Servers…", systemImage: "network")
                }
                .controlSize(.small)
                .help(Text("Find servers via a discovery server (LDS) or Bonjour"))
            }
        }
    }

    /// Port, expected server and security of a reverse connect. The server
    /// must be configured to dial opc.tcp://<this Mac>:<port>.
    private var reverseServerFields: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Text("This Mac listens on the port below until the server connects to it. Configure the server to connect to opc.tcp://<this Mac>:\(String(safeReversePort)).")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Grid(alignment: .leading, horizontalSpacing: DesignTokens.Spacing.md, verticalSpacing: DesignTokens.Spacing.sm) {
                GridRow {
                    Text("Listen on Port")
                        .gridColumnAlignment(.trailing)
                    TextField("Listen on Port", value: $reversePort, format: .number.grouping(.never))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                        .gridColumnAlignment(.leading)
                }
                GridRow {
                    Text("Expected Server URI")
                    TextField("Expected Server URI", text: $expectedServerUri,
                              prompt: Text(verbatim: "urn:plc1:OPCUA:Server"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .help(Text("ApplicationUri of the server that may connect. Other servers are rejected before any login is sent."))
                }
                GridRow {
                    Text("Wait up to")
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        TextField("Wait up to", value: $reverseTimeout, format: .number.grouping(.never))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 70)
                        Text("s")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(Text("Wait up to (seconds)"))
                }
                GridRow {
                    Text("Security")
                    Picker("Security", selection: $reverseSecurity) {
                        ForEach([OPCUAEndpoint.SecurityMode.none, .sign, .signAndEncrypt], id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            .font(.subheadline)

            if let reverseProblem {
                Label(reverseProblem, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if reverseSecurity != .none {
                Label("The server certificate must already be trusted (Connection › Certificates). The channel uses the security policy chosen in Settings.",
                      systemImage: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if expectedServerUri.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Label("Recommended: enter the server's ApplicationUri so that other servers are turned away. Without security the server can't prove its identity, so this only keeps out servers that were set up by mistake.",
                      systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// `description` is a LocalizedStringKey so the examples are localized.
    private func urlFormatExample(_ url: String, _ description: LocalizedStringKey) -> some View {
        GridRow {
            Text(verbatim: url)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
            Text(description)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    // Connection Status Section

    private var connectionStatusSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                stepIndicator

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                    Text(stepTitle)
                        .font(.subheadline)
                        .fontWeight(.medium)

                    Text(stepDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                if case .error = connectionStep {
                    Button(retryTitle) { retry() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else if connectionStep == .waitingForServer {
                    Button("Stop Waiting") { stopWaiting() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help(Text("Stop listening for the server"))
                }
            }

            if case .error = connectionStep, let diagnostics = failure?.diagnostics {
                DisclosureGroup("Details", isExpanded: $showDiagnostics) {
                    ScrollView {
                        Text(verbatim: diagnostics)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 140)
                }
                .font(.caption)
                .accessibilityHint(Text("Shows the log of the failed connection attempt"))
            }
        }
        .padding(DesignTokens.Spacing.md)
        .background(stepBackgroundColor.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
    }

    @ViewBuilder
    private var stepIndicator: some View {
        switch connectionStep {
        case .idle:
            EmptyView()
        case .validating, .discovering, .connecting, .waitingForServer:
            ProgressView()
                .controlSize(.small)
        case .connected:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
        case .error:
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
                .accessibilityHidden(true)
        }
    }

    private var stepTitle: String {
        switch connectionStep {
        case .idle: return ""
        case .validating: return String(localized: "Validating URL…")
        case .discovering: return String(localized: "Discovering Endpoints…")
        case .connecting: return String(localized: "Connecting…")
        case .waitingForServer: return String(localized: "Waiting for the server…")
        case .connected: return String(localized: "Connected")
        case .error(let title): return title
        }
    }

    private var stepDescription: String {
        switch connectionStep {
        case .idle: return ""
        case .validating: return String(localized: "Checking server URL format")
        case .discovering: return String(localized: "Fetching available endpoints from server")
        case .connecting: return String(localized: "Establishing secure connection")
        case .waitingForServer:
            return String(localized: "Listening on port \(String(safeReversePort)). The session starts when the server connects to this Mac.")
        case .connected: return String(localized: "Successfully connected to server")
        case .error: return failure?.fullDescription ?? ""
        }
    }

    private var stepBackgroundColor: Color {
        switch connectionStep {
        case .idle: return .clear
        case .validating, .discovering, .connecting, .waitingForServer: return .blue
        case .connected: return .green
        case .error: return .red
        }
    }

    /// Retry repeats the step that failed.
    private var retryTitle: LocalizedStringKey {
        retriesDiscovery ? "Discover Again" : "Retry Connect"
    }

    private var retriesDiscovery: Bool {
        failure?.stage == .discovery || failure?.stage == .weakerSecurity
    }

    private func retry() {
        if retriesDiscovery {
            startDiscovery()
        } else {
            startConnect(target: connectTarget ?? subject)
        }
    }

    // Endpoints Section

    private var endpointsSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            SectionHeader("Select Endpoint", icon: "shield.lefthalf.filled")

            VStack(spacing: DesignTokens.Spacing.sm) {
                ForEach(endpoints) { endpoint in
                    EndpointSelectionCard(
                        endpoint: endpoint,
                        isSelected: selectedEndpoint == endpoint,
                        onSelect: { selectedEndpoint = endpoint }
                    )
                }
            }
        }
    }

    // Authentication Section

    private var authenticationSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            SectionHeader("Authentication", icon: "person.badge.key")

            // displayName is already localized (String(localized:)). The
            // label is a separate text so it shows in every language; a
            // segmented picker drops its own label when space runs short.
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text("Method")
                    .accessibilityHidden(true)
                Picker("Method", selection: $authType) {
                    ForEach(OPCUAClientConfiguration.AuthenticationType.allCases, id: \.self) { type in
                        Label(type.displayName, systemImage: type.icon)
                            .tag(type)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            if let selectedEndpoint, !ConnectionViewModel.supports(selectedEndpoint, authType) {
                Label("The selected endpoint does not offer this login method.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if authType == .userPassword {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    HStack {
                        Image(systemName: "person")
                            .foregroundStyle(.secondary)
                            .frame(width: 20)
                            .accessibilityHidden(true)
                        TextField("Username", text: $username)
                            .textFieldStyle(.roundedBorder)
                    }

                    HStack {
                        Image(systemName: "key")
                            .foregroundStyle(.secondary)
                            .frame(width: 20)
                            .accessibilityHidden(true)
                        SecureField("Password", text: $password,
                                    prompt: matchingSecret == nil ? nil : Text("Saved password"))
                            .textFieldStyle(.roundedBorder)
                    }

                    if let secret = matchingSecret, password.isEmpty {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            Label(secret.source == .keychain
                                  ? "The password saved in the Keychain is used."
                                  : "The password of the current session is used.",
                                  systemImage: "key.viewfinder")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if secret.source == .keychain {
                                Button("Forget") { forgetStoredPassword() }
                                    .controlSize(.small)
                                    .help(Text("Delete the saved password from the Keychain"))
                            }
                        }
                    }

                    Toggle("Remember password in Keychain", isOn: $rememberPassword)
                        .font(.caption)
                        .help(Text("Saved only after the server accepted the login."))
                        .padding(.leading, 28)
                }
                .padding(.top, DesignTokens.Spacing.sm)
            } else if authType == .certificate {
                certificateAuthSection
            }
        }
    }

    // Read-only section

    private var readOnlySection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Toggle(isOn: Binding(get: { readOnly }, set: { value in
                readOnly = value
                readOnlyFromSavedProfile = false
            })) {
                Label("Read only (live plant)", systemImage: "lock.doc")
            }
            .help(Text("Saved for this server and applied before connecting"))
            .onChange(of: savedReadOnlyApplies) { _, applies in
                // Show the saved protection of the typed server, and take it
                // back once the URL names another server again.
                if applies {
                    if !readOnly {
                        readOnly = true
                        readOnlyFromSavedProfile = true
                    }
                } else if readOnlyFromSavedProfile {
                    readOnly = false
                    readOnlyFromSavedProfile = false
                }
            }
            Text("Blocks writing values, method calls, alarm acknowledgements, adding or deleting nodes and history updates on this connection. Reading, browsing, subscriptions and history reads keep working.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 28)
            if savedReadOnlyApplies && !readOnly {
                Label("The saved settings of this server keep it read only. Load them to change this.",
                      systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 28)
            }
        }
    }

    private func forgetStoredPassword() {
        let user = username
        let url = trimmedUrl
        let key = ConnectionProfile.normalizedURL(url)
        Task.detached(priority: .utility) {
            try? KeychainService.shared.deletePassword(for: key, username: user)
            try? KeychainService.shared.deletePassword(for: url, username: user)
        }
        if storedSecret?.source == .keychain { storedSecret = nil }
        rememberPassword = false
        saveProfiles(storedProfiles.map { profile in
            guard profile.key == key, profile.username == user else { return profile }
            var updated = profile
            updated.rememberPassword = false
            return updated
        })
    }

    // Certificate authentication section

    private var certificateAuthSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack {
                Image(systemName: "doc.badge.gearshape")
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                Text("Client Certificate (PEM/DER)")
                    .font(.caption)
                Spacer()
                Button {
                    if let path = pickFile(types: [.x509Certificate, .data]) { clientCertPath = path }
                } label: {
                    Label(clientCertPath.isEmpty ? "Browse…" : "Change…", systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(Text("Choose client certificate"))
            }
            if !clientCertPath.isEmpty {
                Text(clientCertPath)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            HStack {
                Image(systemName: "key.horizontal")
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                Text("Private Key (PEM/DER)")
                    .font(.caption)
                Spacer()
                Button {
                    if let path = pickFile(types: [.data]) { clientKeyPath = path }
                } label: {
                    Label(clientKeyPath.isEmpty ? "Browse…" : "Change…", systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(Text("Choose private key"))
            }
            if !clientKeyPath.isEmpty {
                Text(clientKeyPath)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if clientCertPath.isEmpty || clientKeyPath.isEmpty {
                Label("Both certificate and key are required for Sign / Sign & Encrypt.",
                      systemImage: "info.circle")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else {
                Label("Both files are remembered for this server after a successful connection.",
                      systemImage: "lock.shield.fill")
                    .font(.caption2)
                    .foregroundStyle(.green)
            }
        }
        .padding(DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .liquidGlassBackground(.card)
    }

    private func pickFile(types: [UTType]) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path(percentEncoded: false)
    }

    // Advanced Section

    private var advancedSection: some View {
        ExpandableSection("Advanced Settings", icon: "gearshape", isExpanded: $showAdvanced) {
            VStack(spacing: DesignTokens.Spacing.md) {
                HStack {
                    Text("Connect Timeout")
                    Spacer()
                    TextField("Connect Timeout", value: $connectTimeout, format: .number)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                    Text("ms")
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text("Session Timeout")
                    Spacer()
                    TextField("Session Timeout", value: $sessionTimeout, format: .number)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                    Text("ms")
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text("What the OPC UA stack logged for this connection")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Communication Log…") { showCommunicationLog = true }
                        .help(Text("Show the log of the secure channel and session, e.g. for a support request"))
                }
            }
            .font(.subheadline)
        }
    }

    // Footer

    private var parallelConnectionExplanation: Text {
        Text("Open as Additional Connection keeps \(subjectName) running. Replace This Connection ends it and connects here instead.")
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            if let existing = otherConnectionServingUrl, let pool, let navigationState {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Image(systemName: "rectangle.on.rectangle")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("Another open connection already uses this server.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Show Connection") {
                        // A connection added for this dialog and never used
                        // goes first; activating another one would orphan it.
                        pool.discardIfUnused(navigationState: navigationState)
                        pool.activate(existing.id, navigationState: navigationState)
                        dismiss()
                    }
                }
            } else if canAddParallelConnection {
                // Replace sits here rather than in the button row: four
                // buttons in one row don't fit the minimum width in German.
                // The explanation opens from the info button, so this row
                // stays one line high and the endpoint list keeps its room.
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Spacer(minLength: DesignTokens.Spacing.sm)
                    Button {
                        showParallelInfo.toggle()
                    } label: {
                        Image(systemName: "info.circle")
                    }
                    .buttonStyle(.borderless)
                    .help(parallelConnectionExplanation)
                    .accessibilityLabel(Text("About Additional Connections"))
                    .popover(isPresented: $showParallelInfo, arrowEdge: .top) {
                        parallelConnectionExplanation
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: 300, alignment: .leading)
                            .padding()
                    }
                    Button("Replace This Connection") { startConnect() }
                        .controlSize(.small)
                        .fixedSize()
                        .disabled(isBusy || isDisconnecting)
                        .help(Text("End the connection to \(subjectName) and connect here instead"))
                }
            } else if replacesReconnectingSession {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text("The connection to \(subjectName) is being restored. With the changed login or timeouts a new session starts, and the subscriptions are not kept.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if retriesLiveServer {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("The connection to \(subjectName) is being restored. Retry Now tries at once and keeps the subscriptions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                if subjectInUse {
                    Button {
                        disconnectSubject()
                    } label: {
                        Label("Disconnect", systemImage: "bolt.slash")
                    }
                    .buttonStyle(.bordered)
                    .disabled(runningConnects > 0 || isDisconnecting)
                }

                Spacer()

                Button(subject.isConnected ? "Close" : "Cancel") {
                    cancelAndDismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    primaryAction()
                } label: {
                    if isBusy {
                        HStack(spacing: DesignTokens.Spacing.xs) {
                            ProgressView()
                                .controlSize(.small)
                            Text(connectionStep == .waitingForServer ? "Waiting…" : "Connecting…")
                        }
                    } else {
                        Text(primaryActionTitle)
                    }
                }
                .buttonStyle(.borderedProminent)
                // Return must not tear down a live session by accident: with
                // the running server shown it closes the dialog instead, and
                // it never replaces a session that is being restored.
                .keyboardShortcut(showsLiveServer || replacesReconnectingSession ? nil : .defaultAction)
                // A connect waits until the dialog's own disconnect is done.
                .disabled(!canStart || isBusy || isDisconnecting)
                .help(primaryActionHelp)
            }
        }
        .padding(DesignTokens.Spacing.lg)
        .background {
            if showsLiveServer {
                Button("Close") { cancelAndDismiss() }
                    .keyboardShortcut(.defaultAction)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
    }

    private var isBusy: Bool {
        connectionStep == .connecting || connectionStep == .waitingForServer
    }

    private var primaryActionTitle: LocalizedStringKey {
        if canAddParallelConnection { return "Open as Additional Connection" }
        if retriesLiveServer { return "Retry Now" }
        if replacesReconnectingSession { return "Start New Session" }
        if connectMode == .reverse { return showsLiveServer ? "Reconnect" : "Wait for Server" }
        guard subject.isConnected else { return "Connect" }
        return showsLiveServer ? "Reconnect" : "Replace Connection"
    }

    private var primaryActionHelp: Text {
        if canAddParallelConnection { return Text("Keep the current connection and open a second one to this server") }
        if isDisconnecting { return Text("Disconnecting…") }
        if retriesLiveServer { return Text("Try to reconnect now; the subscriptions are kept") }
        if replacesReconnectingSession {
            return Text("End the automatic reconnect and connect with these settings; the subscriptions are not kept")
        }
        if showsLiveServer { return Text("Reconnect with these settings; the subscriptions are kept") }
        if connectMode == .reverse { return Text("Listen until the server connects to this Mac") }
        return Text("Connect to this server")
    }

    private func primaryAction() {
        if canAddParallelConnection {
            connectAsAdditionalServer()
        } else {
            startConnect()
        }
    }

    /// The same confirmation as the menus (subscriptions and recording end).
    /// The dialog awaits the disconnect, so a connect started next never
    /// tears down the same client in parallel, and the shown failure stays
    /// when the user cancels the confirmation.
    private func disconnectSubject() {
        guard let disconnecting = ConnectionActions.disconnect(subject, pool: pool,
                                                               navigationState: navigationState) else { return }
        connectionStep = .idle
        failure = nil
        isDisconnecting = true
        Task {
            await disconnecting.value
            isDisconnecting = false
        }
    }

    /// Certificate auth needs a client cert + key (and a non-None security mode,
    /// enforced by the C++ layer). Other auth methods have no extra requirement.
    private var canConnectWithSelectedAuth: Bool {
        if authType == .certificate {
            return !clientCertPath.isEmpty && !clientKeyPath.isEmpty
        }
        return true
    }

    // Validation

    private var validationIcon: String {
        if trimmedUrl.isEmpty { return "link" }
        return isValidUrl ? "checkmark.circle" : "xmark.circle"
    }

    private var validationColor: Color {
        if trimmedUrl.isEmpty { return .secondary }
        return isValidUrl ? .green : .red
    }

    private func validateUrl() {
        urlProblem = trimmedUrl.isEmpty ? nil : ConnectionURLValidator.problem(in: trimmedUrl)
    }

    // Discovery

    /// How a discovery ended, so a connect waiting for it never stops
    /// silently.
    private enum DiscoveryOutcome {
        case endpoint(OPCUAEndpoint)
        /// Failure shown in the dialog.
        case failed
        /// A newer discovery took over.
        case superseded
        /// Cancelled, or the URL changed meanwhile.
        case stale
    }

    private func startDiscovery() {
        // A running connect discovers itself; a second discovery (e.g. the
        // second click of a double-click) would supersede and abort it.
        guard connectMode == .direct, isValidUrl, runningConnects == 0 else { return }
        discoveryTask?.cancel()
        let url = trimmedUrl
        discoveryTask = Task { _ = await discover(url) }
    }

    /// GetEndpoints for the draft URL; results stay in the dialog. Selects
    /// the remembered endpoint, else the preferred one for the login method.
    private func discover(_ url: String) async -> DiscoveryOutcome {
        discoveryGeneration &+= 1
        let generation = discoveryGeneration
        connectionStep = .discovering
        failure = nil
        isDiscovering = true
        let result = await ConnectionViewModel.fetchEndpoints(at: url)
        // A newer discovery (or connect) took over: leave the state to it.
        guard generation == discoveryGeneration else { return .superseded }
        isDiscovering = false
        // Cancelled, or the user typed another URL meanwhile: stale results.
        guard !Task.isCancelled, url == trimmedUrl else {
            if connectionStep == .discovering { connectionStep = .idle }
            return .stale
        }
        switch result {
        case .success(let found):
            endpoints = found
            discoveredUrl = url
            endpointsFetchedAt = Date()
            let remembered = rememberedSecurity(for: url)
            selectedEndpoint = ConnectionViewModel.bestEndpoint(in: found, mode: remembered.mode,
                                                                policy: remembered.policy, auth: authType)
            guard let selectedEndpoint else {
                // Saved as secure, offered only weaker: explain and stop, also
                // for the unattended connect at launch. The endpoints stay
                // listed, and choosing one by hand asks before connecting.
                if let saved = remembered.mode,
                   ConnectionViewModel.offersOnlyWeakerSecurity(in: found, mode: saved, policy: remembered.policy,
                                                                auth: authType) {
                    fail(ConnectionFailure(stage: .weakerSecurity,
                                           message: ConnectionViewModel.onlyWeakerSecurityMessage(saved: saved)))
                    return .failed
                }
                fail(ConnectionFailure(stage: .discovery,
                                       message: String(localized: "The server offers no usable endpoint."), url: url))
                return .failed
            }
            connectionStep = .idle
            return .endpoint(selectedEndpoint)
        case .failure(let error):
            endpoints = []
            discoveredUrl = nil
            endpointsFetchedAt = nil
            selectedEndpoint = nil
            fail(error)
            return .failed
        }
    }

    /// Discovery on behalf of a connect. Every way out without an endpoint
    /// leaves a visible cause, except a cancelled connect.
    private func endpointForConnect(_ url: String) async -> OPCUAEndpoint? {
        for _ in 0..<2 {
            switch await discover(url) {
            case .endpoint(let endpoint):
                return endpoint
            case .failed:
                return nil
            case .stale:
                guard !Task.isCancelled else { return nil }
                fail(ConnectionFailure(stage: .discovery,
                                       message: String(localized: "The server URL changed while connecting. Connect again."),
                                       url: url))
                return nil
            case .superseded:
                guard !Task.isCancelled else { return nil }
            }
        }
        fail(ConnectionFailure(stage: .discovery,
                               message: String(localized: "Endpoint discovery was interrupted. Try again."), url: url))
        return nil
    }

    // Connect

    /// The dialog's settings right now; a connect works on this copy.
    private func currentDraft() -> ConnectionViewModel.ConnectionDraft {
        var draft = ConnectionViewModel.ConnectionDraft(
            url: trimmedUrl, authType: authType,
            username: authType == .userPassword ? username : "",
            rememberPassword: authType == .userPassword && rememberPassword,
            certificatePath: authType == .certificate ? clientCertPath : "",
            privateKeyPath: authType == .certificate ? clientKeyPath : "",
            connectTimeout: safeConnectTimeout, sessionTimeout: safeSessionTimeout,
            profileID: selectedProfileID)
        // A typed URL never lifts the read-only flag saved for that server.
        draft.readOnly = readOnly || savedReadOnlyApplies
        if connectMode == .reverse {
            draft.reverse = ConnectionViewModel.ReverseSettings(
                port: safeReversePort, expectedServerUri: expectedServerUri,
                timeoutSeconds: reverseTimeout, securityMode: reverseSecurity)
        }
        return draft
    }

    /// Start (or restart) the connect flow as a cancellable task. `draft` is
    /// the paused flow's copy when a certificate decision resumes it.
    private func startConnect(target: MainViewModel? = nil, draft: ConnectionViewModel.ConnectionDraft? = nil,
                              resolvedServerCert: Data? = nil) {
        connectAttempt?.cancel()
        discoveryTask?.cancel()
        let target = target ?? subject
        connectTarget = target
        let draft = draft ?? currentDraft()
        let typedPassword = password
        showDiagnostics = false
        // Counted before the task runs: a discovery requested in the same
        // event (the second click of a double-click) must already see it.
        runningConnects += 1
        connectAttempt = Task {
            defer { runningConnects -= 1 }
            await performConnect(target: target, draft: draft, typedPassword: typedPassword,
                                 resolvedServerCert: resolvedServerCert)
        }
    }

    /// Keeps the running connection and connects the draft server in a new
    /// one. The new connection stays in the background until it has
    /// connected (the visible one keeps showing); closing the dialog after a
    /// failure drops it.
    private func connectAsAdditionalServer() {
        guard let pool, let navigationState else { return }
        let connection = pool.addConnection(navigationState: navigationState, activate: false)
        addedTarget = connection.viewModel
        startConnect(target: connection.viewModel)
    }

    /// Cancel: stop the dialog's connect flow and abort a connect that is
    /// already in flight (`.connecting`, also a reverse wait), then close the
    /// sheet.
    private func cancelAndDismiss() {
        autoConnectTask?.cancel()
        autoConnectTask = nil
        connectAttempt?.cancel()
        connectAttempt = nil
        discoveryTask?.cancel()
        let target = connectTarget ?? subject
        if target.connectionState == .connecting {
            target.opcuaService.cancelReverseConnect()
            // The sheet's clean-up of an unused added connection runs before
            // this disconnect has finished; without the close it would stay
            // behind as an empty connection.
            let added = target === addedTarget ? target : nil
            let pool = pool
            let navigationState = navigationState
            Task {
                await target.disconnect()
                if let added, !added.hasEverConnected, let pool, let navigationState,
                   let connection = pool.connections.first(where: { $0.viewModel === added }),
                   connection.id != pool.activeID {
                    await pool.close(connection.id, navigationState: navigationState)
                }
            }
        }
        dismiss()
    }

    /// Stops a reverse connect that waits for the server; the dialog stays.
    private func stopWaiting() {
        connectAttempt?.cancel()
        connectAttempt = nil
        (connectTarget ?? subject).opcuaService.cancelReverseConnect()
        connectionStep = .idle
    }

    /// "Read only (live plant)" of the draft at `moment` of the connect.
    private func applyReadOnly(to target: MainViewModel, draft: ConnectionViewModel.ConnectionDraft,
                               moment: ConnectionViewModel.ReadOnlyMoment) {
        let value = ConnectionViewModel.readOnlyToApply(live: target.isReadOnly, draft: draft.readOnly, moment: moment)
        if target.isReadOnly != value { target.isReadOnly = value }
    }

    private func fail(_ error: ConnectionFailure) {
        failure = error
        connectionStep = .error(error.title)
        AccessibilityNotification.Announcement("\(error.title). \(error.message)").post()
    }

    /// Password for the connect: the typed one, else the remembered one of
    /// the same server and user.
    private func secret(typed: String, user: String, url: String) -> String {
        if !typed.isEmpty { return typed }
        if let storedSecret, storedSecret.username == user, sameServer(storedSecret.url, url) {
            return storedSecret.password
        }
        return ""
    }

    /// Core connect flow. The endpoint is the selected one or, without a
    /// discovery for this URL, discovered now: a typed URL never silently
    /// connects with Security None and Anonymous. `resolvedServerCert` is the
    /// DER the user just trusted, so the resumed connect verifies the SAME
    /// certificate. Every step after an await re-checks cancellation.
    private func performConnect(target: MainViewModel, draft: ConnectionViewModel.ConnectionDraft,
                                typedPassword: String, resolvedServerCert: Data?) async {
        var draft = draft
        let url = draft.url
        failure = nil
        let secret = secret(typed: typedPassword, user: draft.username, url: url)

        // 0) The automatic reconnect to this server runs: try at once and
        //    keep the subscriptions instead of building a new session. A
        //    server certificate the user just confirmed that its trust list
        //    lacks (renewed by the server) would fail there again: that
        //    connect reconnects with the new trust list below instead.
        let retriesReconnect = ConnectionViewModel.shouldRetryReconnect(
            isConnected: target.isConnected, waiting: target.isReconnecting || target.opcuaService.hasClient,
            liveUrl: target.serverUrl, liveReverse: target.opcuaService.reverseParameters,
            config: target.configuration, draft: draft, password: secret)
        let trustListPaths = target.configuration.trustListPaths
        let renewsTrust = ConnectionTrust.renewsTrust(retriesReconnect: retriesReconnect,
                                                      resolvedCertificate: resolvedServerCert) {
            ConnectionTrust.trustList(trustListPaths, admits: $0)
        }
        if retriesReconnect, !renewsTrust {
            await retryReconnect(target, draft: draft, password: secret)
            return
        }
        if draft.reverse != nil {
            await performReverseConnect(target: target, draft: draft, password: secret)
            return
        }

        if let problem = ConnectionURLValidator.problem(in: url) {
            fail(ConnectionFailure(stage: .connect, message: problem))
            return
        }

        // 1) Endpoint
        let endpoint: OPCUAEndpoint
        if discoveredUrl == url, let selectedEndpoint {
            endpoint = selectedEndpoint
        } else {
            guard let found = await endpointForConnect(url) else { return }
            endpoint = found
        }
        guard !Task.isCancelled else { return }

        // Less security than saved for this server (an endpoint chosen by
        // hand; discovery never picks one): ask first, Cancel is the default.
        if !draft.acceptsWeakerSecurity, let saved = rememberedSecurity(for: url, profileID: draft.profileID).mode,
           ConnectionViewModel.isWeakerSecurity(endpoint.securityMode, than: saved) {
            guard confirmWeakerSecurity(saved: saved, chosen: endpoint.securityMode,
                                        sendsPassword: draft.authType == .userPassword) else {
                connectionStep = .idle
                return
            }
            draft.acceptsWeakerSecurity = true
        }
        guard !Task.isCancelled else { return }
        connectionStep = .connecting

        // 2) Server certificate: trust on first use, warn on a change. It
        //    runs before the Reconnect shortcut, and endpoints taken over from
        //    a long-running session are discovered again first, so a
        //    certificate the server renewed meanwhile is never missed.
        var serverCertificate: Data?
        if endpoint.securityMode != .none {
            let der = await currentServerCertificate(for: url, endpoint: endpoint, confirmed: resolvedServerCert)
            guard !Task.isCancelled else { return }
            // FAIL CLOSED: a secure channel without a server certificate to
            // verify would fall back to AcceptAll in the C++ layer.
            guard let der else {
                fail(ConnectionFailure(stage: .certificate,
                                       message: String(localized: "Could not obtain the server certificate to verify trust"),
                                       url: url))
                return
            }
            let trust = await ConnectionTrust.decisionInBackground(forServer: url, presented: der)
            guard !Task.isCancelled else { return }
            switch trust {
            case .changed(let previous):
                askAboutCertificate(der, previous: previous, url: url, serverUri: endpoint.serverApplicationUri, draft: draft)
                return
            case .untrusted:
                // Pause and ask the user; the sheet resumes the connect.
                askAboutCertificate(der, previous: nil, url: url, serverUri: endpoint.serverApplicationUri, draft: draft)
                return
            case .trusted:
                serverCertificate = der
            }
        }

        // 3) Unchanged settings of the live session: reconnect and keep the
        //    subscriptions, but only while its trust list admits the
        //    certificate the server presents now.
        let sameLiveServer = ConnectionViewModel.isSameLiveServer(
            isConnected: target.isConnected, liveUrl: target.serverUrl,
            liveReverse: target.opcuaService.reverseParameters, draft: draft)
        let liveTrustAdmits = serverCertificate.map {
            ConnectionTrust.trustList(target.configuration.trustListPaths, admits: $0)
        } ?? true
        if sameLiveServer, liveTrustAdmits,
           ConnectionViewModel.isUnchangedLiveSession(config: target.configuration, isConnected: target.isConnected,
                                                      liveUrl: target.serverUrl, draft: draft,
                                                      mode: endpoint.securityMode, policy: endpoint.securityPolicyUri,
                                                      password: secret) {
            await reconnectKeepingSubscriptions(target, configuration: target.configuration, draft: draft,
                                                endpoint: endpoint, serverCertificate: serverCertificate, password: secret)
            return
        }

        var config = MainViewModel.defaultConfiguration()
        config.authType = draft.authType
        config.username = draft.authType == .userPassword ? draft.username : ""
        config.password = draft.authType == .userPassword ? secret : ""
        config.connectTimeout = draft.connectTimeout
        config.sessionTimeout = draft.sessionTimeout
        config.securityMode = endpoint.securityMode
        config.securityPolicy = endpoint.securityPolicyUri
        if let serverCertificate {
            config.trustListPaths = ConnectionTrust.trustListPaths(presenting: serverCertificate)
        }

        // 4) Channel certificate: the user's files for certificate login,
        //    else our own instance certificate. UserName over a None channel
        //    needs it too, so a token policy that encrypts the password works.
        guard await applyChannelCertificate(to: &config, draft: draft) else { return }

        warnAboutCleartextPassword(config: config, draft: draft)

        guard !Task.isCancelled else { return }
        target.configuration = config
        // Discovery results become the connection's only now.
        target.availableEndpoints = discoveredUrl == url ? endpoints : [endpoint]
        target.selectedEndpoint = endpoint

        // 5) Changed settings for the same server, or a renewed server
        //    certificate for the waiting reconnect: reconnect with them and
        //    keep the subscriptions.
        if sameLiveServer || renewsTrust {
            await reconnectKeepingSubscriptions(target, configuration: config, draft: draft, endpoint: endpoint,
                                                serverCertificate: serverCertificate, password: secret)
            return
        }

        target.serverUrl = url
        // The connect replaces any previous session: publishing starts unpaused.
        if target === viewModel { navigationState?.publishingPaused = false }
        target.connectionViewModel.postsConnectFailureToast = false
        applyReadOnly(to: target, draft: draft, moment: .changingSession)
        await target.connect()
        target.connectionViewModel.postsConnectFailureToast = true
        guard !Task.isCancelled else { return }

        if target.isConnected {
            await finishSuccess(target: target, draft: draft, mode: endpoint.securityMode,
                                policy: endpoint.securityPolicyUri, serverCertificate: serverCertificate, password: secret)
        } else {
            await handleConnectFailure(of: target, draft: draft, endpoint: endpoint, usedCertificate: serverCertificate)
        }
    }

    /// The user's certificate files for certificate login, else our own
    /// instance certificate where the channel or the password token needs
    /// one. False (with the failure shown) when a secure channel can't get
    /// a certificate, or when the flow was cancelled.
    private func applyChannelCertificate(to config: inout OPCUAClientConfiguration,
                                         draft: ConnectionViewModel.ConnectionDraft) async -> Bool {
        if draft.authType == .certificate {
            config.certificatePath = draft.certificatePath
            config.privateKeyPath = draft.privateKeyPath
            return true
        }
        guard config.securityMode != .none || draft.authType == .userPassword else { return true }
        let provisioning = await Task.detached(priority: .userInitiated) {
            CertificateTrustStore.provisionClientCertificate()
        }.value
        guard !Task.isCancelled else { return false }
        if provisioning.isUsable {
            config.certificatePath = CertificateTrustStore.ownCertPath
            config.privateKeyPath = CertificateTrustStore.ownKeyPath
        } else if config.securityMode != .none {
            var message = String(localized: "Client certificate could not be created")
            if case .failed(let reason) = provisioning { message = reason }
            fail(ConnectionFailure(stage: .certificate, message: message))
            return false
        }
        return true
    }

    /// Asks before connecting with a weaker security mode than the one saved
    /// for the server. Cancel is the first button, so Return cancels.
    private func confirmWeakerSecurity(saved: OPCUAEndpoint.SecurityMode, chosen: OPCUAEndpoint.SecurityMode,
                                       sendsPassword: Bool) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Connect with weaker security?")
        alert.informativeText = ConnectionViewModel.weakerSecurityWarning(saved: saved, chosen: chosen,
                                                                          sendsPassword: sendsPassword)
        alert.addButton(withTitle: String(localized: "Cancel"))
        let connect = alert.addButton(withTitle: String(localized: "Connect Anyway"))
        connect.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Be honest about an insecure channel: username/password over a None
    /// security policy may travel in cleartext on the wire.
    private func warnAboutCleartextPassword(config: OPCUAClientConfiguration, draft: ConnectionViewModel.ConnectionDraft) {
        if config.securityMode == .none && draft.authType == .userPassword {
            ToastManager.postWarning(String(localized: "toast.unencryptedChannel"),
                message: String(localized: "toast.unencryptedChannel.message"))
        }
    }

    /// Reconnects the live session with `configuration` and keeps its
    /// subscriptions, monitored items and event monitor.
    private func reconnectKeepingSubscriptions(_ target: MainViewModel, configuration: OPCUAClientConfiguration,
                                               draft: ConnectionViewModel.ConnectionDraft, endpoint: OPCUAEndpoint?,
                                               serverCertificate: Data?, password secret: String) async {
        target.connectionViewModel.postsConnectFailureToast = false
        applyReadOnly(to: target, draft: draft, moment: .changingSession)
        await target.reconnect(configuration: configuration)
        target.connectionViewModel.postsConnectFailureToast = true
        guard !Task.isCancelled else { return }
        if target.isConnected {
            await finishSuccess(target: target, draft: draft, mode: configuration.securityMode,
                                policy: configuration.securityPolicy, serverCertificate: serverCertificate, password: secret)
        } else if let endpoint {
            await handleConnectFailure(of: target, draft: draft, endpoint: endpoint, usedCertificate: serverCertificate)
        } else {
            fail(connectFailure(of: target, url: draft.reverse == nil ? draft.url : nil))
        }
    }

    /// Connect while the automatic reconnect to the same server runs: it
    /// only skips the wait, then the dialog follows the attempt.
    private func retryReconnect(_ target: MainViewModel, draft: ConnectionViewModel.ConnectionDraft,
                                password secret: String) async {
        connectionStep = .connecting
        applyReadOnly(to: target, draft: draft, moment: .changingSession)
        target.retryReconnectNow()
        var waitMs = Int(target.configuration.connectTimeout)
        // A reverse connection waits for the server to dial in again.
        // The clamped value: the raw field may hold any number.
        if let reverse = draft.reverse {
            waitMs = max(waitMs, Int(reverse.parameters.timeout.components.seconds) * 1000)
        }
        let deadline = ContinuousClock.now + .milliseconds(waitMs) + .seconds(3)
        while !target.isConnected, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
            // Stopped again on a permanent error: waiting longer won't help.
            if target.isReconnectStopped { break }
        }
        guard !Task.isCancelled else { return }
        if target.isConnected {
            await finishSuccess(target: target, draft: draft, mode: target.configuration.securityMode,
                                policy: target.configuration.securityPolicy, serverCertificate: nil, password: secret)
        } else {
            let message = target.lastReconnectError
                ?? String(localized: "The server is still unreachable. The automatic reconnect keeps trying and keeps the subscriptions.")
            let failure = ConnectionFailure(stage: .connect, message: message, url: draft.reverse == nil ? draft.url : nil)
            if draft.reverse == nil, await askAboutRenewedCertificate(of: target, draft: draft, failure: failure) { return }
            guard !Task.isCancelled else { return }
            fail(failure)
        }
    }

    /// The reconnect of a secure connection failed on a certificate check:
    /// the server may present a certificate that the session's trust list
    /// lacks (renewed meanwhile). Retrying would fail the same way, so the
    /// trust or change prompt for the certificate it presents now is shown;
    /// confirming it reconnects with a new trust list and keeps the
    /// subscriptions. True when the flow continues that way.
    private func askAboutRenewedCertificate(of target: MainViewModel, draft: ConnectionViewModel.ConnectionDraft,
                                            failure: ConnectionFailure) async -> Bool {
        let config = target.configuration
        guard ConnectionTrust.checksRenewedCertificate(mode: config.securityMode, status: failure.status),
              let fresh = await serverCertificateViaDiscovery(for: draft.url, mode: config.securityMode,
                                                              policy: config.securityPolicy),
              !Task.isCancelled,
              !ConnectionTrust.trustList(config.trustListPaths, admits: fresh) else { return false }
        let serverUri = target.selectedEndpoint?.serverApplicationUri
        let trust = await ConnectionTrust.decisionInBackground(forServer: draft.url, presented: fresh)
        guard !Task.isCancelled else { return false }
        switch trust {
        case .changed(let previous):
            askAboutCertificate(fresh, previous: previous, url: draft.url, serverUri: serverUri, draft: draft)
        case .untrusted:
            askAboutCertificate(fresh, previous: nil, url: draft.url, serverUri: serverUri, draft: draft)
        case .trusted:
            // Trusted meanwhile (pinned, or issued by a trusted authority):
            // reconnect with a trust list that holds it.
            startConnect(target: target, draft: draft, resolvedServerCert: fresh)
        }
        return true
    }

    /// Reverse connect: listen until the expected server dials in. A secure
    /// channel is checked against every trusted certificate (the server's
    /// own is not known in advance), so it needs one trusted before.
    private func performReverseConnect(target: MainViewModel, draft: ConnectionViewModel.ConnectionDraft,
                                       password secret: String) async {
        guard let reverse = draft.reverse else { return }
        if let problem = ConnectionViewModel.reverseProblem(port: Int(reverse.port),
                                                            expectedServerUri: reverse.expectedServerUri,
                                                            authType: draft.authType, securityMode: reverse.securityMode) {
            fail(ConnectionFailure(stage: .connect, message: problem))
            return
        }

        var config = MainViewModel.defaultConfiguration()
        config.authType = draft.authType
        config.username = draft.authType == .userPassword ? draft.username : ""
        config.password = draft.authType == .userPassword ? secret : ""
        config.connectTimeout = draft.connectTimeout
        config.sessionTimeout = draft.sessionTimeout
        config.securityMode = reverse.securityMode
        config.securityPolicy = Self.reversePolicyUri(for: reverse.securityMode)
        if reverse.securityMode != .none {
            // FAIL CLOSED: an empty trust list would accept any certificate.
            let trusted = ConnectionTrust.reverseTrustListPaths()
            guard !trusted.isEmpty else {
                fail(ConnectionFailure(stage: .certificate,
                                       message: String(localized: "No server certificate is trusted yet. Connect to the server directly once and trust its certificate, or import it under Connection › Certificates.")))
                return
            }
            config.trustListPaths = trusted
        }
        guard await applyChannelCertificate(to: &config, draft: draft) else { return }
        warnAboutCleartextPassword(config: config, draft: draft)
        guard !Task.isCancelled else { return }

        target.configuration = config
        connectionStep = .waitingForServer
        // The same listener as the live session: listen again, keep the
        // subscriptions.
        if ConnectionViewModel.isSameLiveServer(isConnected: target.isConnected, liveUrl: target.serverUrl,
                                                liveReverse: target.opcuaService.reverseParameters, draft: draft) {
            await reconnectKeepingSubscriptions(target, configuration: config, draft: draft, endpoint: nil,
                                                serverCertificate: nil, password: secret)
            return
        }

        target.availableEndpoints = []
        target.selectedEndpoint = nil
        if target === viewModel { navigationState?.publishingPaused = false }
        target.connectionViewModel.postsConnectFailureToast = false
        applyReadOnly(to: target, draft: draft, moment: .changingSession)
        await target.connectReverse(reverse.parameters)
        target.connectionViewModel.postsConnectFailureToast = true
        guard !Task.isCancelled else { return }
        if target.isConnected {
            await finishSuccess(target: target, draft: draft, mode: config.securityMode, policy: config.securityPolicy,
                                serverCertificate: nil, password: secret)
        } else {
            fail(connectFailure(of: target, url: nil))
        }
    }

    /// Policy of a reverse channel: the Settings' preferred one, Basic256Sha256
    /// when that is None but the channel is secure.
    private static func reversePolicyUri(for mode: OPCUAEndpoint.SecurityMode) -> String {
        let base = "http://opcfoundation.org/UA/SecurityPolicy#"
        guard mode != .none else { return base + "None" }
        let preferred = AppSettings.securityPolicyUri(for: AppSettings.preferredSecurityPolicy)
        guard let preferred, preferred != base + "None" else { return base + "Basic256Sha256" }
        return preferred
    }

    /// The certificate to verify for a secure connect: the one the user just
    /// confirmed, else a freshly discovered one unless the endpoints were
    /// discovered moments ago, else the one the endpoint carries.
    private func currentServerCertificate(for url: String, endpoint: OPCUAEndpoint, confirmed: Data?) async -> Data? {
        if let confirmed { return confirmed }
        let fetchedAt = discoveredUrl == url ? endpointsFetchedAt : nil
        if ConnectionTrust.needsFreshServerCertificate(securityMode: endpoint.securityMode, confirmedCertificate: nil,
                                                       endpointsFetchedAt: fetchedAt) {
            if let fresh = await serverCertificateViaDiscovery(for: url, endpoint: endpoint) { return fresh }
            // Unreachable for GetEndpoints: the connect fails anyway, and a
            // changed certificate is looked at again after that failure.
            return endpoint.serverCertificate
        }
        if let known = endpoint.serverCertificate { return known }
        return await serverCertificateViaDiscovery(for: url, endpoint: endpoint)
    }

    /// A failed secure connect may hide a certificate the server renewed:
    /// discover again and start the trust or change flow when it differs from
    /// the one just used, else show the failure.
    private func handleConnectFailure(of target: MainViewModel, draft: ConnectionViewModel.ConnectionDraft,
                                      endpoint: OPCUAEndpoint, usedCertificate: Data?) async {
        var failure = connectFailure(of: target, url: draft.url)
        // A pinned certificate of a certificate authority this Mac does not
        // know fails the chain check: say which CA to import.
        if let usedCertificate, ConnectionTrust.mayBeMissingAuthority(failure.status) {
            failure.authorityHint = await Task.detached(priority: .userInitiated) {
                ConnectionTrust.missingAuthorityHint(for: usedCertificate)
            }.value
        }
        if endpoint.securityMode != .none, ConnectionTrust.mayBeChangedServerCertificate(failure.status),
           let fresh = await serverCertificateViaDiscovery(for: draft.url, endpoint: endpoint),
           !Task.isCancelled, fresh != usedCertificate {
            let trust = await ConnectionTrust.decisionInBackground(forServer: draft.url, presented: fresh)
            guard !Task.isCancelled else { return }
            switch trust {
            case .changed(let previous):
                askAboutCertificate(fresh, previous: previous, url: draft.url, serverUri: endpoint.serverApplicationUri,
                                    draft: draft)
                return
            case .untrusted:
                askAboutCertificate(fresh, previous: nil, url: draft.url, serverUri: endpoint.serverApplicationUri,
                                    draft: draft)
                return
            case .trusted:
                break
            }
        }
        guard !Task.isCancelled else { return }
        fail(failure)
    }

    /// Pauses the connect for a certificate decision; the sheet resumes it
    /// with the same draft.
    private func askAboutCertificate(_ der: Data, previous: Data?, url: String, serverUri: String?,
                                     draft: ConnectionViewModel.ConnectionDraft) {
        pendingTrustUrl = url
        pendingTrustServerUri = serverUri
        pausedDraft = draft
        if let previous {
            pendingChange = CertificateChange(previous: CertificateTrustStore.info(for: previous),
                                              presented: CertificateTrustStore.info(for: der))
        } else {
            pendingTrust = CertificateTrustStore.info(for: der)
        }
        connectionStep = .idle
    }

    /// The failure of the last connect of `target` with the status and the
    /// stack's log the service reported (no parsing of the text).
    private func connectFailure(of target: MainViewModel, url: String?) -> ConnectionFailure {
        let connection = target.connectionViewModel
        if let text = connection.lastConnectFailure {
            return ConnectionFailure(stage: .connect, message: text, status: connection.lastConnectFailureStatus?.code,
                                     url: url, diagnostics: connection.lastConnectFailureDiagnostics)
        }
        let text: String
        if case .error(let message) = target.connectionState {
            text = message
        } else if let reconnectError = target.lastReconnectError {
            text = reconnectError
        } else {
            text = String(localized: "Connection failed")
        }
        return ConnectionFailure(stage: .connect, message: text, url: url)
    }

    /// The user closed a certificate prompt without trusting: an expired or
    /// not yet valid certificate gets the explanation of what helps.
    private func certificateRejection(_ info: CertificateDisplayInfo, fallback: String) -> ConnectionFailure {
        let message = ConnectionTrust.timeInvalidExplanation(info.timeValidity()) ?? fallback
        return ConnectionFailure(stage: .certificate, message: message)
    }

    /// After the server accepted the session: remember the profile, the
    /// password (only if asked) and the certificate files, then close. Uses
    /// the draft of the connect, not fields edited meanwhile.
    private func finishSuccess(target: MainViewModel, draft: ConnectionViewModel.ConnectionDraft,
                               mode: OPCUAEndpoint.SecurityMode, policy: String,
                               serverCertificate: Data?, password secret: String) async {
        // A reverse connection is remembered under the URL the server reported.
        let url = draft.reverse == nil ? draft.url : target.serverUrl
        applyReadOnly(to: target, draft: draft, moment: .connected)
        connectionStep = .connected
        AccessibilityNotification.Announcement(String(localized: "Connected")).post()
        if let serverCertificate { CertificateTrustStore.rememberServer(url, for: serverCertificate) }

        let reverseUri = draft.reverse?.expectedServerUri.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = ConnectionProfile(
            url: url, serverName: target.serverInfo?.applicationName, lastConnected: Date(),
            securityMode: mode, securityPolicyUri: policy,
            authType: draft.authType, username: draft.authType == .userPassword ? draft.username : nil,
            rememberPassword: draft.rememberPassword,
            connectTimeout: draft.connectTimeout, sessionTimeout: draft.sessionTimeout,
            readOnly: draft.readOnly, reversePort: draft.reverse?.port,
            reverseServerUri: reverseUri.flatMap { $0.isEmpty ? nil : $0 },
            reverseTimeout: draft.reverse.map { Int($0.parameters.timeout.components.seconds) })
        let updated = ConnectionProfileStore.recording(profile, replacing: draft.profileID, in: storedProfiles)
        saveProfiles(updated)
        selectedProfileID = updated.first?.id
        // The flag is now part of the loaded profile, no longer borrowed.
        readOnlyFromSavedProfile = false

        let user = draft.username
        let key = ConnectionProfile.normalizedURL(url)
        switch ConnectionViewModel.credentialAction(authType: draft.authType, user: user, remember: draft.rememberPassword,
                                                    secret: secret, succeeded: true) {
        case .save:
            Task.detached(priority: .utility) {
                try? KeychainService.shared.savePassword(secret, for: key, username: user)
            }
        case .delete:
            Task.detached(priority: .utility) {
                try? KeychainService.shared.deletePassword(for: key, username: user)
                try? KeychainService.shared.deletePassword(for: url, username: user)
            }
        case .none:
            break
        }
        if draft.authType == .certificate {
            let files = [(draft.certificatePath, ConnectionProfile.certificateAccount(.certificate, url: url)),
                         (draft.privateKeyPath, ConnectionProfile.certificateAccount(.privateKey, url: url))]
            Task.detached(priority: .utility) {
                for (path, account) in files where !path.isEmpty {
                    try? KeychainService.shared.saveCertificatePath(path, for: account)
                }
            }
        }

        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled else { return }
        dismiss()
    }

    /// The server certificate of the chosen endpoint, fetched now. The
    /// dialog's selection is left alone.
    private func serverCertificateViaDiscovery(for url: String, endpoint: OPCUAEndpoint) async -> Data? {
        await serverCertificateViaDiscovery(for: url, mode: endpoint.securityMode, policy: endpoint.securityPolicyUri)
    }

    private func serverCertificateViaDiscovery(for url: String, mode: OPCUAEndpoint.SecurityMode,
                                               policy: String) async -> Data? {
        guard case .success(let found) = await ConnectionViewModel.fetchEndpoints(at: url) else { return nil }
        // Only an exact mode+policy match may be shown in the trust prompt —
        // a certificate from a different endpoint would mislead the user.
        return found.first {
            $0.securityMode == mode && $0.securityPolicyUri == policy && $0.serverCertificate != nil
        }?.serverCertificate
    }

    /// User trusted the presented certificate: pin it for this server and
    /// resume connecting with the SAME DER (no re-discovery, no TOCTOU).
    private func trustAndContinue(_ info: CertificateDisplayInfo) {
        pendingTrust = nil
        pinAndContinue(info.der)
    }

    /// User confirmed the changed certificate twice: pin the new one, drop
    /// the old pin, resume. The old certificate stays trusted while another
    /// server (another port of the device) may still use it: when it is
    /// recorded for another server, or not recorded for this one at all.
    private func replaceAndContinue(_ change: CertificateChange) {
        pendingChange = nil
        // Decided before the pin, which records the new certificate for this server.
        let removeOld = CertificateTrustStore.removesReplacedCertificate(change.previous.der,
                                                                         forServer: pendingTrustUrl)
        if pinAndContinue(change.presented.der), removeOld {
            CertificateTrustStore.untrust(change.previous.der)
        }
    }

    /// Certificates outside their validity period are never pinned: the
    /// C++ verifier rejects them without an override, so the pin would only
    /// keep failing.
    @discardableResult
    private func pinAndContinue(_ der: Data) -> Bool {
        switch CertificateTrustStore.pin(der, forServer: pendingTrustUrl) {
        case .trusted:
            startConnect(target: connectTarget ?? subject, draft: pausedDraft, resolvedServerCert: der)
            pausedDraft = nil
            return true
        case .timeInvalid(let validity):
            pausedDraft = nil
            fail(ConnectionFailure(stage: .certificate,
                                   message: ConnectionTrust.timeInvalidExplanation(validity)
                                       ?? String(localized: "Could not persist the trusted certificate")))
            return false
        case .writeFailed(let message):
            pausedDraft = nil
            // Surface it instead of silently looping the trust prompt.
            ToastManager.postError(String(localized: "toast.trustFailed"),
                message: String(localized: "toast.trustFailed.message"))
            fail(ConnectionFailure(stage: .certificate,
                                   message: String(localized: "Could not persist the trusted certificate") + " (\(message))"))
            return false
        }
    }
}

// Recent Server Card

struct RecentServerCard: View {
    let profile: ConnectionProfile
    let isSelected: Bool
    let onSelect: () -> Void
    let onConnect: () -> Void
    let onRemove: () -> Void
    let onRename: () -> Void
    let onDuplicate: () -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                HStack {
                    Image(systemName: "server.rack")
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    if profile.authType == .userPassword {
                        Image(systemName: "person.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if let mode = profile.securityMode, mode != .none {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if profile.isReverse {
                        Image(systemName: "arrow.down.left.circle")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if profile.readOnly {
                        Image(systemName: "lock.doc")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    Spacer(minLength: 16)
                }

                Text(profile.displayName)
                    .font(.caption)
                    .fontWeight(.medium)
                    .lineLimit(1)

                Text(profile.reversePort.map { String(localized: "Reverse, port \(String($0))") } ?? profile.hostLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if profile.lastConnected > .distantPast {
                    TimelineView(.everyMinute) { _ in
                        Text(verbatim: profile.lastConnectedLabel(locale: locale))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(DesignTokens.Spacing.sm)
            .frame(width: 150, height: 90, alignment: .topLeading)
            .background {
                if isSelected {
                    Color.accentColor.opacity(0.1)
                } else {
                    AnyView(Rectangle().fill(GlassLayer.card.material))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                    .strokeBorder(isSelected ? Color.accentColor : Color.secondary.opacity(0.2), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
        }
        .buttonStyle(.plain)
        // Double-click connects right away.
        .simultaneousGesture(TapGesture(count: 2).onEnded(onConnect))
        .accessibilityLabel(Text(accessibilityText))
        .accessibilityHint(Text("Loads the saved settings and discovers the endpoints"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: Text("Connect"), onConnect)
        .accessibilityAction(named: Text("Rename"), onRename)
        .accessibilityAction(named: Text("Remove from Recent Servers"), onRemove)
        .help(Text(verbatim: profile.url))
        .contextMenu {
            Button("Connect", action: onConnect)
            Button("Rename…", action: onRename)
            Button("Duplicate", action: onDuplicate)
            Divider()
            Button("Remove from Recent Servers", role: .destructive, action: onRemove)
        }
        // Outside the card's button, so it is a separate control for the
        // keyboard and VoiceOver instead of a button nested in a button.
        .overlay(alignment: .topTrailing) {
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
                    .padding(6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Remove \(profile.displayName) from Recent Servers"))
            .help(Text("Remove from Recent Servers"))
        }
    }

    private var accessibilityText: String {
        var parts = [profile.displayName,
                     profile.reversePort.map { String(localized: "Reverse, port \(String($0))") } ?? profile.hostLabel]
        if let mode = profile.securityMode { parts.append(mode.displayName) }
        if profile.readOnly { parts.append(String(localized: "Read only")) }
        if let auth = profile.authType {
            if auth == .userPassword, let user = profile.username, !user.isEmpty {
                parts.append(String(localized: "User \(user)"))
            } else {
                parts.append(auth.displayName)
            }
        }
        return parts.joined(separator: ", ")
    }
}

// Endpoint Selection Card

struct EndpointSelectionCard: View {
    let endpoint: OPCUAEndpoint
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: DesignTokens.Spacing.md) {
                Image(systemName: securityIcon)
                    .font(.title2)
                    .foregroundStyle(securityColor)
                    .frame(width: 32)

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        Text(endpoint.securityMode.displayName)
                            .font(.subheadline)
                            .fontWeight(.medium)
                        // Not only colour and icon: say it in words.
                        if endpoint.securityMode == .none {
                            Text("Not encrypted")
                                .font(.caption2)
                                .foregroundStyle(Color.securityNone)
                        }
                    }

                    Text(endpoint.securityPolicyName)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: DesignTokens.Spacing.sm) {
                        if endpoint.supportsAnonymous {
                            Label("Anonymous", systemImage: "person.fill.questionmark")
                        }
                        if endpoint.supportsUserPassword {
                            Label("Password", systemImage: "key.fill")
                        }
                        if endpoint.supportsCertificate {
                            Label("Certificate", systemImage: "doc.badge.plus")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(DesignTokens.Spacing.md)
            .background {
                if isSelected {
                    Color.accentColor.opacity(0.1)
                } else {
                    AnyView(Rectangle().fill(GlassLayer.card.material))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                    .strokeBorder(isSelected ? Color.accentColor : Color.secondary.opacity(0.2), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(accessibilityText))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// "Sign & Encrypt, Basic256Sha256, Anonymous, Password".
    private var accessibilityText: String {
        var parts = [endpoint.securityMode.displayName, endpoint.securityPolicyName]
        if endpoint.securityMode == .none { parts.append(String(localized: "Not encrypted")) }
        if endpoint.supportsAnonymous { parts.append(String(localized: "Anonymous")) }
        if endpoint.supportsUserPassword { parts.append(String(localized: "Password")) }
        if endpoint.supportsCertificate { parts.append(String(localized: "Certificate")) }
        return parts.joined(separator: ", ")
    }

    private var securityIcon: String {
        switch endpoint.securityMode {
        case .none: return "lock.open"
        case .sign: return "signature"
        case .signAndEncrypt: return "lock.shield"
        default: return "questionmark.circle"
        }
    }

    private var securityColor: Color {
        switch endpoint.securityMode {
        case .none: return .securityNone
        case .sign: return .securitySign
        case .signAndEncrypt: return .securitySignEncrypt
        default: return .secondary
        }
    }
}

// Auth Type Extension

extension OPCUAClientConfiguration.AuthenticationType {
    var icon: String {
        switch self {
        case .anonymous: return "person.fill.questionmark"
        case .userPassword: return "key.fill"
        case .certificate: return "doc.badge.plus"
        }
    }
}

#Preview {
    ImprovedConnectionView()
        .environment(MainViewModel())
        .environment(NavigationState())
        .environment(ConnectionPool())
}
