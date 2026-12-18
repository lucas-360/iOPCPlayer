//
//  CloudNodeSetStore.swift
//  OPC_player
//
//  iCloud Drive backed storage for NodeSet projects. We use the
//  ubiquity container (com.apple.developer.ubiquity-container-identifiers)
//  rather than CloudKit so the user sees the NodeSets as plain XML files
//  in iCloud Drive → "iOPCPlayer" and can sync them with their other
//  Macs out of the box.
//
//  Limits (2.0): save only. The menu item appears only when the build carries
//  the iCloud container entitlement and the user is signed in; builds without
//  it (currently all of them) never touch iCloud. Saving never overwrites (a
//  numbered name is used instead) and sign-in changes are followed. Saved
//  files are opened like any other NodeSet (File › Open, iCloud Drive); there
//  is no in-app iCloud browser, so no list/read/delete API is kept here.
//
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Observation
import os

@Observable
@MainActor
final class CloudNodeSetStore {
    static let shared = CloudNodeSetStore()
    private let containerId = "iCloud.com.LucasAapps.iOPCPlayer"
    private let logger = Logger(subsystem: "com.LucasAapps.iOPCPlayer", category: "icloud")

    // Ubiquity container URL resolved OFF the main thread and cached. Apple warns
    // url(forUbiquityContainerIdentifier:) may block for seconds during first
    // provisioning, so it must never be called synchronously on the MainActor.
    // Observed, so menu items gated on `isAvailable` appear once it resolves.
    private var cachedContainerURL: URL?
    @ObservationIgnored private var didResolve = false
    @ObservationIgnored private var isResolving = false

    private init() {
        Task { await refreshAvailability() }
        // Signing in/out of iCloud (or switching accounts) changes the
        // container; re-resolve instead of keeping a stale answer until relaunch.
        Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .NSUbiquityIdentityDidChange) {
                guard let self else { return }
                self.didResolve = false
                self.cachedContainerURL = nil
                await self.refreshAvailability()
            }
        }
    }

    /// Resolve and cache the ubiquity container URL off the main thread.
    /// Idempotent; overlapping calls collapse to a single lookup.
    @discardableResult
    func refreshAvailability() async -> Bool {
        guard !isResolving else { return cachedContainerURL != nil }
        isResolving = true
        let id = containerId
        let url = await Task.detached(priority: .userInitiated) {
            FileManager.default.url(forUbiquityContainerIdentifier: id)
        }.value
        cachedContainerURL = url
        didResolve = true
        isResolving = false
        return url != nil
    }

    enum CloudError: Error, LocalizedError {
        case containerUnavailable
        case write(Error)

        var errorDescription: String? {
            switch self {
            case .containerUnavailable:
                return String(localized: "iCloud Drive is not signed in or the container is not provisioned.")
            case .write(let e): return String(localized: "Could not write to iCloud: \(e.localizedDescription)")
            }
        }
    }

    /// URL of the `Documents/NodeSets` folder inside the app's ubiquity
    /// container. Pure path math on the cached container URL, no I/O; callers
    /// create the folder off-main. Throws while iCloud Drive is disabled or
    /// the container is not (yet) resolved — the cache is primed off-main by
    /// refreshAvailability() (init, app launch, `isAvailable`).
    func nodeSetFolder() throws -> URL {
        guard let base = cachedContainerURL else {
            throw CloudError.containerUnavailable
        }
        return base
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("NodeSets", isDirectory: true)
    }

    /// Cached iCloud availability — never triggers a synchronous ubiquity lookup
    /// on the MainActor. A cold first read may be stale (false) until the off-main
    /// resolve kicked off here (and at init) completes; observers then update.
    var isAvailable: Bool {
        if !didResolve && !isResolving { Task { await refreshAvailability() } }
        return cachedContainerURL != nil
    }

    /// Save the XML payload as `name.xml` inside the iCloud folder. The
    /// file becomes visible as `iCloud Drive › iOPCPlayer › NodeSets`. An
    /// existing file (e.g. written by another Mac) is never replaced unless
    /// `overwrite` is set: "Name 2.xml", "Name 3.xml", … is used instead.
    /// Folder creation and the coordinated write run off the MainActor.
    func save(xml: String, named name: String, overwrite: Bool = false) async throws -> URL {
        let folder = try nodeSetFolder()
        let safeName = Self.safeFileName(name)
        let url: URL
        do {
            url = try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                return try Self.coordinatedWrite(xml, folder: folder, baseName: safeName, overwrite: overwrite)
            }.value
        } catch {
            throw CloudError.write(error)
        }
        logger.info("Saved NodeSet to iCloud: \(url.lastPathComponent, privacy: .public)")
        return url
    }

    /// File name without path separators, colons, control characters or a
    /// leading dot (which would hide the file); never empty.
    nonisolated static func safeFileName(_ name: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\").union(.controlCharacters).union(.newlines)
        var cleaned = String(String.UnicodeScalarView(name.unicodeScalars.map { forbidden.contains($0) ? "_" : $0 }))
            .trimmingCharacters(in: .whitespaces)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.lowercased().hasSuffix(".xml") { cleaned = String(cleaned.dropLast(4)) }
        cleaned = String(cleaned.prefix(200))
        return cleaned.isEmpty ? "Untitled" : cleaned
    }

    /// Picks a free name and writes inside one coordinated access to the
    /// folder, so two Macs can't claim the same name. Blocking; call off the
    /// MainActor only.
    nonisolated private static func coordinatedWrite(_ xml: String, folder: URL, baseName: String,
                                                     overwrite: Bool) throws -> URL {
        var coordinationError: NSError?
        var result: Result<URL, Error> = .failure(CocoaError(.fileWriteUnknown))
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: folder, options: [], error: &coordinationError
        ) { coordinatedFolder in
            var candidate = coordinatedFolder.appendingPathComponent("\(baseName).xml")
            var number = 2
            while !overwrite, FileManager.default.fileExists(atPath: candidate.path) {
                candidate = coordinatedFolder.appendingPathComponent("\(baseName) \(number).xml")
                number += 1
            }
            do {
                try xml.write(to: candidate, atomically: true, encoding: .utf8)
                result = .success(candidate)
            } catch {
                result = .failure(error)
            }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }
}
