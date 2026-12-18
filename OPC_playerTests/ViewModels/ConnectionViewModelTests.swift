//
//  ConnectionViewModelTests.swift
//  OPC_playerTests
//
//  ConnectionViewModel logic without a server: which hosts count as local
//  network (where macOS may silently block the connection, TN3179) and the
//  privacy hint appended to connection errors for them.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Testing
import Foundation
@testable import OPC_player

@Suite("ConnectionViewModel local network")
struct ConnectionViewModelTests {

    @Test("Private, link-local, multicast and mDNS hosts are local network", arguments: [
        "opc.tcp://10.1.2.3:4840",
        "opc.tcp://172.16.0.1:4840",
        "opc.tcp://172.31.255.255",
        "opc.tcp://192.168.0.10:4840",
        "opc.tcp://169.254.1.1:4840",
        "opc.tcp://224.0.0.1:4840",
        "opc.tcp://[fd00::1]:4840",
        "opc.tcp://[fe80::1%25en0]:4840",
        "opc.tcp://[ff02::1]:4840",
        "opc.tcp://[::ffff:192.168.1.5]:4840",
        "opc.tcp://plc.local:4840",
        "opc.tcp://plc.local.:4840",
        "opc.tcp://PLC.LOCAL",
        "  opc.tcp://192.168.0.10:4840  "
    ])
    func localNetworkHosts(_ url: String) {
        #expect(ConnectionViewModel.isLocalNetworkHost(in: url))
    }

    @Test("Public, loopback and unparsable addresses are not", arguments: [
        "opc.tcp://172.32.0.1:4840",
        "opc.tcp://172.15.255.255:4840",
        "opc.tcp://127.0.0.1:4840",
        "opc.tcp://localhost:4840",
        "opc.tcp://[::1]:4840",
        "opc.tcp://[::ffff:8.8.8.8]:4840",
        "opc.tcp://[2001:db8::1]:4840",
        "opc.tcp://example.com:4840",
        "opc.tcp://local-plc.example.com",
        "",
        "192.168.0.10:4840",
        "opc.tcp://"
    ])
    func notLocalNetworkHosts(_ url: String) {
        #expect(!ConnectionViewModel.isLocalNetworkHost(in: url))
    }

    @Test func hint_isAppendedOnlyForLocalNetworkHosts() {
        let message = "Connection refused"
        #expect(ConnectionViewModel.messageWithLocalNetworkHint(message, url: "opc.tcp://example.com:4840") == message)
        #expect(ConnectionViewModel.messageWithLocalNetworkHint(message, url: "opc.tcp://127.0.0.1:4840") == message)

        let local = ConnectionViewModel.messageWithLocalNetworkHint(message, url: "opc.tcp://192.168.0.10:4840")
        #expect(local.hasPrefix(message + "\n\n"), "The original error stays first")
        #expect(local.count > message.count + 2)
        // Same text as the app shows, whatever the test language is.
        let hint = String(localized: "If macOS blocked access to the local network: allow iOPCPlayer in System Settings › Privacy & Security › Local Network.")
        #expect(local == message + "\n\n" + hint)
    }
}
