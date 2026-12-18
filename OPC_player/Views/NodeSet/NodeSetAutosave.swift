//
//  NodeSetAutosave.swift
//  OPC_player
//
//  Crash recovery for the Professional editor: while the project has unsaved
//  changes, a copy (a normal NodeSet2.xml with the project data) is written
//  to the app's Application Support folder at most every 30 seconds. It is
//  removed when the project is saved, discarded or replaced; a copy that is
//  still there at launch means the app ended unexpectedly. Local only.
//  Author: Lucas Abdulwahed
//

import Foundation

enum NodeSetAutosave {

    /// Minimum time between two autosaves (replaceable in tests).
    static var interval: Duration = .seconds(30)

    /// Folder of the autosave copy (replaceable in tests).
    static var directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Autosave", isDirectory: true)
            .appendingPathComponent("NodeSets", isDirectory: true)
    }()

    static var fileURL: URL {
        directory.appendingPathComponent("Professional Project.NodeSet2.xml")
    }

    /// The copy left by a session that ended without saving or discarding.
    static var recoverableFile: URL? {
        FileManager.default.fileExists(atPath: fileURL.path) ? fileURL : nil
    }

    static func write(_ xml: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(xml.utf8).write(to: url, options: .atomic)
    }

    static func remove() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
