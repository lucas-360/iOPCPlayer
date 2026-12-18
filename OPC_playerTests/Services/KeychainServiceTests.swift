//
//  KeychainServiceTests.swift
//  OPC_playerTests
//
//  Tests for the macOS Keychain-backed credential storage. Every test uses a
//  KeychainService with its own service prefix, so it can neither see nor
//  change the user's saved passwords and certificate paths, and removes its
//  entries afterwards. SecItem calls may block, so the tests run off the
//  main thread like the app's callers.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import XCTest
@testable import OPC_player

final class KeychainServiceTests: XCTestCase {

    private let testServerURL = "opc.tcp://test.local:4840-\(UUID().uuidString)"
    private let testUsername = "kctest-\(UUID().uuidString)"
    private let keychain = KeychainService(servicePrefix: "com.LucasAapps.iOPCPlayerTests.\(UUID().uuidString)")

    override func tearDown() async throws {
        // Best-effort cleanup so a failed test does not litter the Keychain.
        let (keychain, url, user) = (keychain, testServerURL, testUsername)
        await Task.detached {
            try? keychain.deletePassword(for: url, username: user)
            try? keychain.deleteCertificatePath(for: url)
        }.value
        try await super.tearDown()
    }

    // Passwords

    @concurrent func test_savePassword_then_loadPassword_returns_same_value() async throws {
        let pw = "super-secret-\(UUID().uuidString)"

        try keychain.savePassword(pw, for: testServerURL, username: testUsername)
        let loaded = try keychain.loadPassword(for: testServerURL, username: testUsername)

        XCTAssertEqual(loaded, pw, "Loaded password must equal stored password")
    }

    @concurrent func test_savePassword_is_idempotent_overwrites_previous_value() async throws {
        try keychain.savePassword("old", for: testServerURL, username: testUsername)
        try keychain.savePassword("new", for: testServerURL, username: testUsername)

        let loaded = try keychain.loadPassword(for: testServerURL, username: testUsername)
        XCTAssertEqual(loaded, "new", "Re-saving a password must overwrite the previous one")
    }

    @concurrent func test_loadPassword_returns_nil_for_unknown_credentials() async throws {
        let loaded = try keychain.loadPassword(for: "opc.tcp://does-not-exist.local:4840",
                                               username: "ghost-\(UUID().uuidString)")
        XCTAssertNil(loaded)
    }

    @concurrent func test_deletePassword_removes_entry() async throws {
        try keychain.savePassword("erase-me", for: testServerURL, username: testUsername)
        try keychain.deletePassword(for: testServerURL, username: testUsername)

        let loaded = try keychain.loadPassword(for: testServerURL, username: testUsername)
        XCTAssertNil(loaded, "Password must be gone after deletePassword")
    }

    @concurrent func test_deletePassword_does_not_throw_when_entry_missing() async {
        XCTAssertNoThrow(
            try keychain.deletePassword(for: "opc.tcp://unknown.local", username: "nobody-\(UUID().uuidString)"),
            "Deleting a non-existent entry should be idempotent (errSecItemNotFound is fine)")
    }

    @concurrent func test_prefixes_keepTheirPasswordsApart() async throws {
        let other = KeychainService(servicePrefix: "com.LucasAapps.iOPCPlayerTests.\(UUID().uuidString)")
        addTeardownBlock { [testServerURL, testUsername] in
            try? other.deletePassword(for: testServerURL, username: testUsername)
        }
        try keychain.savePassword("mine", for: testServerURL, username: testUsername)
        XCTAssertNil(try other.loadPassword(for: testServerURL, username: testUsername),
                     "Another prefix sees nothing")

        try other.savePassword("theirs", for: testServerURL, username: testUsername)
        XCTAssertEqual(try keychain.loadPassword(for: testServerURL, username: testUsername), "mine")
        try other.deletePassword(for: testServerURL, username: testUsername)
        XCTAssertEqual(try keychain.loadPassword(for: testServerURL, username: testUsername), "mine",
                       "Deleting under one prefix leaves the other's entry")
    }

    // Certificate paths

    @concurrent func test_saveCertificatePath_round_trips() async throws {
        // A missing file can't be bookmarked; the plain path is kept.
        let path = "/tmp/test-cert-\(UUID().uuidString).pem"
        try keychain.saveCertificatePath(path, for: testServerURL)

        let loaded = try keychain.loadCertificatePath(for: testServerURL)
        XCTAssertEqual(loaded, path)
    }

    @concurrent func test_existingCertificateFile_isStoredAsBookmarkAndResolved() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "kc-cert-\(UUID().uuidString).der")
        try Data([0x30, 0x00]).write(to: file)
        let account = "client.cert:\(testServerURL)"
        let keychain = keychain
        addTeardownBlock {
            try? FileManager.default.removeItem(at: file)
            try? keychain.deleteCertificatePath(for: account)
        }
        try keychain.saveCertificatePath(file.path(percentEncoded: false), for: account)

        let loaded = try XCTUnwrap(keychain.loadCertificatePath(for: account))
        XCTAssertEqual(URL(fileURLWithPath: loaded).resolvingSymlinksInPath(), file.resolvingSymlinksInPath())
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: loaded))

        try keychain.deleteCertificatePath(for: account)
        XCTAssertNil(try keychain.loadCertificatePath(for: account))
    }
}
