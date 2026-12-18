//
//  ServerNaming.swift
//  OPC_player
//
//  Distinguishable server names: user aliases per endpoint URL and
//  "Name (host:port)" when several connections report the same name
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Observation

/// User-given names per endpoint URL and the last application name each
/// server reported (for File ▸ Open Recent). Kept in UserDefaults.
@MainActor
@Observable
final class ServerAliasStore {
    static let shared = ServerAliasStore()

    nonisolated static let aliasesKey = "serverAliases"
    nonisolated static let knownNamesKey = "serverKnownNames"

    private(set) var aliases: [String: String]
    private(set) var knownNames: [String: String]
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        aliases = defaults.dictionary(forKey: Self.aliasesKey) as? [String: String] ?? [:]
        knownNames = defaults.dictionary(forKey: Self.knownNamesKey) as? [String: String] ?? [:]
    }

    /// Same server, different spelling (trailing slash, case of the host).
    nonisolated static func key(for url: String) -> String {
        var text = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        return text.lowercased()
    }

    func alias(for url: String) -> String? {
        aliases[Self.key(for: url)]
    }

    /// An empty name removes the alias.
    func setAlias(_ alias: String?, for url: String) {
        let key = Self.key(for: url)
        guard !key.isEmpty else { return }
        let trimmed = alias?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            guard aliases[key] != nil else { return }
            aliases[key] = nil
        } else {
            guard aliases[key] != trimmed else { return }
            aliases[key] = trimmed
        }
        defaults.set(aliases, forKey: Self.aliasesKey)
    }

    func knownName(for url: String) -> String? {
        knownNames[Self.key(for: url)]
    }

    func rememberName(_ name: String, for url: String) {
        let key = Self.key(for: url)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !trimmed.isEmpty, knownNames[key] != trimmed else { return }
        knownNames[key] = trimmed
        // Bounded: only servers that were actually used end up here.
        if knownNames.count > 200, let first = knownNames.keys.sorted().first { knownNames[first] = nil }
        defaults.set(knownNames, forKey: Self.knownNamesKey)
    }
}

/// Names shown for a connection in the sidebar, menus, window subtitles,
/// notifications and the status bar.
@MainActor
enum ServerNaming {
    /// Alias, else the server name; "Name (host:port)" when another open
    /// connection shows the same name (identical PLCs report identical names).
    static func displayName(for viewModel: MainViewModel, among others: [MainViewModel],
                            aliases: ServerAliasStore = .shared) -> String {
        let peers = others.filter { $0 !== viewModel }
        return resolve(base: viewModel.connectionDisplayName,
                       hostLabel: MainViewModel.hostLabel(for: viewModel.serverUrl),
                       alias: aliases.alias(for: viewModel.serverUrl),
                       peerNames: peers.map { aliases.alias(for: $0.serverUrl) ?? $0.connectionDisplayName })
    }

    static func displayName(for viewModel: MainViewModel, in pool: ConnectionPool?,
                            aliases: ServerAliasStore = .shared) -> String {
        displayName(for: viewModel, among: pool?.connections.map(\.viewModel) ?? [], aliases: aliases)
    }

    /// The rule itself, without view models (tests).
    nonisolated static func resolve(base: String, hostLabel: String, alias: String?, peerNames: [String]) -> String {
        if let alias, !alias.isEmpty { return alias }
        guard base != hostLabel, peerNames.contains(base) else { return base }
        return "\(base) (\(hostLabel))"
    }

    /// Entry of File ▸ Open Recent: alias or last known name plus host:port.
    static func recentTitle(for url: String, aliases: ServerAliasStore = .shared) -> String {
        let host = MainViewModel.hostLabel(for: url)
        guard let name = aliases.alias(for: url) ?? aliases.knownName(for: url), name != host else { return url }
        return withHost(name, hostLabel: host)
    }

    /// "Name (host:port)", unless the name already shows the host (a
    /// duplicate name that `resolve` extended, or a name that is host:port).
    nonisolated static func withHost(_ name: String, hostLabel: String) -> String {
        guard !hostLabel.isEmpty, !name.contains(hostLabel) else { return name }
        return "\(name) (\(hostLabel))"
    }

    /// Entry of File ▸ Open Recent for a connection profile: its name
    /// (custom name, alias, reported name) and the URL.
    static func recentTitle(for profile: ConnectionProfile, aliases: ServerAliasStore = .shared) -> String {
        let candidates = [profile.customName, aliases.alias(for: profile.url), profile.serverName,
                          aliases.knownName(for: profile.url)]
        let name = candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        return recentMenuTitle(name: name, url: profile.url)
    }

    /// "Name · opc.tcp://host:port", or the URL alone without a distinct name.
    nonisolated static func recentMenuTitle(name: String?, url: String) -> String {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostLabel = ConnectionProfile.parts(of: trimmedURL).map { "\($0.host):\($0.port)" }
        guard let name, !name.isEmpty, name != trimmedURL, name != hostLabel else { return trimmedURL }
        return "\(name) · \(trimmedURL)"
    }
}
