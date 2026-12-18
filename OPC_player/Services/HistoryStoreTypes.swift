//
//  HistoryStoreTypes.swift
//  OPC_player
//
//  Value types around the local history database: timestamp encoding,
//  retention policy, errors, health, maintenance results and query filters.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import SQLite3

// Timestamps

/// Fixed-width UTC timestamps with milliseconds, e.g. "2026-10-12T08:15:30.123Z".
/// The fixed width keeps lexicographic order equal to chronological order, so
/// the TEXT columns sort and compare correctly. Rows written before schema v3
/// ("…:30Z", whole seconds) are still parsed and get converted in the background.
nonisolated enum HistoryTimestamp {
    /// 0001-01-01 … 9999-12-31 keeps the four-digit year (and the fixed width).
    private static let minSeconds: Int64 = -62_135_596_800
    private static let maxSeconds: Int64 = 253_402_300_799

    static func string(from date: Date) -> String {
        let (seconds, millis) = split(date)
        let p = civil(seconds)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
                      p.year, p.month, p.day, p.hour, p.minute, p.second, Int32(millis))
    }

    /// SQLite's CURRENT_TIMESTAMP format ("2026-10-12 08:15:30", UTC) for
    /// comparisons with the `created_at` columns.
    static func sqliteString(from date: Date) -> String {
        let p = civil(split(date).seconds)
        return String(format: "%04d-%02d-%02d %02d:%02d:%02d", p.year, p.month, p.day, p.hour, p.minute, p.second)
    }

    /// Milliseconds since 1970, rounded to the nearest millisecond.
    static func milliseconds(_ date: Date) -> Int64 {
        let value = date.timeIntervalSince1970 * 1000
        guard value.isFinite else { return 0 }
        return Int64(max(min(value.rounded(), 9.0e15), -9.0e15))
    }

    /// Parses "YYYY-MM-DDTHH:MM:SS[.fff…][Z|±hh:mm]" and SQLite's
    /// "YYYY-MM-DD HH:MM:SS" (UTC). Nil for anything else.
    static func date(from text: String) -> Date? {
        let u = Array(text.utf8)
        let n = u.count
        guard n >= 19 else { return nil }
        func number(_ from: Int, _ length: Int) -> Int? {
            var value = 0
            for i in from..<(from + length) {
                let c = u[i]
                guard c >= 48, c <= 57 else { return nil }
                value = value * 10 + Int(c - 48)
            }
            return value
        }
        guard let year = number(0, 4), u[4] == UInt8(ascii: "-"),
              let month = number(5, 2), u[7] == UInt8(ascii: "-"),
              let day = number(8, 2), u[10] == UInt8(ascii: "T") || u[10] == UInt8(ascii: " "),
              let hour = number(11, 2), u[13] == UInt8(ascii: ":"),
              let minute = number(14, 2), u[16] == UInt8(ascii: ":"),
              let second = number(17, 2),
              (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 61
        else { return nil }

        var i = 19
        var fraction = 0.0
        if i < n, u[i] == UInt8(ascii: ".") {
            i += 1
            var scale = 0.1
            let start = i
            while i < n, u[i] >= 48, u[i] <= 57 {
                fraction += Double(u[i] - 48) * scale
                scale /= 10
                i += 1
            }
            guard i > start else { return nil }
        }
        var offsetSeconds = 0
        if i < n {
            switch u[i] {
            case UInt8(ascii: "Z"):
                i += 1
            case UInt8(ascii: "+"), UInt8(ascii: "-"):
                let sign = u[i] == UInt8(ascii: "-") ? -1 : 1
                i += 1
                guard i + 2 <= n, let hh = number(i, 2) else { return nil }
                i += 2
                if i < n, u[i] == UInt8(ascii: ":") { i += 1 }
                guard i + 2 <= n, let mm = number(i, 2) else { return nil }
                i += 2
                offsetSeconds = sign * (hh * 3600 + mm * 60)
            default:
                return nil
            }
        }
        guard i == n else { return nil }

        let days = daysFromCivil(year: Int64(year), month: Int64(month), day: Int64(day))
        let seconds = days * 86_400 + Int64(hour * 3600 + minute * 60 + second)
        return Date(timeIntervalSince1970: Double(seconds) - Double(offsetSeconds) + fraction)
    }

    private static func split(_ date: Date) -> (seconds: Int64, millis: Int64) {
        let ms = milliseconds(date)
        var seconds = ms / 1000
        var millis = ms % 1000
        if millis < 0 { seconds -= 1; millis += 1000 }
        return (min(max(seconds, minSeconds), maxSeconds), millis)
    }

    // Proleptic Gregorian calendar arithmetic (H. Hinnant's algorithms):
    // exact for every year, unlike timegm/gmtime before 1900.

    private static func daysFromCivil(year: Int64, month: Int64, day: Int64) -> Int64 {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    private struct CivilTime {
        let year, month, day, hour, minute, second: Int32
    }

    private static func civil(_ seconds: Int64) -> CivilTime {
        var days = seconds / 86_400
        var rest = seconds % 86_400
        if rest < 0 { rest += 86_400; days -= 1 }
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let mp = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return CivilTime(year: Int32(year), month: Int32(month), day: Int32(day),
                         hour: Int32(rest / 3600), minute: Int32(rest % 3600 / 60), second: Int32(rest % 60))
    }
}

// Errors

/// Why a database operation failed, mapped from SQLite result codes so the UI
/// can say "disk full" instead of a generic failure.
nonisolated enum DatabaseError: Error, LocalizedError, Sendable, Equatable {
    case notOpen(String)
    case diskFull
    case readOnly
    case io(String)
    case corrupt(String)
    case busy
    /// A backup opened for viewing; it is never written.
    case archiveIsReadOnly
    /// The operation needs every recording to be stopped first.
    case recordingActive
    /// A recorded connection is still open; its record would point into
    /// the replaced file, and its disconnect would wait for the rebuild.
    case connectionOpen
    case lowDiskSpace(availableBytes: Int64, requiredBytes: Int64)
    /// Written by a newer app version.
    case incompatibleVersion(Int32)
    case notAHistoryDatabase
    case file(String)
    case sqlite(code: Int32, message: String)

    init(code: Int32, message: String) {
        switch code & 0xFF {
        case SQLITE_FULL: self = .diskFull
        case SQLITE_READONLY: self = .readOnly
        case SQLITE_IOERR: self = .io(message)
        case SQLITE_CORRUPT, SQLITE_NOTADB: self = .corrupt(message)
        case SQLITE_BUSY, SQLITE_LOCKED: self = .busy
        case SQLITE_CANTOPEN: self = .notOpen(message)
        default: self = .sqlite(code: code, message: message)
        }
    }

    var errorDescription: String? {
        switch self {
        case .notOpen(let message):
            return String(localized: "The history database could not be opened: \(message)")
        case .diskFull:
            return String(localized: "The disk is full. Free up space or delete old sessions.")
        case .readOnly:
            return String(localized: "The history database is read-only.")
        case .io(let message):
            return String(localized: "The history database could not be read or written: \(message)")
        case .corrupt(let message):
            return String(localized: "The file is damaged or is not a database: \(message)")
        case .busy:
            return String(localized: "The history database is busy. Try again in a moment.")
        case .archiveIsReadOnly:
            return String(localized: "An opened backup can only be viewed, not changed.")
        case .recordingActive:
            return String(localized: "Stop all recordings first.")
        case .connectionOpen:
            return String(localized: "Disconnect from all servers first.")
        case .lowDiskSpace(let available, let required):
            let availableText = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
            let requiredText = ByteCountFormatter.string(fromByteCount: required, countStyle: .file)
            return String(localized: "Not enough free disk space: \(availableText) available, \(requiredText) needed.")
        case .incompatibleVersion(let version):
            return String(localized: "The database was written by a newer version of iOPCPlayer (schema \(version)).")
        case .notAHistoryDatabase:
            return String(localized: "The file is not an iOPCPlayer history database.")
        case .file(let message):
            return message
        case .sqlite(let code, let message):
            return String(localized: "Database error \(code): \(message)")
        }
    }
}

/// Write problems of the database, shown by the history views.
nonisolated struct DatabaseHealth: Sendable, Equatable {
    var lastError: DatabaseError?
    var lastErrorAt: Date?
    /// Writes that failed since the last successful one.
    var consecutiveFailures = 0
    /// Data changes and events are not stored while free space is too low.
    var recordingPausedForDiskSpace = false
    var availableDiskBytes: Int64?
    /// Data changes/events dropped while recording was paused.
    var droppedRows = 0

    var hasProblem: Bool { recordingPausedForDiskSpace || consecutiveFailures > 0 }
}

// Retention

/// Automatic cleanup of the local history. Stored in UserDefaults; the keys
/// are the contract with the Settings UI.
nonisolated struct HistoryRetentionPolicy: Sendable, Equatable {
    enum Keys {
        static let automatic = "history.retention.automatic"
        static let maxAgeDays = "history.retention.maxAgeDays"
        static let maxSizeMB = "history.retention.maxSizeMB"
        static let minFreeDiskMB = "history.retention.minFreeDiskMB"
    }

    /// Generous by default: upgrading users must not lose recent history;
    /// the size limit is what protects the disk.
    static let defaultMaxAgeDays = 90
    static let defaultMaxSizeMB = 4096
    static let defaultMinFreeDiskMB = 2048

    /// Run the cleanup at launch and every hour.
    var automatic = true
    /// Sessions that ended longer ago are deleted; 0 keeps everything.
    var maxAgeDays = Self.defaultMaxAgeDays
    /// Oldest sessions are deleted above this size; 0 = no limit.
    var maxSizeMB = Self.defaultMaxSizeMB
    /// Recording of data changes and events pauses below this free space; 0 = off.
    var minFreeDiskMB = Self.defaultMinFreeDiskMB

    var maxSizeBytes: Int64 { Int64(max(maxSizeMB, 0)) * 1_048_576 }
    var minFreeDiskBytes: Int64 { Int64(max(minFreeDiskMB, 0)) * 1_048_576 }

    static func load(from defaults: UserDefaults = .standard) -> HistoryRetentionPolicy {
        var policy = HistoryRetentionPolicy()
        if defaults.object(forKey: Keys.automatic) != nil { policy.automatic = defaults.bool(forKey: Keys.automatic) }
        if defaults.object(forKey: Keys.maxAgeDays) != nil { policy.maxAgeDays = max(defaults.integer(forKey: Keys.maxAgeDays), 0) }
        if defaults.object(forKey: Keys.maxSizeMB) != nil { policy.maxSizeMB = max(defaults.integer(forKey: Keys.maxSizeMB), 0) }
        if defaults.object(forKey: Keys.minFreeDiskMB) != nil { policy.minFreeDiskMB = max(defaults.integer(forKey: Keys.minFreeDiskMB), 0) }
        return policy
    }

    /// A history carried over from 1.x (which never deleted on its own) keeps
    /// everything: the automatic cleanup is stored as off until the user
    /// turns it on. A choice the user already made is left alone; new
    /// installs keep the defaults above.
    static func keepEverythingAfterUpgrade(in defaults: UserDefaults) {
        guard defaults.object(forKey: Keys.automatic) == nil else { return }
        defaults.set(false, forKey: Keys.automatic)
    }

    /// A 1.x backup restored by the user: the next cleanup would delete
    /// the history just brought back (its sessions are old by nature), so
    /// the automatic cleanup goes off even if it was switched on. Returns
    /// true when it was on, so the user can be told.
    @discardableResult
    static func keepEverythingAfterRestore(in defaults: UserDefaults) -> Bool {
        let wasOn = load(from: defaults).automatic
        defaults.set(false, forKey: Keys.automatic)
        return wasOn
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(automatic, forKey: Keys.automatic)
        defaults.set(maxAgeDays, forKey: Keys.maxAgeDays)
        defaults.set(maxSizeMB, forKey: Keys.maxSizeMB)
        defaults.set(minFreeDiskMB, forKey: Keys.minFreeDiskMB)
    }
}

/// Outcome of replacing the history with a backup.
nonisolated struct RestoreResult: Sendable, Equatable {
    /// Where the history that was replaced was saved.
    var safetyCopy: URL
    /// The backup came from 1.x and the automatic cleanup, which was on,
    /// was turned off to keep it.
    var automaticCleanupTurnedOff = false
}

/// Outcome of a cleanup, for "N sessions, M entries deleted".
nonisolated struct PurgeResult: Sendable, Equatable {
    var sessionsDeleted = 0
    var rowsDeleted = 0
    var bytesBefore: Int64 = 0
    var bytesAfter: Int64 = 0
    /// False when the cleanup stopped on a database error.
    var completed = true
    /// The size limit can't be reached by deleting recordings (method
    /// calls, writes and notes of running sessions, connection records take
    /// the space); recordings were kept.
    var limitUnreachable = false
    /// Nothing was done because another cleanup was already running (the
    /// automatic one, or one started in another window).
    var skippedBusy = false

    /// What to tell the user after a cleanup they started.
    enum Outcome: Sendable, Equatable {
        /// Nothing done because another cleanup was running.
        case skippedBusy
        /// Done, or partly done before another cleanup took over (what was
        /// deleted is reported).
        case finished
        /// Stopped on a database error.
        case failed
    }

    var outcome: Outcome {
        if skippedBusy { return sessionsDeleted > 0 || rowsDeleted > 0 ? .finished : .skippedBusy }
        return completed ? .finished : .failed
    }

    static func + (lhs: PurgeResult, rhs: PurgeResult) -> PurgeResult {
        PurgeResult(sessionsDeleted: lhs.sessionsDeleted + rhs.sessionsDeleted,
                    rowsDeleted: lhs.rowsDeleted + rhs.rowsDeleted,
                    bytesBefore: lhs.bytesBefore, bytesAfter: rhs.bytesAfter,
                    completed: lhs.completed && rhs.completed,
                    limitUnreachable: lhs.limitUnreachable || rhs.limitUnreachable,
                    skippedBusy: lhs.skippedBusy || rhs.skippedBusy)
    }
}

// Optimize

/// What "Optimize" will do, for the confirmation dialog.
nonisolated struct OptimizationPlan: Sendable, Equatable {
    enum Mode: Sendable, Equatable {
        /// Free pages are returned in small steps; recording continues.
        case incremental
        /// One-time full rebuild (VACUUM), also enables incremental mode.
        case rebuild
    }

    let mode: Mode
    let fileBytes: Int64
    let usedBytes: Int64
    let reclaimableBytes: Int64
    let requiredFreeBytes: Int64
    let availableBytes: Int64?
    let activeRecordings: Int
    /// Recorded connections whose record is still open.
    var openConnections = 0

    /// Why the optimization can't run now; nil when it can.
    var blockingReason: DatabaseError? {
        if mode == .rebuild && activeRecordings > 0 { return .recordingActive }
        if mode == .rebuild && openConnections > 0 { return .connectionOpen }
        if let availableBytes, availableBytes < requiredFreeBytes {
            return .lowDiskSpace(availableBytes: availableBytes, requiredBytes: requiredFreeBytes)
        }
        return nil
    }
}

nonisolated struct OptimizationResult: Sendable, Equatable {
    let bytesBefore: Int64
    let bytesAfter: Int64
}

// Queries

/// Position in a session timeline: rows sort by (local time, kind rank, id).
nonisolated struct SessionTimelineCursor: Sendable, Equatable, Hashable {
    let timestamp: String
    let rank: Int
    let id: Int64
}

/// Filters of the Local DB tables.
nonisolated struct LocalHistoryFilter: Sendable, Equatable {
    var search = ""
    var endpointUrl: String?
    var nodeId: String?
    var from: Date?
    var to: Date?
}

/// Keyset position in a Local DB table. The tables list rows in the order
/// they were received (id), not by the server's timestamp.
nonisolated struct LocalHistoryCursor: Sendable, Equatable {
    let id: Int
}

/// Why a session's connection record was closed (connection_history.status).
nonisolated enum SessionEndReason: String, Sendable {
    case ended
    case disconnected
    /// Only the recording stopped; the connection record stays open.
    case recordingStopped = "recording_stopped"
    case connectionLost = "lost"

    /// False when the connection outlives the session.
    var endsConnection: Bool { self != .recordingStopped }
}
