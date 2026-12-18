//
//  AppLauncher.swift
//  OPC_player
//
//  Entry point: the full app, or an empty host while unit tests run.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit

/// Under XCTest the app only hosts the test bundle. It then starts an empty
/// app, so no connection pool, iCloud check, database, notification or window
/// runs next to the tests and touches the user's state or skews timings.
@main
enum AppLauncher {
    static func main() {
        if isHostingTests {
            TestHostApp.main()
        } else {
            OPC_playerApp.main()
        }
    }

    /// xcodebuild and Xcode set these for a hosted test run; the class check
    /// covers runners that inject XCTest without the environment.
    nonisolated static var isHostingTests: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
            || NSClassFromString("XCTestCase") != nil
    }
}

/// The empty app that hosts the unit tests: no windows, no app delegate.
struct TestHostApp: App {
    var body: some Scene {
        SwiftUI.Settings { EmptyView() }
    }
}
