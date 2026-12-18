//
//  NodeSetDocumentGuard.swift
//  OPC_player
//
//  Document semantics shared by both NodeSet editors: the Save / Don't Save
//  / Cancel question before unsaved changes would be discarded (New, Open,
//  Close, Quit) and the save panel. Modal AppKit dialogs, so the menu
//  commands can use them without a view (also with the editor window
//  closed). Tests replace them through the view models' closures.
//  Author: Lucas Abdulwahed
//

import AppKit
import UniformTypeIdentifiers

enum NodeSetDiscardDecision: Equatable, Sendable {
    case save, discard, cancel
}

struct NodeSetDiscardPrompt: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        case newDocument, open, close, quit
    }

    let documentName: String
    let reason: Reason
    /// Number of documents with unsaved changes (quit with several NodeSets).
    var documentCount = 1
}

@MainActor
enum NodeSetDocumentGuard {

    /// Save / Don't Save / Cancel. Return and Esc work as usual (Save is the
    /// default button, Cancel the cancel button, ⌘D means Don't Save).
    static func ask(_ prompt: NodeSetDiscardPrompt) -> NodeSetDiscardDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        if prompt.documentCount > 1 {
            alert.messageText = String(localized: "Do you want to save the changes to \(prompt.documentCount) NodeSets?")
        } else {
            alert.messageText = String(localized: "Do you want to save the changes to “\(prompt.documentName)”?")
        }
        switch prompt.reason {
        case .newDocument:
            alert.informativeText = String(localized: "Creating a new project replaces the current one. Your changes will be lost if you don't save them.")
        case .open:
            alert.informativeText = String(localized: "Opening a NodeSet replaces the current project. Your changes will be lost if you don't save them.")
        case .close:
            alert.informativeText = String(localized: "Your changes will be lost if you don't save them.")
        case .quit:
            alert.informativeText = String(localized: "Your changes will be lost if you quit without saving them.")
        }
        alert.addButton(withTitle: String(localized: "Save…"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let dontSave = alert.addButton(withTitle: String(localized: "Don't Save"))
        dontSave.keyEquivalent = "d"
        dontSave.keyEquivalentModifierMask = [.command]
        dontSave.hasDestructiveAction = true
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .save
        case .alertThirdButtonReturn: return .discard
        default: return .cancel
        }
    }

    /// Save panel for a NodeSet file; nil when cancelled.
    static func chooseSaveURL(suggestedName: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.xml]
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Ask a question with an OK / Cancel answer (e.g. "save with errors?").
    static func confirm(_ message: String, informative: String, confirmTitle: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = informative
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// UserDefaults key: ask before ⌘S / Save As writes a NodeSet with
    /// validation errors (on by default; the alert's "Don't ask again" turns it off).
    nonisolated static let asksBeforeSavingWithErrorsKey = "nodeSetEditor.askBeforeSavingWithErrors"

    nonisolated static var asksBeforeSavingWithErrors: Bool {
        (UserDefaults.standard.object(forKey: asksBeforeSavingWithErrorsKey) as? NSNumber)?.boolValue ?? true
    }

    /// Problems listed in the question at most; the rest is counted.
    nonisolated static let listedProblems = 8

    /// One line per problem for the question ("ns=1;i=5000: message").
    nonisolated static func problemLines(_ warnings: [NodeSetExportResult.ExportWarning]) -> [String] {
        warnings.filter { $0.severity == .error }.map { warning in
            guard let nodeId = warning.nodeId, !nodeId.isEmpty else { return warning.message }
            return "\(nodeId): \(warning.message)"
        }
    }

    /// The informative text of the question: the first problems, then how
    /// many more there are.
    nonisolated static func problemSummary(_ problems: [String]) -> String {
        var lines = problems.prefix(listedProblems).map { "• \($0)" }
        if problems.count > listedProblems {
            lines.append(String(localized: "… and \(problems.count - listedProblems) more"))
        }
        return lines.joined(separator: "\n")
    }

    /// Save Anyway / Cancel before writing a NodeSet whose validation found
    /// errors (the file will likely not load elsewhere). True = write.
    /// Answers true without asking when the user turned the question off.
    static func confirmSaveWithErrors(documentName: String, problems: [String]) -> Bool {
        guard asksBeforeSavingWithErrors, !problems.isEmpty else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "“\(documentName)” has \(problems.count) validation errors. Save anyway?")
        alert.informativeText = String(localized: "Other tools and servers may refuse to load the file.")
            + "\n\n" + problemSummary(problems)
        alert.addButton(withTitle: String(localized: "Save Anyway"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Don't ask again")
        let answer = alert.runModal() == .alertFirstButtonReturn
        if answer, alert.suppressionButton?.state == .on {
            UserDefaults.standard.set(false, forKey: asksBeforeSavingWithErrorsKey)
        }
        return answer
    }

    /// For `NSApplicationDelegate.applicationShouldTerminate`: asks about
    /// unsaved NodeSets of both editors and returns the reply (Cancel keeps
    /// the app and its connections running). The Professional editor's
    /// recovery copy is removed only after both answers allow quitting, so
    /// Don't Save there followed by Cancel here keeps it.
    static func terminationReply(professional: ProfessionalNodeSetEditorViewModel,
                                 classic: NodeSetEditorViewModel) -> NSApplication.TerminateReply {
        guard professional.confirmTermination(), classic.prepareForTermination() else {
            return .terminateCancel
        }
        professional.finishTermination()
        return .terminateNow
    }

    /// Write `xml` to `url`, with access to a security-scoped URL (file
    /// importer / open panel of an earlier session step).
    nonisolated static func write(_ xml: String, to url: URL) throws {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        try Data(xml.utf8).write(to: url, options: .atomic)
    }
}
