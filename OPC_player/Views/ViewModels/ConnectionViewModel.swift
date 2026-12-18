//
//  ConnectionViewModel.swift
//  OPC_player
//
//  Handles OPC UA connection lifecycle
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Combine

@MainActor
final class ConnectionViewModel {
    unowned let main: MainViewModel

    init(main: MainViewModel) {
        self.main = main
    }

    func discoverEndpoints() async {
        guard !main.serverUrl.isEmpty else {
            main.presentError(String(localized: "Please enter a server URL"))
            return
        }

        // Drop the previous server's endpoints first: on failure the dialog must
        // not keep offering (and connecting with) another server's endpoints.
        // `main.selectedEndpoint` is left alone; it describes the live session
        // and is set by the connection dialog on connect.
        main.availableEndpoints = []
        let url = main.serverUrl
        main.isLoading = true
        do {
            main.availableEndpoints = try await OPCUAService.discoverEndpoints(at: url)
        } catch {
            // An alert on the main window would sit behind an open connection
            // sheet and pop up after it closed, long after it mattered.
            if !Self.isConnectionSheetOpen {
                main.presentError(Self.messageWithLocalNetworkHint(error.localizedDescription, url: url))
            }
        }
        main.isLoading = false
    }

    /// The cause without the "Connection failed:" / "Discovery failed:"
    /// prefix; the dialog shows the step as its own title.
    static func innerMessage(_ error: any Error) -> String {
        switch error as? OPCUAError {
        case .connectionFailed(let message)?, .discoveryFailed(let message)?: return message
        default: return error.localizedDescription
        }
    }

    /// The connection dialog shows its errors inline.
    private static var isConnectionSheetOpen: Bool {
        guard let navigation = NavigationState.latest else { return false }
        return navigation.showConnectionSheet || navigation.showDiscoverServers
    }

    /// GetEndpoints for the connection dialog: nothing of the view model is
    /// touched, so a discovery for another server never changes the running
    /// connection. Failures carry the explained status for inline display.
    static func fetchEndpoints(at url: String) async -> Result<[OPCUAEndpoint], ConnectionFailure> {
        do {
            let endpoints = try await OPCUAService.discoverEndpoints(at: url)
            guard !endpoints.isEmpty else {
                return .failure(ConnectionFailure(stage: .discovery,
                    message: String(localized: "The server returned no endpoints."), url: url))
            }
            return .success(endpoints)
        } catch {
            return .failure(ConnectionFailure(stage: .discovery, message: Self.innerMessage(error), url: url))
        }
    }

    /// Endpoint for a connect: the remembered mode and policy if the server
    /// still offers them, else the preferred endpoint among those that accept
    /// `auth`. Never falls back to None while a secure endpoint fits: on equal
    /// security levels Sign & Encrypt beats Sign beats None. nil when the
    /// server offers only modes weaker than the remembered one
    /// (`offersOnlyWeakerSecurity`).
    static func bestEndpoint(in endpoints: [OPCUAEndpoint],
                             mode: OPCUAEndpoint.SecurityMode?, policy: String?,
                             auth: OPCUAClientConfiguration.AuthenticationType) -> OPCUAEndpoint? {
        let choices = endpoints.map(EndpointChoice.init(_:))
        return EndpointChoice.pick(in: choices, mode: mode, policy: policy, auth: auth).map { endpoints[$0] }
    }

    /// The server still has endpoints for `auth`, but all of them use a
    /// weaker security mode than the remembered one, so `bestEndpoint`
    /// picks none of them.
    static func offersOnlyWeakerSecurity(in endpoints: [OPCUAEndpoint],
                                         mode: OPCUAEndpoint.SecurityMode?, policy: String?,
                                         auth: OPCUAClientConfiguration.AuthenticationType) -> Bool {
        EndpointChoice.offersOnlyWeaker(in: endpoints.map(EndpointChoice.init(_:)), mode: mode, policy: policy, auth: auth)
    }

    /// `mode` protects less than the `remembered` one (None below Sign
    /// below Sign & Encrypt). A server that used to be secure and now
    /// offers less may be another device answering at its address, so such
    /// an endpoint is never chosen without asking.
    static func isWeakerSecurity(_ mode: OPCUAEndpoint.SecurityMode, than remembered: OPCUAEndpoint.SecurityMode?) -> Bool {
        guard let remembered, mode != .invalid else { return false }
        return mode.securityRank < remembered.securityRank
    }

