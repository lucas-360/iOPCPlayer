//
//  ConnectionProfileTests.swift
//  OPC_playerTests
//
//  Connection dialog logic: remembered profiles, URL normalization and
//  validation, endpoint choice, failure classification, the trust list of a
//  connect and opening a recent server in the pool. No external server.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
import SwiftUI
@testable import OPC_player

@MainActor
final class ConnectionProfileTests: XCTestCase {

    // Normalization

    func test_normalizedURL_ignoresCaseDefaultPortAndTrailingSlash() {
        let key = ConnectionProfile.normalizedURL("opc.tcp://plc1:4840")
        XCTAssertEqual(ConnectionProfile.normalizedURL(" OPC.TCP://PLC1/ "), key)
        XCTAssertEqual(ConnectionProfile.normalizedURL("opc.tcp://plc1:4840/"), key)
        XCTAssertNotEqual(ConnectionProfile.normalizedURL("opc.tcp://plc1:4841"), key)
        XCTAssertEqual(ConnectionProfile.normalizedURL("opc.tcp://plc1:4840/UA/Server/"), "opc.tcp://plc1:4840/UA/Server")
    }

    func test_normalizedURL_keepsIPv6LiteralsWithZone() {
        XCTAssertEqual(ConnectionProfile.normalizedURL("opc.tcp://[FE80::1%en0]:4840"),
                       ConnectionProfile.normalizedURL("opc.tcp://[fe80::1%25en0]"))
        XCTAssertEqual(ConnectionProfile(url: "opc.tcp://[::1]:4841").hostLabel, "[::1]:4841")
    }

    // Persistence

