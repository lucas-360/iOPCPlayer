//
//  ServerDiscoverySheet.swift
//  OPC_player
//
//  Finds servers instead of typing a URL: FindServers at a discovery server
//  (LDS or the server itself), FindServersOnNetwork at an LDS-ME, and
//  Bonjour browsing for "_opcua-tcp._tcp". Picking an entry hands its
//  discovery URL to the connection dialog.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import Network
import Synchronization

struct ServerDiscoverySheet: View {
    /// The chosen discovery URL.
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage("connection.discoveryURL") private var discoveryUrl = "opc.tcp://localhost:4840"

    @State private var servers: [DiscoveredServer] = []
    @State private var networkRecords: [NetworkServerRecord] = []
    @State private var searchedNetwork = false
    @State private var isSearching = false
    @State private var errorText: String?
    @State private var search: Task<Void, Never>?
    @State private var bonjour = BonjourServerBrowser()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                Text("Find Servers")
                    .font(.title3.weight(.semibold))
                Text("Ask a discovery server (LDS) or a server itself which servers it knows.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: DesignTokens.Spacing.sm) {
                    TextField("Discovery URL", text: $discoveryUrl,
                              prompt: Text(verbatim: "opc.tcp://localhost:4840"))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .onSubmit { run(network: false) }
                    if isSearching {
                        ProgressView().controlSize(.small)
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DesignTokens.Spacing.sm) { searchButtons }
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) { searchButtons }
                }
                if let errorText {
                    Label(errorText, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(DesignTokens.Spacing.xl)

            Divider()

            List {
                if !servers.isEmpty {
                    Section("Servers") {
                        ForEach(servers) { server in serverRow(server) }
                    }
                }
                if searchedNetwork {
                    Section("Servers on the Network (LDS-ME)") {
                        if networkRecords.isEmpty {
                            Text("This discovery server knows no servers on the network or has no multicast extension (LDS-ME).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(networkRecords) { record in
                            resultRow(title: record.serverName, detail: record.capabilities.joined(separator: ", "),
                                      url: record.discoveryUrl)
                        }
                    }
                }
                if bonjour.isActive || !bonjour.results.isEmpty || bonjour.failure != nil {
                    Section("Bonjour") {
                        if let failure = bonjour.failure {
                            Text(failure).font(.caption).foregroundStyle(.secondary)
                        } else if bonjour.results.isEmpty {
                            Text("Searching the local network…").font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(bonjour.results) { result in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(result.name)
                                    Text(verbatim: result.domain).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Use") {
                                    Task {
                                        if let url = await bonjour.resolve(result) { choose(url) }
                                    }
                                }
                                .accessibilityLabel(Text("Use \(result.name)"))
                            }
                        }
                    }
                }
                if servers.isEmpty && !searchedNetwork && !bonjour.isActive && bonjour.results.isEmpty
                    && bonjour.failure == nil && !isSearching {
                    Text("No search yet.")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 220)

            Divider()

            HStack {
                Spacer()
                Button("Close") { close() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(DesignTokens.Spacing.lg)
        }
        .frame(minWidth: 540, idealWidth: 580, minHeight: 480)
        .onDisappear {
            search?.cancel()
            bonjour.stop()
        }
    }

    @ViewBuilder
    private var searchButtons: some View {
        Button("Find Servers") { run(network: false) }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(isSearching || discoveryUrl.trimmingCharacters(in: .whitespaces).isEmpty)
        Button("Find on Network (LDS-ME)") { run(network: true) }
            .disabled(isSearching || discoveryUrl.trimmingCharacters(in: .whitespaces).isEmpty)
        Button(bonjour.isActive ? "Stop Bonjour" : "Browse with Bonjour") {
            if bonjour.isActive { bonjour.stop() } else { bonjour.start() }
        }
        .help(Text("Looks for servers that announce themselves via Bonjour (mDNS) on the local network."))
    }

    private func serverRow(_ server: DiscoveredServer) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(server.name.isEmpty ? server.applicationUri : server.name)
                    .fontWeight(.medium)
                Text(kindLabel(server.kind))
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
            }
            if !server.applicationUri.isEmpty {
                Text(verbatim: server.applicationUri)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if server.kind == .client {
                Text("A client only; it can't be connected to.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if server.discoveryUrls.isEmpty {
                Text("The server reported no discovery URL.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(server.discoveryUrls, id: \.self) { url in
                    HStack {
                        Text(verbatim: url)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("Use") { choose(url) }
                            .controlSize(.small)
                            .accessibilityLabel(Text("Use \(url)"))
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func resultRow(title: String, detail: String, url: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title.isEmpty ? url : title)
                Text(verbatim: url)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                if !detail.isEmpty {
                    Text(verbatim: detail).font(.caption2).foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Button("Use") { choose(url) }
                .controlSize(.small)
                .accessibilityLabel(Text("Use \(url)"))
        }
    }

    private func kindLabel(_ kind: DiscoveredServer.Kind) -> String {
        switch kind {
        case .server: return String(localized: "Server")
        case .client: return String(localized: "Client")
        case .clientAndServer: return String(localized: "Client & Server")
        case .discoveryServer: return String(localized: "Discovery Server")
        }
    }

    private func run(network: Bool) {
        let url = discoveryUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return }
        search?.cancel()
        errorText = nil
        isSearching = true
        search = Task {
            defer { isSearching = false }
            do {
                if network {
                    let records = try await OPCUAService.findServersOnNetwork(at: url)
                    guard !Task.isCancelled else { return }
                    networkRecords = records
                    searchedNetwork = true
                } else {
                    let found = try await OPCUAService.findServers(at: url)
                    guard !Task.isCancelled else { return }
                    servers = found
                    if found.isEmpty { errorText = String(localized: "The discovery server knows no servers.") }
                }
            } catch {
                guard !Task.isCancelled else { return }
                let failure = ConnectionFailure(stage: .discovery, message: error.localizedDescription, url: url)
                errorText = failure.fullDescription
                AccessibilityNotification.Announcement(failure.message).post()
            }
        }
    }

    private func choose(_ url: String) {
        onSelect(url)
        close()
    }

    private func close() {
        search?.cancel()
        bonjour.stop()
        dismiss()
    }
}

// Bonjour

/// Browses "_opcua-tcp._tcp" services (OPC UA Part 12 mDNS announcement).
/// Only started on the user's request: browsing triggers the Local Network
/// privacy prompt.
@MainActor
@Observable
final class BonjourServerBrowser {
    nonisolated struct Result: Identifiable, Equatable, Sendable {
        var id: String { "\(name).\(domain)" }
        let name: String
        let domain: String
        /// "path=" from the TXT record (Part 12), appended to the URL.
        let path: String
        let endpoint: NWEndpoint
    }

    private(set) var results: [Result] = []
    private(set) var isActive = false
    private(set) var failure: String?
    @ObservationIgnored private var browser: NWBrowser?

    func start() {
        stop()
        failure = nil
        results = []
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_opcua-tcp._tcp", domain: nil), using: .tcp)
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch state {
                case .failed(let error), .waiting(let error):
                    self.failure = String(localized: "Bonjour browsing is not available: \(error.localizedDescription)")
                    if case .failed = state { self.stop(keepingFailure: true) }
                default:
                    break
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self] newResults, _ in
            MainActor.assumeIsolated {
                self?.results = newResults.compactMap(Self.result(from:)).sorted { $0.name < $1.name }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
        isActive = true
    }

    func stop() { stop(keepingFailure: false) }

    private func stop(keepingFailure: Bool) {
        browser?.cancel()
        browser = nil
        isActive = false
        if !keepingFailure { failure = nil }
    }

    private nonisolated static func result(from result: NWBrowser.Result) -> Result? {
        guard case .service(let name, _, let domain, _) = result.endpoint else { return nil }
        var path = ""
        if case .bonjour(let txt) = result.metadata, let value = txt["path"] {
            path = value.hasPrefix("/") ? value : "/" + value
        }
        return Result(name: name, domain: domain, path: path, endpoint: result.endpoint)
    }

    /// Resolves a service to "opc.tcp://host:port/path" with a short TCP
    /// connection (NWBrowser only reports the service name); nil after 5 s.
    func resolve(_ result: Result) async -> String? {
        let connection = NWConnection(to: result.endpoint, using: .tcp)
        let path = result.path
        let resolved: String? = await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.resume(Self.url(for: connection.currentPath?.remoteEndpoint, path: path))
                case .failed, .cancelled:
                    once.resume(nil)
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { once.resume(nil) }
        }
        connection.cancel()
        if resolved == nil {
            failure = String(localized: "\(result.name) could not be resolved to an address.")
        }
        return resolved
    }

    private nonisolated static func url(for endpoint: NWEndpoint?, path: String) -> String? {
        guard case .hostPort(let host, let port)? = endpoint else { return nil }
        let hostText: String
        switch host {
        case .name(let name, _): hostText = name
        case .ipv4(let address): hostText = "\(address)"
        case .ipv6(let address): hostText = "[\(address)]"
        @unknown default: return nil
        }
        return "opc.tcp://\(hostText):\(port.rawValue)\(path)"
    }
}

/// Resumes a continuation exactly once (state handler and timeout race).
private nonisolated final class ResumeOnce: Sendable {
    private let continuation: Mutex<CheckedContinuation<String?, Never>?>

    init(_ continuation: CheckedContinuation<String?, Never>) {
        self.continuation = Mutex(continuation)
    }

    func resume(_ value: String?) {
        let pending = continuation.withLock { stored -> CheckedContinuation<String?, Never>? in
            defer { stored = nil }
            return stored
        }
        pending?.resume(returning: value)
    }
}