    /// Why discovery selected no endpoint although the server answered.
    static func onlyWeakerSecurityMessage(saved: OPCUAEndpoint.SecurityMode) -> String {
        String(localized: "This server was saved with the security mode \(saved.displayName), but it now offers only weaker security for this login. If nobody changed the server's configuration, another device may be answering in its place.")
    }

    /// Text of the question before a connect with less security than saved.
    static func weakerSecurityWarning(saved: OPCUAEndpoint.SecurityMode, chosen: OPCUAEndpoint.SecurityMode,
                                      sendsPassword: Bool) -> String {
        var text = String(localized: "This server was saved with the security mode \(saved.displayName), but the selected endpoint uses \(chosen.displayName). If nobody changed the server's configuration, another device may be answering in its place.")
        if sendsPassword {
            text += "\n\n" + String(localized: "Your user name and password would be sent over this connection.")
        }
        return text
    }

    /// The facts `bestEndpoint` decides on, so the choice is testable
    /// without a server.
    struct EndpointChoice: Equatable {
        var mode: OPCUAEndpoint.SecurityMode
        var policy: String
        var level: UInt8
        var anonymous = true
        var password = true
        var certificate = true

        init(mode: OPCUAEndpoint.SecurityMode, policy: String, level: UInt8,
             anonymous: Bool = true, password: Bool = true, certificate: Bool = true) {
            self.mode = mode
            self.policy = policy
            self.level = level
            self.anonymous = anonymous
            self.password = password
            self.certificate = certificate
        }

        init(_ endpoint: OPCUAEndpoint) {
            self.init(mode: endpoint.securityMode, policy: endpoint.securityPolicyUri, level: endpoint.securityLevel,
                      anonymous: endpoint.supportsAnonymous, password: endpoint.supportsUserPassword,
                      certificate: endpoint.supportsCertificate)
        }

        func accepts(_ auth: OPCUAClientConfiguration.AuthenticationType) -> Bool {
            switch auth {
            case .anonymous: return anonymous
            case .userPassword: return password
            case .certificate: return certificate
            }
        }

        /// `pick` finds nothing only because every endpoint is weaker than
        /// the remembered mode.
        static func offersOnlyWeaker(in choices: [EndpointChoice], mode: OPCUAEndpoint.SecurityMode?, policy: String?,
                                     auth: OPCUAClientConfiguration.AuthenticationType,
                                     preferredPolicy: String? = AppSettings.securityPolicyUri(for: AppSettings.preferredSecurityPolicy)) -> Bool {
            guard mode != nil else { return false }
            return pick(in: choices, mode: mode, policy: policy, auth: auth, preferredPolicy: preferredPolicy) == nil
                && pick(in: choices, mode: nil, policy: nil, auth: auth, preferredPolicy: preferredPolicy) != nil
        }

        /// Index of the endpoint to use; nil for an empty list, and nil
        /// when a mode was remembered and every candidate is weaker than it.
        static func pick(in choices: [EndpointChoice], mode: OPCUAEndpoint.SecurityMode?, policy: String?,
                         auth: OPCUAClientConfiguration.AuthenticationType,
                         preferredPolicy: String? = AppSettings.securityPolicyUri(for: AppSettings.preferredSecurityPolicy)) -> Int? {
            let valid = choices.indices.filter { choices[$0].mode != .invalid }
            let accepting = valid.filter { choices[$0].accepts(auth) }
            var candidates = accepting.isEmpty ? valid : accepting
            if let mode, let policy,
               let remembered = candidates.first(where: { choices[$0].mode == mode && choices[$0].policy == policy }) {
                return remembered
            }
            // Never below the remembered mode: the dialog explains a server
            // that suddenly offers less instead of connecting with it.
            if let mode {
                candidates = candidates.filter { !ConnectionViewModel.isWeakerSecurity(choices[$0].mode, than: mode) }
                guard !candidates.isEmpty else { return nil }
            }
            // X.509 user tokens need an encrypted channel.
            if auth == .certificate {
                let secure = candidates.filter { choices[$0].mode != .none }
                if !secure.isEmpty { candidates = secure }
            }
            // Equal levels (many servers report 0 everywhere) are decided by
            // the mode, so None never wins a tie against a secure endpoint.
            func highest(_ indices: [Int]) -> Int? {
                indices.max { (choices[$0].level, choices[$0].mode.securityRank) < (choices[$1].level, choices[$1].mode.securityRank) }
            }
            if let preferredPolicy, let match = highest(candidates.filter({ choices[$0].policy == preferredPolicy })) {
                return match
            }
            return highest(candidates)
        }
    }

