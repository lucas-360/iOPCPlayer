//
//  PowerActivity.swift
//  OPC_player
//
//  App Nap and idle-sleep protection while connections run
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

/// Holds one ProcessInfo activity for the whole app (several connections
/// share it): App Nap would throttle the client threads of a window in the
/// background, idle sleep would cut the connection and leave gaps in the
/// recording.
@MainActor
final class PowerActivityController {
    private var token: (any NSObjectProtocol)?
    private(set) var options: ProcessInfo.ActivityOptions = []

    /// - Parameters:
    ///   - clientAlive: a connection is connected or reconnecting.
    ///   - recording: one of them records to the history.
    ///   - preventSleep: the setting "prevent sleep while recording".
    func update(clientAlive: Bool, recording: Bool, preventSleep: Bool = AppSettings.preventSleepWhileRecording) {
        let wanted = Self.options(clientAlive: clientAlive, recording: recording, preventSleep: preventSleep)
        guard wanted != options else { return }
        if let token { ProcessInfo.processInfo.endActivity(token) }
        token = nil
        options = wanted
        guard !wanted.isEmpty else { return }
        let reason = wanted.contains(.idleSystemSleepDisabled)
            ? String(localized: "Recording OPC UA data")
            : String(localized: "OPC UA connection active")
        token = ProcessInfo.processInfo.beginActivity(options: wanted, reason: reason)
    }

    /// `.userInitiated` would already include idle-sleep prevention, so a
    /// plain connection uses the variant that allows it.
    nonisolated static func options(clientAlive: Bool, recording: Bool, preventSleep: Bool) -> ProcessInfo.ActivityOptions {
        guard clientAlive else { return [] }
        var options: ProcessInfo.ActivityOptions = .userInitiatedAllowingIdleSystemSleep
        if recording && preventSleep { options.insert(.idleSystemSleepDisabled) }
        return options
    }
}