    func test_decode_acceptsLegacyRecentServerEntries() throws {
        let legacy = #"[{"url":"opc.tcp://plc:4840","lastConnected":700000000,"serverName":"PLC"}]"#
        let list = ConnectionProfileStore.decode(Data(legacy.utf8))
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.displayName, "PLC")
        XCTAssertNil(list.first?.authType)
        XCTAssertFalse(list.first?.rememberPassword ?? true)
        XCTAssertTrue(ConnectionProfileStore.decode(Data("junk".utf8)).isEmpty)
    }

    func test_profileRoundTripKeepsLoginAndSecurity() {
        let profile = ConnectionProfile(url: "opc.tcp://plc:4840", securityMode: .signAndEncrypt,
                                        securityPolicyUri: "http://opcfoundation.org/UA/SecurityPolicy#Basic256Sha256",
                                        authType: .userPassword, username: "operator", rememberPassword: true,
                                        connectTimeout: 7000, sessionTimeout: 60_000)
        let decoded = ConnectionProfileStore.decode(ConnectionProfileStore.encode([profile]))
        XCTAssertEqual(decoded, [profile])
        XCTAssertEqual(decoded.first?.securityMode, .signAndEncrypt)
        XCTAssertEqual(decoded.first?.authType, .userPassword)
    }

    func test_lastConnectedLabel_usesWholeWordsAndMinutes() {
        let german = Locale(identifier: "de_DE")
        func label(secondsAgo: TimeInterval, _ locale: Locale) -> String {
            ConnectionProfile(url: "opc.tcp://plc:4840", lastConnected: Date(timeIntervalSinceNow: -secondsAgo))
                .lastConnectedLabel(locale: locale)
        }
        // No seconds: a connect a few seconds ago reads as this minute.
        XCTAssertEqual(label(secondsAgo: 25, german), "in dieser Minute")
        XCTAssertEqual(label(secondsAgo: 25, Locale(identifier: "en_US")), "this minute")
        XCTAssertEqual(label(secondsAgo: 300, german), "vor 5 Minuten")
        XCTAssertEqual(label(secondsAgo: 7500, german), "vor 2 Stunden")
    }

    func test_recording_replacesSameServerKeepsNameAndCaps() {
        var list: [ConnectionProfile] = (0..<12).map { ConnectionProfile(url: "opc.tcp://plc\($0):4840") }
        list = Array(list.prefix(10))
        list[3].customName = "Line 3"
        let id3 = list[3].id
        let update = ConnectionProfile(url: "OPC.TCP://plc3/", authType: .userPassword, username: "op")
        let result = ConnectionProfileStore.recording(update, replacing: nil, in: list)
        XCTAssertEqual(result.count, 10)
        XCTAssertEqual(result.first?.id, id3, "The server's entry is updated, not duplicated")
        XCTAssertEqual(result.first?.customName, "Line 3")
        XCTAssertEqual(result.first?.username, "op")
        XCTAssertEqual(result.filter { $0.key == update.key }.count, 1)

        let new = ConnectionProfileStore.recording(ConnectionProfile(url: "opc.tcp://new:4840"), replacing: nil, in: result)
        XCTAssertEqual(new.count, ConnectionProfileStore.maximumCount)
        XCTAssertEqual(new.first?.url, "opc.tcp://new:4840")
    }

    func test_recording_updatesThePickedDuplicate() {
        let first = ConnectionProfile(url: "opc.tcp://plc:4840", authType: .userPassword, username: "a")
        let list = ConnectionProfileStore.duplicating(first.id, in: [first])
        XCTAssertEqual(list.count, 2)
        let copy = list[1]
        XCTAssertNotEqual(copy.id, first.id)
        XCTAssertNotNil(copy.customName)

        let update = ConnectionProfile(url: "opc.tcp://plc:4840", authType: .userPassword, username: "b")
        let result = ConnectionProfileStore.recording(update, replacing: copy.id, in: list)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.first?.id, copy.id)
        XCTAssertEqual(result.first?.username, "b")
        XCTAssertEqual(result.last?.username, "a")
        XCTAssertEqual(ConnectionProfileStore.profile(for: "opc.tcp://plc", preferring: first.id, in: result)?.username, "a")
    }

    func test_renameAndRemove() {
        let profile = ConnectionProfile(url: "opc.tcp://plc:4840", serverName: "Server")
        var list = ConnectionProfileStore.renaming(profile.id, to: "  Press 4 ", in: [profile])
        XCTAssertEqual(list.first?.displayName, "Press 4")
        list = ConnectionProfileStore.renaming(profile.id, to: " ", in: list)
        XCTAssertEqual(list.first?.displayName, "Server", "An empty name shows the server's own name")
        XCTAssertTrue(ConnectionProfileStore.removing(profile.id, from: list).isEmpty)
    }

    func test_merged_addsMenuURLsOnceWithStableIds() {
        let stored = [ConnectionProfile(url: "opc.tcp://plc:4840")]
        let first = ConnectionProfileStore.merged(stored, withRecentURLs: ["opc.tcp://PLC", "opc.tcp://other:4840"])
        let second = ConnectionProfileStore.merged(stored, withRecentURLs: ["opc.tcp://PLC", "opc.tcp://other:4840"])
        XCTAssertEqual(first.map(\.url), ["opc.tcp://plc:4840", "opc.tcp://other:4840"])
        XCTAssertEqual(first.map(\.id), second.map(\.id))
    }

    // URL validation

    func test_validator_acceptsIPv6UnderscoreAndPath() {
        for url in ["opc.tcp://[fe80::1%en0]:4840", "opc.tcp://[::1]:4840/UA", "opc.tcp://HMI_LINE3:4840",
                    "opc.tcp://plc.local", " opc.tcp://192.168.0.10:48010 "] {
            XCTAssertNil(ConnectionURLValidator.problem(in: url), url)
        }
    }

    func test_validator_explainsBadInput() {
        XCTAssertNotNil(ConnectionURLValidator.problem(in: ""))
        XCTAssertNotNil(ConnectionURLValidator.problem(in: "http://plc:4840"))
        XCTAssertNotNil(ConnectionURLValidator.problem(in: "opc.tcp://:4840"))
        XCTAssertNotNil(ConnectionURLValidator.problem(in: "opc.tcp://plc:0"))
        XCTAssertEqual(ConnectionURLValidator.problem(in: "opc.tcp://fe80::1:4840"),
                       String(localized: "Put IPv6 addresses in brackets, e.g. opc.tcp://[fe80::1]:4840"))
        XCTAssertEqual(ConnectionURLValidator.problem(in: "opc.https://plc:4843"),
                       String(localized: "Only opc.tcp:// endpoints are supported"))
    }

    // Failures

    func test_failure_parsesStatusAndGivesFittingAdvice() {
        let login = ConnectionFailure(stage: .connect, message: "BadUserAccessDenied (0x801F0000): Your user is not allowed to do this.")
        XCTAssertEqual(login.status, 0x801F_0000)
        XCTAssertTrue(login.advice.contains(String(localized: "The server rejected the login. Check the user name and password (or the user certificate) and whether this user may log in.")))

        let untrusted = ConnectionFailure(stage: .connect, message: "BadCertificateUntrusted (0x801A0000)")
        XCTAssertNotEqual(untrusted.advice, login.advice)
        // Both directions of a rejected certificate get the same explanation.
        let checksFailed = ConnectionFailure(stage: .connect, message: "BadSecurityChecksFailed (0x80130000)")
        XCTAssertEqual(checksFailed.advice, untrusted.advice)

        let timeout = ConnectionFailure(stage: .discovery, message: "BadTimeout (0x800A0000)", url: "opc.tcp://192.168.1.5:4840")
        XCTAssertNotNil(timeout.localNetworkHint)
        XCTAssertTrue(timeout.fullDescription.contains("BadTimeout"))

        let plain = ConnectionFailure(stage: .discovery, message: "no code", url: "opc.tcp://localhost:4840")
        XCTAssertNil(plain.status)
        XCTAssertNil(plain.localNetworkHint, "Loopback is no local-network traffic")
        XCTAssertEqual(plain.advice, String(localized: "Check the URL and that the server is running."))
    }

    func test_failure_chainIncompleteAsksForTheCACertificate() {
        let chain = ConnectionFailure(stage: .connect, message: "BadCertificateChainIncomplete (0x810D0000)")
        let invalid = ConnectionFailure(stage: .connect, message: "BadCertificateHostNameInvalid (0x80160000)")
        XCTAssertNotEqual(chain.advice, invalid.advice)
        // The advice names the menu path in the test host's language.
        XCTAssertTrue(chain.advice.contains("Connection › Certificates") || chain.advice.contains("Verbindung › Zertifikate"),
                      chain.advice)

        XCTAssertTrue(ConnectionTrust.mayBeMissingAuthority(0x801A_0000))
        XCTAssertTrue(ConnectionTrust.mayBeMissingAuthority(0x8013_0000))
        XCTAssertFalse(ConnectionTrust.mayBeMissingAuthority(0x810D_0000), "Its advice already says it")
        XCTAssertFalse(ConnectionTrust.mayBeMissingAuthority(0x801F_0000))
        XCTAssertFalse(ConnectionTrust.mayBeMissingAuthority(nil))

        var untrusted = ConnectionFailure(stage: .connect, message: "BadCertificateUntrusted (0x801A0000)")
        untrusted.authorityHint = ConnectionTrust.missingAuthorityText(issuer: "CN=Plant CA")
        XCTAssertTrue(untrusted.fullDescription.contains("CN=Plant CA"))
        XCTAssertTrue(untrusted.fullDescription.hasPrefix(untrusted.message))
        XCTAssertFalse(ConnectionTrust.missingAuthorityText(issuer: "").isEmpty)
    }

    func test_fetchEndpoints_reportsDiscoveryFailureWithoutPrefix() async {
        // Port 1 on loopback: nothing listens, the discovery fails at once.
        let result = await ConnectionViewModel.fetchEndpoints(at: "opc.tcp://127.0.0.1:1")
        guard case .failure(let failure) = result else { return XCTFail("Expected a failure") }
        XCTAssertEqual(failure.stage, .discovery)
        XCTAssertFalse(failure.message.hasPrefix(String(localized: "Discovery failed: \("")")))
    }

    // Endpoint choice

    private typealias Choice = ConnectionViewModel.EndpointChoice
    private let none = "http://opcfoundation.org/UA/SecurityPolicy#None"
    private let b256 = "http://opcfoundation.org/UA/SecurityPolicy#Basic256Sha256"
    private let aes = "http://opcfoundation.org/UA/SecurityPolicy#Aes256_Sha256_RsaPss"

    func test_pick_prefersRememberedThenPreferredThenHighest() {
        let choices = [Choice(mode: .none, policy: none, level: 0),
                       Choice(mode: .sign, policy: b256, level: 5),
                       Choice(mode: .signAndEncrypt, policy: b256, level: 10),
                       Choice(mode: .signAndEncrypt, policy: aes, level: 20)]
        XCTAssertEqual(Choice.pick(in: choices, mode: .sign, policy: b256, auth: .anonymous, preferredPolicy: nil), 1)
        XCTAssertEqual(Choice.pick(in: choices, mode: nil, policy: nil, auth: .anonymous, preferredPolicy: b256), 2)
        XCTAssertEqual(Choice.pick(in: choices, mode: nil, policy: nil, auth: .anonymous, preferredPolicy: nil), 3)
        XCTAssertNil(Choice.pick(in: [], mode: nil, policy: nil, auth: .anonymous, preferredPolicy: nil))
    }

    func test_pick_respectsLoginMethodAndNeverDowngradesCertificateLogin() {
        let choices = [Choice(mode: .none, policy: none, level: 50, anonymous: true, password: true, certificate: true),
                       Choice(mode: .signAndEncrypt, policy: b256, level: 10, anonymous: false, password: true, certificate: true),
                       Choice(mode: .signAndEncrypt, policy: aes, level: 20, anonymous: true, password: false, certificate: false)]
        XCTAssertEqual(Choice.pick(in: choices, mode: nil, policy: nil, auth: .certificate, preferredPolicy: nil), 1)
        XCTAssertEqual(Choice.pick(in: choices, mode: nil, policy: nil, auth: .anonymous, preferredPolicy: nil), 0)
        // A remembered endpoint that no longer accepts the login is skipped,
        // but never for a weaker mode (None has the higher level here).
        XCTAssertEqual(Choice.pick(in: choices, mode: .signAndEncrypt, policy: aes, auth: .userPassword, preferredPolicy: nil), 1)
    }

    func test_pick_neverFallsBelowTheRememberedMode() {
        let choices = [Choice(mode: .none, policy: none, level: 50),
                       Choice(mode: .sign, policy: b256, level: 30),
                       Choice(mode: .signAndEncrypt, policy: b256, level: 10)]
        // The remembered policy is gone: another endpoint of at least that mode.
        XCTAssertEqual(Choice.pick(in: choices, mode: .signAndEncrypt, policy: aes, auth: .anonymous, preferredPolicy: nil), 2)
        XCTAssertEqual(Choice.pick(in: choices, mode: .sign, policy: aes, auth: .anonymous, preferredPolicy: nil), 1)
        XCTAssertEqual(Choice.pick(in: choices, mode: .sign, policy: aes, auth: .anonymous, preferredPolicy: none), 1,
                       "A preferred None policy does not lower the floor either")
        // Only weaker modes left: nothing is picked, and the dialog explains why.
        let weaker = Array(choices.prefix(2))
        XCTAssertNil(Choice.pick(in: weaker, mode: .signAndEncrypt, policy: b256, auth: .anonymous, preferredPolicy: nil))
        XCTAssertNil(Choice.pick(in: [choices[0]], mode: .sign, policy: b256, auth: .anonymous, preferredPolicy: nil))
        XCTAssertTrue(Choice.offersOnlyWeaker(in: weaker, mode: .signAndEncrypt, policy: b256, auth: .anonymous,
                                              preferredPolicy: nil))
        XCTAssertFalse(Choice.offersOnlyWeaker(in: choices, mode: .signAndEncrypt, policy: aes, auth: .anonymous,
                                               preferredPolicy: nil))
        XCTAssertFalse(Choice.offersOnlyWeaker(in: weaker, mode: nil, policy: nil, auth: .anonymous, preferredPolicy: nil))
        XCTAssertFalse(Choice.offersOnlyWeaker(in: [], mode: .sign, policy: b256, auth: .anonymous, preferredPolicy: nil),
                       "No endpoints at all is another failure")
        // A remembered None sets no floor.
        XCTAssertEqual(Choice.pick(in: weaker, mode: OPCUAEndpoint.SecurityMode.none, policy: aes, auth: .anonymous,
                                   preferredPolicy: nil), 0)
        // Only None accepts the password: no fallback to it either.
        let passwordOnlyOnNone = [Choice(mode: .none, policy: none, level: 0, password: true),
                                  Choice(mode: .signAndEncrypt, policy: b256, level: 0, password: false)]
        XCTAssertNil(Choice.pick(in: passwordOnlyOnNone, mode: .signAndEncrypt, policy: aes, auth: .userPassword,
                                 preferredPolicy: nil))
        XCTAssertTrue(Choice.offersOnlyWeaker(in: passwordOnlyOnNone, mode: .signAndEncrypt, policy: aes,
                                              auth: .userPassword, preferredPolicy: nil))
    }

    func test_isWeakerSecurity_comparesModesAgainstTheSavedOne() {
        typealias VM = ConnectionViewModel
        XCTAssertTrue(VM.isWeakerSecurity(.none, than: .signAndEncrypt))
        XCTAssertTrue(VM.isWeakerSecurity(.sign, than: .signAndEncrypt))
        XCTAssertTrue(VM.isWeakerSecurity(.none, than: .sign))
        XCTAssertFalse(VM.isWeakerSecurity(.signAndEncrypt, than: .sign))
        XCTAssertFalse(VM.isWeakerSecurity(.sign, than: .sign))
        XCTAssertFalse(VM.isWeakerSecurity(.none, than: OPCUAEndpoint.SecurityMode.none))
        XCTAssertFalse(VM.isWeakerSecurity(.none, than: nil), "A server never connected sets no floor")
        XCTAssertFalse(VM.isWeakerSecurity(.none, than: .invalid))
    }

    func test_weakerSecurityTexts_nameBothModesAndThePassword() {
        typealias VM = ConnectionViewModel
        let saved = OPCUAEndpoint.SecurityMode.signAndEncrypt.displayName
        let chosen = OPCUAEndpoint.SecurityMode.none.displayName
        let withPassword = VM.weakerSecurityWarning(saved: .signAndEncrypt, chosen: .none, sendsPassword: true)
        let anonymous = VM.weakerSecurityWarning(saved: .signAndEncrypt, chosen: .none, sendsPassword: false)
        XCTAssertTrue(withPassword.contains(saved) && withPassword.contains(chosen), withPassword)
        XCTAssertTrue(withPassword.hasPrefix(anonymous))
        XCTAssertGreaterThan(withPassword.count, anonymous.count)
        XCTAssertTrue(VM.onlyWeakerSecurityMessage(saved: .signAndEncrypt).contains(saved))

        let failure = ConnectionFailure(stage: .weakerSecurity, message: VM.onlyWeakerSecurityMessage(saved: .sign))
        XCTAssertNil(failure.status)
        XCTAssertEqual(failure.title, String(localized: "Weaker security than saved"))
        XCTAssertNotEqual(failure.advice, ConnectionFailure(stage: .discovery, message: "x").advice)
    }

    func test_pick_breaksEqualLevelsBySecurityMode() {
        // Many servers report level 0 everywhere and list None first.
        let flat = [Choice(mode: .none, policy: none, level: 0),
                    Choice(mode: .sign, policy: b256, level: 0),
                    Choice(mode: .signAndEncrypt, policy: b256, level: 0)]
        XCTAssertEqual(Choice.pick(in: flat, mode: nil, policy: nil, auth: .anonymous, preferredPolicy: nil), 2)
        XCTAssertEqual(Choice.pick(in: flat, mode: nil, policy: nil, auth: .anonymous, preferredPolicy: b256), 2)
        XCTAssertEqual(Choice.pick(in: Array(flat.reversed()), mode: nil, policy: nil, auth: .anonymous,
                                   preferredPolicy: nil), 0)
        // A higher level still wins over the mode.
        let ranked = [Choice(mode: .signAndEncrypt, policy: b256, level: 1), Choice(mode: .sign, policy: b256, level: 2)]
        XCTAssertEqual(Choice.pick(in: ranked, mode: nil, policy: nil, auth: .anonymous, preferredPolicy: nil), 1)
    }

    // Connect decisions

    func test_credentialAction_storesOnlyAfterSuccessAndOnRequest() {
        typealias VM = ConnectionViewModel
        XCTAssertEqual(VM.credentialAction(authType: .userPassword, user: "op", remember: true, secret: "pw", succeeded: false), .none,
                       "Nothing is stored before the server accepted the login")
        XCTAssertEqual(VM.credentialAction(authType: .userPassword, user: "op", remember: true, secret: "pw", succeeded: true), .save)
        XCTAssertEqual(VM.credentialAction(authType: .userPassword, user: "op", remember: false, secret: "pw", succeeded: true), .delete)
        XCTAssertEqual(VM.credentialAction(authType: .userPassword, user: "op", remember: true, secret: "", succeeded: true), .none)
        XCTAssertEqual(VM.credentialAction(authType: .userPassword, user: "", remember: true, secret: "pw", succeeded: true), .none)
        XCTAssertEqual(VM.credentialAction(authType: .anonymous, user: "op", remember: true, secret: "pw", succeeded: true), .none)
    }

    private func draft(url: String = "opc.tcp://plc:4840", auth: OPCUAClientConfiguration.AuthenticationType = .userPassword,
                       user: String = "op") -> ConnectionViewModel.ConnectionDraft {
        ConnectionViewModel.ConnectionDraft(url: url, authType: auth, username: user, rememberPassword: false,
                                            certificatePath: "", privateKeyPath: "",
                                            connectTimeout: 5000, sessionTimeout: 60_000, profileID: nil)
    }

    func test_isUnchangedLiveSession_onlyForTheSameServerLoginAndSecurity() {
        var config = OPCUAClientConfiguration()
        config.securityMode = .signAndEncrypt
        config.securityPolicy = b256
        config.authType = .userPassword
        config.username = "op"
        config.password = "pw"
        config.connectTimeout = 5000
        config.sessionTimeout = 60_000
        func check(_ draft: ConnectionViewModel.ConnectionDraft, connected: Bool = true,
                   mode: OPCUAEndpoint.SecurityMode = .signAndEncrypt, password: String = "pw") -> Bool {
            ConnectionViewModel.isUnchangedLiveSession(config: config, isConnected: connected, liveUrl: "opc.tcp://PLC/",
                                                       draft: draft, mode: mode, policy: b256, password: password)
        }
        XCTAssertTrue(check(draft()))
        XCTAssertFalse(check(draft(), connected: false))
        XCTAssertFalse(check(draft(url: "opc.tcp://other:4840")))
        XCTAssertFalse(check(draft(), mode: .none), "Never a silent change of the security mode")
        XCTAssertFalse(check(draft(user: "admin")))
        XCTAssertFalse(check(draft(), password: "new"))
        XCTAssertFalse(check(draft(auth: .anonymous)))
    }

    func test_needsFreshServerCertificate() {
        let now = Date()
        typealias Trust = ConnectionTrust
        XCTAssertTrue(Trust.needsFreshServerCertificate(securityMode: .sign, confirmedCertificate: nil,
                                                        endpointsFetchedAt: nil, now: now),
                      "Endpoints taken over from the running session are re-discovered")
        XCTAssertTrue(Trust.needsFreshServerCertificate(securityMode: .signAndEncrypt, confirmedCertificate: nil,
                                                        endpointsFetchedAt: now.addingTimeInterval(-3600), now: now))
        XCTAssertFalse(Trust.needsFreshServerCertificate(securityMode: .signAndEncrypt, confirmedCertificate: nil,
                                                         endpointsFetchedAt: now.addingTimeInterval(-5), now: now))
        XCTAssertFalse(Trust.needsFreshServerCertificate(securityMode: .signAndEncrypt, confirmedCertificate: Data([1]),
                                                         endpointsFetchedAt: nil, now: now))
        XCTAssertFalse(Trust.needsFreshServerCertificate(securityMode: .none, confirmedCertificate: nil,
                                                         endpointsFetchedAt: nil, now: now))
        XCTAssertTrue(Trust.mayBeChangedServerCertificate(0x801A_0000))
        XCTAssertTrue(Trust.mayBeChangedServerCertificate(0x8013_0000))
        XCTAssertFalse(Trust.mayBeChangedServerCertificate(0x801F_0000))
        XCTAssertFalse(Trust.mayBeChangedServerCertificate(nil))
    }

    func test_renewedCertificate_decidesWhenTheCertificateIsCheckedAgain() {
        typealias Trust = ConnectionTrust
        let none = OPCUAEndpoint.SecurityMode.none
        // Only a secure reconnect that failed on a certificate status.
        XCTAssertTrue(Trust.checksRenewedCertificate(mode: .sign, status: 0x801A_0000))
        XCTAssertTrue(Trust.checksRenewedCertificate(mode: .signAndEncrypt, status: 0x8013_0000))
        XCTAssertFalse(Trust.checksRenewedCertificate(mode: none, status: 0x801A_0000))
        XCTAssertFalse(Trust.checksRenewedCertificate(mode: .invalid, status: 0x801A_0000))
        XCTAssertFalse(Trust.checksRenewedCertificate(mode: .sign, status: 0x801F_0000), "A rejected login is no certificate problem")
        XCTAssertFalse(Trust.checksRenewedCertificate(mode: .sign, status: nil))

        // "Retry Now" opens the dialog only for a stopped, directly dialled
        // secure reconnect whose error names a certificate status.
        let untrusted = "BadCertificateUntrusted (0x801A0000)"
        XCTAssertTrue(Trust.retryOpensConnectionDialog(reconnectStopped: true, reverse: false, mode: .sign,
                                                       reconnectError: untrusted))
        XCTAssertFalse(Trust.retryOpensConnectionDialog(reconnectStopped: false, reverse: false, mode: .sign,
                                                        reconnectError: untrusted), "A running reconnect keeps retrying")
        XCTAssertFalse(Trust.retryOpensConnectionDialog(reconnectStopped: true, reverse: true, mode: .sign,
                                                        reconnectError: untrusted))
        XCTAssertFalse(Trust.retryOpensConnectionDialog(reconnectStopped: true, reverse: false, mode: none,
                                                        reconnectError: untrusted))
        XCTAssertFalse(Trust.retryOpensConnectionDialog(reconnectStopped: true, reverse: false, mode: .sign,
                                                        reconnectError: "BadUserAccessDenied (0x801F0000)"))
        XCTAssertFalse(Trust.retryOpensConnectionDialog(reconnectStopped: true, reverse: false, mode: .sign,
                                                        reconnectError: nil))

        // A certificate confirmed for the waiting reconnect renews its trust
        // list only when that list lacks it; a plain retry never does.
        let cert = Data([1, 2, 3])
        XCTAssertTrue(Trust.renewsTrust(retriesReconnect: true, resolvedCertificate: cert) { _ in false })
        XCTAssertFalse(Trust.renewsTrust(retriesReconnect: true, resolvedCertificate: cert) { _ in true })
        XCTAssertFalse(Trust.renewsTrust(retriesReconnect: true, resolvedCertificate: nil) { _ in false })
        XCTAssertFalse(Trust.renewsTrust(retriesReconnect: false, resolvedCertificate: cert) { _ in false })
    }

    func test_certificateDecision_detectsAChangedServerCertificate() {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "OPC_playerTests-ConnChange-\(UUID().uuidString)", directoryHint: .isDirectory)
        CertificateTrustStore.useDirectoryForTesting(folder)
        defer {
            CertificateTrustStore.useDirectoryForTesting(TestPaths.pki)
            try? FileManager.default.removeItem(at: folder)
        }
        let url = "opc.tcp://plc.example:4840"
        let old = CertificateFixtures.der(CertificateFixtures.leafPEM)
        let renewed = CertificateFixtures.der(CertificateFixtures.clientPEM)
        XCTAssertEqual(ConnectionTrust.decision(forServer: url, presented: old), .untrusted)
        XCTAssertEqual(CertificateTrustStore.pin(old, forServer: url), .trusted)
        XCTAssertEqual(ConnectionTrust.decision(forServer: url, presented: old), .trusted)
        XCTAssertEqual(ConnectionTrust.decision(forServer: url, presented: renewed), .changed(previous: old),
                       "A renewed certificate is a change, not a first contact")
        // The live session's trust list admits only the certificate it was built for.
        let livePaths = ConnectionTrust.trustListPaths(presenting: old)
        XCTAssertTrue(ConnectionTrust.trustList(livePaths, admits: old))
        XCTAssertFalse(ConnectionTrust.trustList(livePaths, admits: renewed))

        // Replacing: the new pin wins, the old one is gone.
        XCTAssertEqual(CertificateTrustStore.pin(renewed, forServer: url), .trusted)
        CertificateTrustStore.untrust(old)
        XCTAssertEqual(ConnectionTrust.decision(forServer: url, presented: renewed), .trusted)
    }

    func test_certificateDecision_neverTrustsTimeInvalidCertificates() {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "OPC_playerTests-ConnTime-\(UUID().uuidString)", directoryHint: .isDirectory)
        CertificateTrustStore.useDirectoryForTesting(folder)
        defer {
            CertificateTrustStore.useDirectoryForTesting(TestPaths.pki)
            try? FileManager.default.removeItem(at: folder)
        }
        let url = "opc.tcp://oldplc:4840"
        let expired = CertificateFixtures.der(CertificateFixtures.expiredPEM)
        if case .timeInvalid = CertificateTrustStore.pin(expired, forServer: url) {} else {
            XCTFail("An expired certificate needs the explicit override")
        }
        XCTAssertEqual(ConnectionTrust.decision(forServer: url, presented: expired), .untrusted)
        // A time override (store API, used by 2.0 betas) does not help: the
        // channel rejects the certificate anyway, so the dialog asks and explains.
        XCTAssertEqual(CertificateTrustStore.pin(expired, ignoringTimeValidity: true, forServer: url), .trusted)
        XCTAssertEqual(ConnectionTrust.decision(forServer: url, presented: expired), .untrusted)
        XCTAssertNotNil(ConnectionTrust.timeInvalidExplanation(CertificateTrustStore.timeValidity(of: expired)))
    }

    // Trust list

    func test_trustList_containsOnlyThePresentedPinAndAuthorities() throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "OPC_playerTests-ConnTrust-\(UUID().uuidString)", directoryHint: .isDirectory)
        CertificateTrustStore.useDirectoryForTesting(folder)
        defer {
            CertificateTrustStore.useDirectoryForTesting(TestPaths.pki)
            try? FileManager.default.removeItem(at: folder)
        }
        let leaf = CertificateFixtures.der(CertificateFixtures.leafPEM)
        let other = CertificateFixtures.der(CertificateFixtures.clientPEM)
        let ca = CertificateFixtures.der(CertificateFixtures.caPEM)
        XCTAssertEqual(CertificateTrustStore.pin(leaf), .trusted)
        XCTAssertEqual(CertificateTrustStore.pin(other), .trusted)
        XCTAssertEqual(CertificateTrustStore.pin(ca), .trusted)

        let paths = ConnectionTrust.trustListPaths(presenting: other)
        XCTAssertEqual(paths.count, 2)
        XCTAssertTrue(paths.first?.contains(CertificateTrustStore.thumbprint(other)) ?? false)
        XCTAssertTrue(paths.contains { $0.contains(CertificateTrustStore.thumbprint(ca)) })
        XCTAssertFalse(paths.contains { $0.contains(CertificateTrustStore.thumbprint(leaf)) },
                       "Another server's certificate must not pass this channel")
    }

    // Open Recent in the pool

    func test_openRecentServer_showsTheServingConnectionAndDropsAnUnusedOne() {
        let pool = TestEnvironment.pool()
        let navigation = TestEnvironment.navigationState()
        let first = pool.active
        first.viewModel.serverUrl = "opc.tcp://plc:4840"
        first.viewModel.connectionState = .connecting
        let added = TestEnvironment.addConnection(to: pool, navigationState: navigation)
        XCTAssertEqual(pool.connections.count, 2)
        pool.openRecentServer("opc.tcp://PLC", asAdditionalConnection: true, navigationState: navigation)
        XCTAssertEqual(pool.active.id, first.id)
        XCTAssertFalse(pool.connections.contains { $0.id == added.id }, "The unused added connection is not left behind")
        first.viewModel.connectionState = .disconnected
    }

    func test_openRecentServer_reusesAnIdleConnection() {
        let pool = TestEnvironment.pool()
        let navigation = TestEnvironment.navigationState()
        pool.openRecentServer("opc.tcp://plc:4840", asAdditionalConnection: true, navigationState: navigation)
        XCTAssertEqual(pool.connections.count, 1, "An unused connection is configured, no second one added")
        XCTAssertEqual(navigation.pendingConnectionURL, "opc.tcp://plc:4840")
        XCTAssertTrue(navigation.showConnectionSheet)
        XCTAssertNil(pool.connection(serving: "opc.tcp://plc:4840"))
    }

    // 2.0: read-only and reverse profiles

    func test_profile_storesReadOnlyAndReverseSettings() throws {
        let profile = ConnectionProfile(url: "opc.tcp://plc:4840", readOnly: true, reversePort: 4844,
                                        reverseServerUri: "urn:plc:server", reverseTimeout: 120)
        let decoded = ConnectionProfileStore.decode(ConnectionProfileStore.encode([profile]))
        let first = try XCTUnwrap(decoded.first)
        XCTAssertTrue(first.readOnly)
        XCTAssertEqual(first.reversePort, 4844)
        XCTAssertEqual(first.reverseServerUri, "urn:plc:server")
        XCTAssertEqual(first.reverseTimeout, 120)
        XCTAssertTrue(first.isReverse)

        let legacy = #"[{"url":"opc.tcp://plc:4840","lastConnected":700000000,"reversePort":0}]"#
        let old = try XCTUnwrap(ConnectionProfileStore.decode(Data(legacy.utf8)).first)
        XCTAssertFalse(old.readOnly, "Entries without the flag stay writable")
        XCTAssertNil(old.reversePort, "Port 0 is no reverse listener")
        XCTAssertFalse(old.isReverse)
        XCTAssertNil(old.reverseTimeout)

        let broken = #"[{"url":"opc.tcp://plc:4840","reversePort":4844,"reverseTimeout":"soon"}]"#
        let tolerant = try XCTUnwrap(ConnectionProfileStore.decode(Data(broken.utf8)).first)
        XCTAssertEqual(tolerant.reversePort, 4844, "A bad wait value doesn't lose the profile")
        XCTAssertNil(tolerant.reverseTimeout)
    }

    func test_savedReadOnly_survivesATypedURL() {
        let saved = ConnectionProfile(url: "opc.tcp://plc:4840", authType: .anonymous, readOnly: true)
        let writable = ConnectionProfile(url: "opc.tcp://other:4840", authType: .anonymous)
        let list = [saved, writable]
        XCTAssertTrue(ConnectionProfileStore.keepsSavedReadOnly(for: "OPC.TCP://plc/", loaded: nil, in: list),
                      "Typed URL of a read-only server, profile not loaded")
        XCTAssertFalse(ConnectionProfileStore.keepsSavedReadOnly(for: "opc.tcp://plc:4840", loaded: saved.id, in: list),
                       "Loaded profile: the toggle decides")
        XCTAssertFalse(ConnectionProfileStore.keepsSavedReadOnly(for: "opc.tcp://other:4840", loaded: nil, in: list))
        XCTAssertFalse(ConnectionProfileStore.keepsSavedReadOnly(for: "opc.tcp://new:4840", loaded: nil, in: list))
        XCTAssertTrue(ConnectionProfileStore.keepsSavedReadOnly(for: "opc.tcp://plc:4840", loaded: writable.id, in: list),
                      "A profile of another server loaded before does not count")
    }

    func test_recording_reverseConnectKeepsTheDirectProfileLoadedBefore() {
        // The direct profile was loaded, then the connection type switched to
        // reverse, and the server reports the same URL.
        let direct = ConnectionProfile(url: "opc.tcp://plc:4840", customName: "Line 1", authType: .userPassword,
                                       username: "op", readOnly: true)
        let reported = ConnectionProfile(url: "opc.tcp://plc:4840", reversePort: 4844)
        let result = ConnectionProfileStore.recording(reported, replacing: direct.id, in: [direct])
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.last, direct, "The direct profile is unchanged")
        XCTAssertTrue(result.first?.isReverse ?? false)
        XCTAssertNotEqual(result.first?.id, direct.id)
        XCTAssertNil(result.first?.customName)

        // And the other way round: a direct connect never takes over the
        // reverse entry loaded before.
        let back = ConnectionProfileStore.recording(ConnectionProfile(url: "opc.tcp://plc:4840", authType: .anonymous),
                                                    replacing: result.first?.id, in: result)
        XCTAssertEqual(back.count, 2)
        XCTAssertEqual(back.first?.id, direct.id)
        XCTAssertTrue(back.contains { $0.id == result.first?.id && $0.isReverse })
    }

    func test_recording_reverseConnectNeverTakesOverADirectProfile() {
        let direct = ConnectionProfile(url: "opc.tcp://plc:4840", authType: .userPassword, username: "op", readOnly: true)
        let reverse = ConnectionProfile(url: "opc.tcp://listener:4844", reversePort: 4844)
        // The server reports the URL of the direct profile as its own.
        let reported = ConnectionProfile(url: "opc.tcp://plc:4840", reversePort: 4844)
        let result = ConnectionProfileStore.recording(reported, replacing: reverse.id, in: [direct, reverse])
        XCTAssertEqual(result.count, 3)
        let kept = result.first { $0.id == direct.id }
        XCTAssertEqual(kept?.username, "op")
        XCTAssertEqual(kept?.readOnly, true)
        XCTAssertFalse(kept?.isReverse ?? true)
        XCTAssertTrue(result.first?.isReverse ?? false)

        // A second reverse connect updates the reverse entry of that URL.
        let again = ConnectionProfileStore.recording(ConnectionProfile(url: "opc.tcp://plc:4840", reversePort: 4845),
                                                     replacing: nil, in: result)
        XCTAssertEqual(again.count, 3)
        XCTAssertEqual(again.first?.id, result.first?.id)
        XCTAssertEqual(again.first?.reversePort, 4845)
    }

    func test_failure_rejectedConnectionGetsAdviceThatFitsARefusal() {
        let rejected = ConnectionFailure(stage: .connect, message: "BadConnectionRejected (0x80AC0000)")
        XCTAssertEqual(rejected.advice, String(localized: "The server could not be reached or refused the connection. Check the URL, the port, that the server is running and the network (firewall, VPN)."))
        let timeout = ConnectionFailure(stage: .connect, message: "BadTimeout (0x800A0000)")
        XCTAssertEqual(timeout.advice, rejected.advice)
    }

    func test_failure_prefersTheReportedStatusAndKeepsDiagnostics() {
        let failure = ConnectionFailure(stage: .connect, message: "Connection failed (0x80130000)",
                                        status: 0x801F_0000, diagnostics: "  line 1\nline 2 \n")
        XCTAssertEqual(failure.status, 0x801F_0000, "The service's status wins over text in the message")
        XCTAssertEqual(failure.diagnostics, "line 1\nline 2")
        XCTAssertNil(ConnectionFailure(stage: .connect, message: "x", diagnostics: " \n ").diagnostics)
    }

    func test_timeInvalidExplanation_onlyForInvalidDates() {
        XCTAssertNil(ConnectionTrust.timeInvalidExplanation(.valid))
        let expired = ConnectionTrust.timeInvalidExplanation(.expired(at: Date(timeIntervalSince1970: 0)))
        let early = ConnectionTrust.timeInvalidExplanation(.notYetValid(since: Date().addingTimeInterval(86_400)))
        XCTAssertNotNil(expired)
        XCTAssertNotNil(early)
        XCTAssertNotEqual(expired, early)
    }

    func test_trustedCertificateRow_neverClaimsAcceptanceOutsideTheValidity() {
        let past = Date(timeIntervalSince1970: 0)
        let withOverride = TrustedServerCertificatesSection.presentation(.expired(at: past), ignoresTime: true)
        let without = TrustedServerCertificatesSection.presentation(.expired(at: past), ignoresTime: false)
        XCTAssertEqual(withOverride.0, without.0, "A time override from a beta changes nothing")
        XCTAssertEqual(withOverride.1, .red)
    }

    // 2.0: reverse connect and reconnect decisions

    func test_reverseProblem_requiresTheServerUriWhereTheClientNeedsIt() {
        typealias VM = ConnectionViewModel
        XCTAssertNil(VM.reverseProblem(port: 4844, expectedServerUri: "", authType: .anonymous, securityMode: .none))
        XCTAssertNotNil(VM.reverseProblem(port: 0, expectedServerUri: "urn:x", authType: .anonymous, securityMode: .none))
        XCTAssertNotNil(VM.reverseProblem(port: 70_000, expectedServerUri: "urn:x", authType: .anonymous, securityMode: .none))
        XCTAssertNotNil(VM.reverseProblem(port: 4844, expectedServerUri: " ", authType: .userPassword, securityMode: .none),
                        "No user name over None")
        XCTAssertNotNil(VM.reverseProblem(port: 4844, expectedServerUri: "urn:x", authType: .userPassword, securityMode: .none),
                        "Over None the peer reports its URI unchecked: the URI does not make a password safe")
        XCTAssertNil(VM.reverseProblem(port: 4844, expectedServerUri: "urn:x", authType: .anonymous, securityMode: .none))
        XCTAssertNotNil(VM.reverseProblem(port: 4844, expectedServerUri: "", authType: .anonymous, securityMode: .sign),
                        "A secure reverse channel needs the expected server")
        XCTAssertNil(VM.reverseProblem(port: 4844, expectedServerUri: "urn:x", authType: .userPassword, securityMode: .signAndEncrypt))
    }

    func test_reverseSettings_buildClampedParameters() {
        let settings = ConnectionViewModel.ReverseSettings(port: 4844, expectedServerUri: "  urn:x ",
                                                           timeoutSeconds: 1, securityMode: .none)
        XCTAssertEqual(settings.parameters.port, 4844)
        XCTAssertEqual(settings.parameters.expectedServerUri, "urn:x")
        XCTAssertEqual(settings.parameters.timeout, .seconds(ConnectionViewModel.ReverseSettings.timeoutRange.lowerBound))
        XCTAssertTrue(settings.parameters.listenHosts.isEmpty, "Listens on all interfaces")
        var empty = settings
        empty.expectedServerUri = ""
        XCTAssertNil(empty.parameters.expectedServerUri)
    }

    func test_shouldRetryReconnect_onlyForTheSameServerAndLogin() {
        var config = OPCUAClientConfiguration()
        config.authType = .userPassword
        config.username = "op"
        config.password = "pw"
        config.connectTimeout = 5000
        config.sessionTimeout = 60_000
        config.securityMode = .none
        func retry(_ draft: ConnectionViewModel.ConnectionDraft, connected: Bool = false, waiting: Bool = true,
                   liveReverse: OPCUAService.ReverseConnectParameters? = nil, password: String = "pw") -> Bool {
            ConnectionViewModel.shouldRetryReconnect(isConnected: connected, waiting: waiting, liveUrl: "opc.tcp://PLC/",
                                                     liveReverse: liveReverse, config: config, draft: draft,
                                                     password: password)
        }
        XCTAssertTrue(retry(draft()))
        XCTAssertFalse(retry(draft(), connected: true), "A live session is reconnected, not retried")
        XCTAssertFalse(retry(draft(), waiting: false))
        XCTAssertFalse(retry(draft(url: "opc.tcp://other:4840")))
        XCTAssertFalse(retry(draft(user: "admin")), "Another login needs a new session")
        XCTAssertFalse(retry(draft(), password: "new"))

        var reverseDraft = draft()
        let settings = ConnectionViewModel.ReverseSettings(port: 4844, expectedServerUri: "urn:x", timeoutSeconds: 60,
                                                           securityMode: .none)
        reverseDraft.reverse = settings
        XCTAssertTrue(retry(reverseDraft, liveReverse: settings.parameters))
        XCTAssertFalse(retry(reverseDraft), "A forward connection is not the reverse listener")
        XCTAssertFalse(retry(draft(), liveReverse: settings.parameters))
    }

    func test_isSameLiveServer_comparesUrlOrReverseListener() {
        let settings = ConnectionViewModel.ReverseSettings(port: 4844, expectedServerUri: "", timeoutSeconds: 60,
                                                           securityMode: .none)
        XCTAssertTrue(ConnectionViewModel.isSameLiveServer(isConnected: true, liveUrl: "opc.tcp://PLC/", liveReverse: nil,
                                                           draft: draft()))
        XCTAssertFalse(ConnectionViewModel.isSameLiveServer(isConnected: false, liveUrl: "opc.tcp://PLC/", liveReverse: nil,
                                                            draft: draft()))
        XCTAssertFalse(ConnectionViewModel.isSameLiveServer(isConnected: true, liveUrl: "opc.tcp://other", liveReverse: nil,
                                                            draft: draft()))
        var reverseDraft = draft()
        reverseDraft.reverse = settings
        XCTAssertTrue(ConnectionViewModel.isSameLiveServer(isConnected: true, liveUrl: "opc.tcp://PLC/",
                                                           liveReverse: settings.parameters, draft: reverseDraft))
        var otherPort = settings
        otherPort.port = 4845
        XCTAssertFalse(ConnectionViewModel.isSameLiveServer(isConnected: true, liveUrl: "opc.tcp://PLC/",
                                                            liveReverse: otherPort.parameters, draft: reverseDraft))
    }

    // 2.0: connections added in the background

    func test_openRecentServer_addsTheConnectionInTheBackground() {
        let pool = TestEnvironment.pool()
        let navigation = TestEnvironment.navigationState()
        let first = pool.active
        first.viewModel.serverUrl = "opc.tcp://plc:4840"
        first.viewModel.connectionState = .connecting
        defer { first.viewModel.connectionState = .disconnected }
        XCTAssertNil(pool.pendingConnection)

        pool.openRecentServer("opc.tcp://other:4840", asAdditionalConnection: true, navigationState: navigation)
        XCTAssertEqual(pool.connections.count, 2)
        XCTAssertEqual(pool.active.id, first.id, "The visible connection stays until the new one has connected")
        let pending = pool.pendingConnection
        XCTAssertNotNil(pending)
        XCTAssertNotEqual(pending?.id, first.id)
        XCTAssertEqual(navigation.pendingConnectionURL, "opc.tcp://other:4840")

        // A used connection is no longer offered to the dialog.
        pending?.viewModel.connectionState = .connecting
        XCTAssertNil(pool.pendingConnection)
        pending?.viewModel.connectionState = .disconnected

        pool.discardIfUnused(navigationState: navigation)
        XCTAssertEqual(pool.connections.map(\.id), [first.id])
        XCTAssertNil(pool.pendingConnection)
    }

    // 2.0: communication log

    func test_communicationLog_keepsTheNewestLines() {
        typealias Line = CommunicationLogView.Line
        func lines(_ range: Range<Int>) -> [Line] {
            range.map { Line(id: $0, time: Date(), level: .info, category: "Session", message: "m\($0)") }
        }
        let merged = CommunicationLogView.merged(lines(0..<3), adding: lines(3..<6), limit: 4)
        XCTAssertEqual(merged.map(\.id), [2, 3, 4, 5])
        XCTAssertEqual(CommunicationLogView.Level(.warning), .warning)
        XCTAssertEqual(CommunicationLogView.Level(.fatal), .error)
        XCTAssertEqual(CommunicationLogView.Level(.trace), .debug)
        XCTAssertTrue(lines(0..<1)[0].text.contains("Session m0"))
    }
}