    /// The dialog's settings when the user pressed Connect. The flow works on
    /// this copy, so editing the fields while it runs cannot mix two logins
    /// (e.g. store the old password under a new user name).
    struct ConnectionDraft: Equatable {
        var url: String
        var authType: OPCUAClientConfiguration.AuthenticationType
        var username: String
        var rememberPassword: Bool
        var certificatePath: String
        var privateKeyPath: String
        var connectTimeout: UInt32
        var sessionTimeout: UInt32
        var profileID: UUID?
        /// "Read only (live plant)" for `MainViewModel.isReadOnly`; see
        /// `readOnlyToApply(live:draft:moment:)` for when it takes effect.
        var readOnly = false
        /// Set for a reverse connect (the server dials in); `url` is unused then.
        var reverse: ReverseSettings?
        /// The user confirmed connecting with a weaker security mode than
        /// the one saved for the server; a connect resumed after a
        /// certificate prompt does not ask again.
        var acceptsWeakerSecurity = false
    }

    /// The dialog's reverse-connect fields.
    struct ReverseSettings: Equatable {
        var port: UInt16
        var expectedServerUri: String
        var timeoutSeconds: Int
        /// Security of the channel; the policy is the Settings' preferred one.
        var securityMode: OPCUAEndpoint.SecurityMode

        /// Default port for reverse connections (Part 6 §7.1.3 recommends 4844).
        static let defaultPort: UInt16 = 4844
        static let timeoutRange = 5...600

        var parameters: OPCUAService.ReverseConnectParameters {
            let uri = expectedServerUri.trimmingCharacters(in: .whitespacesAndNewlines)
            let seconds = min(max(timeoutSeconds, Self.timeoutRange.lowerBound), Self.timeoutRange.upperBound)
            return OPCUAService.ReverseConnectParameters(port: port, timeout: .seconds(seconds),
                                                         expectedServerUri: uri.isEmpty ? nil : uri)
        }
    }

    /// Why a reverse connect can't start with these settings; nil when it can.
    /// Over SecurityMode None the peer that dials in reports its own
    /// ApplicationUri and certificate unchecked, so anyone who reaches the
    /// port first could pose as the expected server: a user name and
    /// password are never sent there. A secure reverse channel is checked
    /// against every trusted certificate, so the URI must say which server
    /// may connect.
    static func reverseProblem(port: Int, expectedServerUri: String,
                               authType: OPCUAClientConfiguration.AuthenticationType,
                               securityMode: OPCUAEndpoint.SecurityMode) -> String? {
        guard (1...65535).contains(port) else {
            return String(localized: "Port number must be between 1 and 65535")
        }
        if securityMode == .none, authType == .userPassword {
            return String(localized: "A user name and password are not sent over an unencrypted reverse connection: the identity of the server that connects can't be verified. Choose Sign & Encrypt, or log in anonymously.")
        }
        let uri = expectedServerUri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard uri.isEmpty else { return nil }
        if securityMode != .none {
            return String(localized: "Enter the server's ApplicationUri: a secure reverse connection is accepted only from the expected server.")
        }
        return nil
    }

    static func supports(_ endpoint: OPCUAEndpoint, _ auth: OPCUAClientConfiguration.AuthenticationType) -> Bool {
        switch auth {
        case .anonymous: return endpoint.supportsAnonymous
        case .userPassword: return endpoint.supportsUserPassword
        case .certificate: return endpoint.supportsCertificate
        }
    }

    /// Endpoint to preselect after discovery: the Settings' preferred security
    /// policy (highest securityLevel among its endpoints), otherwise the most
    /// secure endpoint overall.
    static func preferredEndpoint(in endpoints: [OPCUAEndpoint]) -> OPCUAEndpoint? {
        if let uri = AppSettings.securityPolicyUri(for: AppSettings.preferredSecurityPolicy),
           let match = endpoints
               .filter({ $0.securityPolicyUri == uri })
               .max(by: { ($0.securityLevel, $0.securityMode.securityRank) < ($1.securityLevel, $1.securityMode.securityRank) }) {
            return match
        }
        return endpoints.max(by: { ($0.securityLevel, $0.securityMode.securityRank) < ($1.securityLevel, $1.securityMode.securityRank) })
    }

