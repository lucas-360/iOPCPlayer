//
//  WindowCloseGuard.swift
//  OPC_player
//
//  Asks before a test window closes while its run is still going
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit

/// Question shown as a sheet when the window is about to close.
struct WindowCloseQuestion {
    struct Choice {
        let title: String
        var isDestructive = false
        /// Runs before the window closes.
        let action: @MainActor () -> Void
    }

    let title: String
    let message: String
    /// In button order; "Cancel" (keeps the window open) is added last.
    let choices: [Choice]
}

extension View {
    /// `question` is asked when the window's close button or ⌘W is used;
    /// nil lets the window close right away.
    func confirmWindowClose(_ question: @escaping @MainActor () -> WindowCloseQuestion?) -> some View {
        background(WindowCloseProbe(question: question).frame(width: 0, height: 0))
    }
}

/// Zero-size probe that puts a proxy in front of the window's delegate. The
/// proxy only answers `windowShouldClose(_:)`; everything else goes on to
/// SwiftUI's own delegate, so its window management keeps working.
private struct WindowCloseProbe: NSViewRepresentable {
    let question: @MainActor () -> WindowCloseQuestion?

    func makeCoordinator() -> WindowCloseProxy { WindowCloseProxy() }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.proxy = context.coordinator
        context.coordinator.question = question
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        context.coordinator.question = question
    }

    static func dismantleNSView(_ nsView: ProbeView, coordinator: WindowCloseProxy) {
        coordinator.uninstall()
    }

    final class ProbeView: NSView {
        weak var proxy: WindowCloseProxy?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { proxy?.install(on: window) }
        }
    }
}

private final class WindowCloseProxy: NSObject, NSWindowDelegate {
    var question: @MainActor () -> WindowCloseQuestion? = { nil }
    private weak var window: NSWindow?
    // Read in the nonisolated forwarding overrides below; only ever touched
    // on the main thread (AppKit calls window delegates there).
    nonisolated(unsafe) private weak var original: (any NSWindowDelegate)?
    private var closesWithoutAsking = false
    private var isAsking = false

    func install(on window: NSWindow) {
        guard self.window !== window else { return }
        uninstall()
        self.window = window
        original = window.delegate
        window.delegate = self
    }

    func uninstall() {
        if let window, window.delegate === self { window.delegate = original }
        window = nil
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if !closesWithoutAsking, let question = question() {
            ask(question, in: sender)
            return false
        }
        return original?.windowShouldClose?(sender) ?? true
    }

    private func ask(_ question: WindowCloseQuestion, in window: NSWindow) {
        guard !isAsking else { return }
        isAsking = true
        let alert = NSAlert()
        alert.messageText = question.title
        alert.informativeText = question.message
        alert.alertStyle = .warning
        for choice in question.choices {
            let button = alert.addButton(withTitle: choice.title)
            button.hasDestructiveAction = choice.isDestructive
        }
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self, weak window] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isAsking = false
                let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                guard question.choices.indices.contains(index), let window else { return }
                question.choices[index].action()
                self.closesWithoutAsking = true
                window.performClose(nil)
                self.closesWithoutAsking = false
            }
        }
    }

    nonisolated override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (original?.responds(to: aSelector) ?? false)
    }

    nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let original, original.responds(to: aSelector) { return original }
        return super.forwardingTarget(for: aSelector)
    }
}