    // Connect decisions (pure, so they are testable without a server)

    /// What happens to the Keychain password after the server ACCEPTED the
    /// login. Nothing is ever stored before a successful authentication.
    enum CredentialAction: Equatable {
        case none
        case save
        case delete
    }

    static func credentialAction(authType: OPCUAClientConfiguration.AuthenticationType, user: String,
                                 remember: Bool, secret: String, succeeded: Bool) -> CredentialAction {
        guard succeeded, authType == .userPassword, !user.isEmpty else { return .none }
        if remember { return secret.isEmpty ? .none : .save }
        return .delete
    }

    /// The draft equals the running session of `config`: Reconnect may reuse
    /// it (and keep its subscriptions) instead of building a new one.
    static func isUnchangedLiveSession(config: OPCUAClientConfiguration, isConnected: Bool, liveUrl: String,
                                       draft: ConnectionDraft, mode: OPCUAEndpoint.SecurityMode, policy: String,
                                       password: String) -> Bool {
        guard isConnected,
              ConnectionProfile.normalizedURL(liveUrl) == ConnectionProfile.normalizedURL(draft.url),
              config.securityMode == mode, config.securityPolicy == policy
        else { return false }
        return matchesLogin(config: config, draft: draft, password: password)
    }

    /// Same login and timeouts (security mode and policy are not compared).
    static func matchesLogin(config: OPCUAClientConfiguration, draft: ConnectionDraft, password: String) -> Bool {
        guard config.authType == draft.authType,
              config.connectTimeout == draft.connectTimeout, config.sessionTimeout == draft.sessionTimeout
        else { return false }
        switch draft.authType {
        case .anonymous: return true
        case .userPassword: return config.username == draft.username && config.password == password
        case .certificate: return config.certificatePath == draft.certificatePath && config.privateKeyPath == draft.privateKeyPath
        }
    }

    /// Connect to the server this connection is reconnecting to, with the
    /// same login: skip the wait of the automatic reconnect
    /// (`retryReconnectNow`) instead of building a new session, so the
    /// subscriptions survive. `waiting` covers a running automatic reconnect
    /// and one that stopped but kept its client. `liveReverse` is the
    /// running reverse connection's parameters (nil for a forward one).
    static func shouldRetryReconnect(isConnected: Bool, waiting: Bool, liveUrl: String,
                                     liveReverse: OPCUAService.ReverseConnectParameters?,
                                     config: OPCUAClientConfiguration, draft: ConnectionDraft, password: String) -> Bool {
        guard !isConnected, waiting, matchesLogin(config: config, draft: draft, password: password),
              targetsSameServer(liveUrl: liveUrl, liveReverse: liveReverse, draft: draft) else { return false }
        if let reverse = draft.reverse { return config.securityMode == reverse.securityMode }
        return true
    }

    /// The live session talks to the draft's server (same URL, or the same
    /// reverse listener): Connect reconnects it with the dialog's settings
    /// and keeps the subscriptions (`reconnectPreservingSubscriptions`).
    static func isSameLiveServer(isConnected: Bool, liveUrl: String,
                                 liveReverse: OPCUAService.ReverseConnectParameters?, draft: ConnectionDraft) -> Bool {
        isConnected && targetsSameServer(liveUrl: liveUrl, liveReverse: liveReverse, draft: draft)
    }

    /// The draft names the connection's server: the same URL, or a reverse
    /// listener with exactly the same parameters. The reconnect that keeps
    /// the subscriptions can't change port, wait or expected server URI, so
    /// any change there is another session (the dialog offers Replace).
    static func targetsSameServer(liveUrl: String, liveReverse: OPCUAService.ReverseConnectParameters?,
                                  draft: ConnectionDraft) -> Bool {
        if let reverse = draft.reverse { return liveReverse == reverse.parameters }
        return liveReverse == nil
            && ConnectionProfile.normalizedURL(liveUrl) == ConnectionProfile.normalizedURL(draft.url)
    }

    /// When the dialog sets "Read only (live plant)" on a connection.
    enum ReadOnlyMoment: Equatable {
        /// Right before the call that replaces or re-establishes the session
        /// (connect, reconnect, Retry Now, reverse wait). Nothing is applied
        /// earlier: URL check, discovery and the trust prompt may still fail
        /// or be cancelled, and the running session stays as it was.
        case changingSession
        /// The server accepted the session of the draft.
        case connected
    }

    /// The `isReadOnly` a connection gets at `moment`. The protection is
    /// switched on before the session changes, but off only once the draft's
    /// session is up: a Replace or reconnect that fails never leaves a
    /// read-only session (maybe a live plant) writable.
    static func readOnlyToApply(live: Bool, draft: Bool, moment: ReadOnlyMoment) -> Bool {
        switch moment {
        case .changingSession: return live || draft
        case .connected: return draft
        }
    }

    /// Explained cause of the last failed `connect()`; nil after a success.
    private(set) var lastConnectFailure: String?
    /// OPC UA status of that failure (`OPCUAService.lastConnectStatus`).
    private(set) var lastConnectFailureStatus: OPCUAStatusCode?
    /// The stack's log of that failure (`OPCUAService.lastConnectDiagnostics`).
    private(set) var lastConnectFailureDiagnostics: String?
    /// False while the connection dialog connects: it shows the failure
    /// inline, and a toast behind the sheet would only repeat it.
    var postsConnectFailureToast = true

    func connect() async {
        resetConnectFailure()
        guard !main.serverUrl.isEmpty else {
            main.presentError(String(localized: "Please enter a server URL"))
            return
        }

        main.isLoading = true
        do {
            try await main.opcuaService.connect(to: main.serverUrl, configuration: main.configuration)
            await main.loadRootNodes()
            ToastManager.postSuccess(String(localized: "toast.connected"),
                message: String(localized: "toast.connected.message \(URLUtilities.extractHostname(from: main.serverUrl))"))
        } catch is CancellationError {
            // Abbruch (Disconnect/erneuter Connect) ist kein Fehler: kein Toast.
            main.isLoading = false
            return
        } catch {
            recordConnectFailure(error, url: main.serverUrl)
        }
        main.isLoading = false
    }

    /// Reverse connect: listens on `parameters.port` until the expected
    /// server dials in (or the wait times out or is cancelled). The URL the
    /// server reports becomes the connection's `serverUrl`. Cancelling the
    /// calling task stops the wait at once.
    func connectReverse(_ parameters: OPCUAService.ReverseConnectParameters) async {
        await runSessionChange { [self] in
            resetConnectFailure()
            main.isLoading = true
            defer { main.isLoading = false }
            do {
                try await main.opcuaService.connectReverse(parameters, configuration: main.configuration)
                if let url = main.opcuaService.endpointUrl, !url.isEmpty { main.serverUrl = url }
                await main.loadRootNodes()
                ToastManager.postSuccess(String(localized: "toast.connected"),
                    message: String(localized: "toast.connected.message \(URLUtilities.extractHostname(from: main.serverUrl))"))
            } catch is CancellationError {
                return
            } catch {
                recordConnectFailure(error, url: main.serverUrl)
            }
        }
    }

    /// Reconnects to the same server with `configuration` (changed login,
    /// security or timeouts) and keeps every subscription, monitored item
    /// and the event monitor. A reverse connection listens again.
    func reconnect(configuration: OPCUAClientConfiguration) async {
        await runSessionChange { [self] in
            resetConnectFailure()
            main.isLoading = true
            defer { main.isLoading = false }
            do {
                try await main.opcuaService.reconnectPreservingSubscriptions(configuration: configuration)
                clearBrowseState()
                await main.loadRootNodes()
            } catch is CancellationError {
                return
            } catch {
                clearBrowseState()
                recordConnectFailure(error, url: main.serverUrl)
            }
        }
    }

    /// The running `connectReverse` / `reconnect(configuration:)`. They don't
    /// run as MainViewModel's connect task, so `disconnect()` cancels and
    /// awaits this one before tearing the client down: a server that dials
    /// in after a Disconnect never becomes a session nobody sees.
    private var sessionChange: Task<Void, Never>?
    /// The running `disconnect()`; a session change starts after it, so two
    /// teardowns of the same client never overlap.
    private var teardown: Task<Void, Never>?

    /// Runs `work` after a running disconnect and instead of an older session
    /// change (cancelled and awaited). Cancelling the caller cancels `work`.
    private func runSessionChange(_ work: @escaping @MainActor () async -> Void) async {
        while let running = teardown {
            await running.value
            if teardown == running { teardown = nil }
        }
        if let previous = sessionChange {
            previous.cancel()
            await previous.value
        }
        guard !Task.isCancelled else { return }
        let task = Task { await work() }
        sessionChange = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if sessionChange == task { sessionChange = nil }
    }

    func resetConnectFailure() {
        lastConnectFailure = nil
        lastConnectFailureStatus = nil
        lastConnectFailureDiagnostics = nil
    }

    /// Keeps the cause with the service's status and log (both are
    /// published before the error is thrown).
    func recordConnectFailure(_ error: any Error, url: String) {
        lastConnectFailure = Self.innerMessage(error)
        lastConnectFailureStatus = main.opcuaService.lastConnectStatus
        lastConnectFailureDiagnostics = main.opcuaService.lastConnectDiagnostics
        if postsConnectFailureToast {
            ToastManager.postError(String(localized: "toast.connectionFailed"),
                message: Self.messageWithLocalNetworkHint(error.localizedDescription, url: url))
        }
    }

    // Local Network privacy (TN3179)

    /// Appends the Local Network privacy hint when `url` targets a host on the
    /// local network, where macOS may silently block the connection. No retry.
    nonisolated static func messageWithLocalNetworkHint(_ message: String, url: String) -> String {
        guard isLocalNetworkHost(in: url) else { return message }
        let hint = String(localized: "If macOS blocked access to the local network: allow iOPCPlayer in System Settings › Privacy & Security › Local Network.")
        return message + "\n\n" + hint
    }

    /// True for private (RFC 1918 / IPv6 ULA), link-local, multicast and
    /// mDNS (*.local) hosts. Loopback is not local-network traffic.
    nonisolated static func isLocalNetworkHost(in url: String) -> Bool {
        // opc.tcp:// is unknown to URLComponents; parse with an http scheme.
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeEnd = trimmed.range(of: "://"),
              var host = URLComponents(string: "http://" + String(trimmed[schemeEnd.upperBound...]))?.host?.lowercased(),
              !host.isEmpty
        else { return false }

        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.hasSuffix(".") { host.removeLast() }
        if host == "local" || host.hasSuffix(".local") { return true }
        if let zone = host.firstIndex(of: "%") { host = String(host[..<zone]) }

        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            return isLocalIPv4(withUnsafeBytes(of: v4.s_addr) { Array($0) })
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            if b[0] & 0xFE == 0xFC { return true }                  // fc00::/7 unique local
            if b[0] == 0xFE && b[1] & 0xC0 == 0x80 { return true }  // fe80::/10 link-local
            if b[0] == 0xFF { return true }                         // ff00::/8 multicast
            // IPv4-mapped (::ffff:a.b.c.d)
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xFF && b[11] == 0xFF {
                return isLocalIPv4(Array(b[12..<16]))
            }
        }
        return false
    }

    /// `octets` in network order.
    nonisolated private static func isLocalIPv4(_ octets: [UInt8]) -> Bool {
        guard octets.count == 4 else { return false }
        switch (octets[0], octets[1]) {
        case (10, _), (192, 168), (169, 254): return true   // private, link-local
        case (172, 16...31): return true                   // private
        case (224...239, _): return true                   // multicast
        default: return false
        }
    }

    func disconnect() async {
        // The dialog's reverse wait or reconnect ends first, so it can't
        // connect behind this disconnect or tear down the client with it.
        let change = sessionChange
        change?.cancel()
        let service = main.opcuaService
        let task = Task {
            if let change { await change.value }
            await service.disconnect()
        }
        teardown = task
        await task.value
        if teardown == task { teardown = nil }
        clearBrowseState()
        ToastManager.postInfo(String(localized: "toast.disconnected"),
            message: String(localized: "toast.disconnected.message"))
    }

    func clearBrowseState() {
        // Stops reveals, Expand All jobs, detail reads and browses of the old
        // session first, so none of them rebuilds the tree or shows an error
        // for a service that is gone.
        main.browseVM.resetForNewSession()
        main.rootNodes = []
        main.selectedNode = nil
        main.selectedNodeInfo = nil
        main.browseHistory = []
        main.historyIndex = -1
        main.nodeReferences = []
        main.recentNodes = []
        main.currentNodeValue = nil
        main.selectedMethod = nil
    }
}

extension OPCUAEndpoint.SecurityMode {
    /// Order for tie-breaks between endpoints of the same security level.
    var securityRank: Int {
        switch self {
        case .invalid: return 0
        case .none: return 1
        case .sign: return 2
        case .signAndEncrypt: return 3
        }
    }
}
