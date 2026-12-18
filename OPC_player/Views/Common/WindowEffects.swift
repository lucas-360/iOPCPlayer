//
//  WindowEffects.swift
//  OPC_player
//
//  AppKit bridges that give the window the Tahoe "translucent shell" look:
//  the desktop/wallpaper shows through the Liquid Glass surfaces. We make the
//  hosting NSWindow non-opaque and put a behind-window NSVisualEffectView at the
//  root, so .glassEffect surfaces layered on top read with real depth instead
//  of sitting on flat opaque white.
//
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit

/// A behind-window vibrancy backdrop. `blendingMode = .behindWindow` samples the
/// desktop behind the window, which is what produces the translucency.
struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .underWindowBackground
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = blendingMode
        // Follow the window like system chrome: vibrant when key, dimmed when
        // inactive (respects the system transparency setting).
        v.state = .followsWindowActiveState
        return v
    }

    func updateNSView(_ v: NSVisualEffectView, context: Context) {
        v.material = material
        v.blendingMode = blendingMode
    }
}

/// Reaches the hosting NSWindow and makes it non-opaque with a clear background
/// so the behind-window vibrancy shows through. The window isn't guaranteed to
/// exist on the first pass, so it retries briefly (fixes the intermittent
/// "first launch opaque, relaunch translucent"). The behind-window
/// NSVisualEffectView fills the content, so the cleared background only shows
/// where the vibrancy is.
struct TranslucentWindowConfigurator: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let probe = NSView()
        context.coordinator.configure(from: probe)
        return probe
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // Re-attempt on the next update pass in case the window wasn't ready yet.
        context.coordinator.configure(from: nsView)
    }

    @MainActor
    final class Coordinator {
        private var didConfigure = false
        private var retryTask: Task<Void, Never>?

        /// Retries at most this many times, one short pause apart.
        private static let maxAttempts = 10

        func configure(from view: NSView) {
            guard !didConfigure else { return }
            if let window = view.window {
                apply(to: window)
                return
            }
            guard retryTask == nil else { return }
            // Weak captures: the probe view or coordinator may go away first.
            retryTask = Task { [weak self, weak view] in
                for _ in 0..<Coordinator.maxAttempts {
                    try? await Task.sleep(for: .milliseconds(16))
                    guard !Task.isCancelled, let self, let view else { return }
                    if self.didConfigure { return }
                    if let window = view.window {
                        self.apply(to: window)
                        return
                    }
                }
            }
        }

        private func apply(to window: NSWindow) {
            window.isOpaque = false
            window.backgroundColor = .clear
            didConfigure = true
            retryTask?.cancel()
            retryTask = nil
        }
    }
}

extension View {
    /// Make the window translucent and put a behind-window vibrancy layer at the
    /// root so Liquid Glass surfaces gain depth (desktop shows through).
    func translucentWindowChrome(
        _ material: NSVisualEffectView.Material = .underWindowBackground
    ) -> some View {
        self
            .background(VisualEffectBackground(material: material).ignoresSafeArea())
            .background(TranslucentWindowConfigurator().frame(width: 0, height: 0))
    }
}

/// Remembers the main window so menus and auxiliary windows bring it back to
/// the front instead of opening a second one.
@MainActor
enum MainWindow {
    private static weak var current: NSWindow?
    /// The app's window opener, kept from the first view that registered it,
    /// so AppKit code (Dock reopen, notification clicks) can reopen the main
    /// window after it was closed.
    private static var opener: OpenWindowAction?

    /// The main window is the key window (menu commands act on it directly).
    static var isKey: Bool { current != nil && current === NSApp.keyWindow }

    /// The main window is on screen (not closed, not minimized).
    static var isVisible: Bool { current?.isVisible == true && current?.isMiniaturized == false }

    static func show(using openWindow: OpenWindowAction) {
        opener = opener ?? openWindow
        // While hidden (⌘H) no window is visible: unhide first so the existing
        // main window is found instead of opening another one.
        if NSApp.isHidden { NSApp.unhide(nil) }
        if let window = current, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: OPC_playerApp.mainWindowID)
        }
    }

    /// Fronts or reopens the main window without a view's environment.
    /// False when it cannot (no opener registered yet and no window).
    @discardableResult
    static func show() -> Bool {
        if let opener {
            show(using: opener)
            return true
        }
        guard let window = current else { return false }
        if NSApp.isHidden { NSApp.unhide(nil) }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        return true
    }

    static func registerOpener(_ openWindow: OpenWindowAction) {
        opener = openWindow
    }

    /// Opens or fronts the window scene `id` without a view's environment
    /// (notification clicks). False when no opener is registered yet.
    @discardableResult
    static func openWindow(id: String) -> Bool {
        guard let opener else { return false }
        if NSApp.isHidden { NSApp.unhide(nil) }
        opener(id: id)
        return true
    }

    fileprivate static func register(_ window: NSWindow) {
        current = window
    }
}

/// Zero-size probe in the main window's content that registers its window.
struct MainWindowTracker: NSViewRepresentable {
    func makeNSView(context: Context) -> ProbeView { ProbeView() }
    func updateNSView(_ nsView: ProbeView, context: Context) {}

    final class ProbeView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { MainWindow.register(window) }
        }
    }
}

/// Mirrors unsaved document changes into the window's close button dot
/// (NSWindow.isDocumentEdited), as document-based apps show it.
struct DocumentEditedMirror: NSViewRepresentable {
    let isEdited: Bool

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        let edited = isEdited
        // The view joins its window after the first update.
        DispatchQueue.main.async {
            if let window = nsView.window, window.isDocumentEdited != edited {
                window.isDocumentEdited = edited
            }
        }
    }
}

extension View {
    /// Shows the "unsaved changes" dot in this window's close button.
    func windowDocumentEdited(_ isEdited: Bool) -> some View {
        background(DocumentEditedMirror(isEdited: isEdited).frame(width: 0, height: 0))
    }
}

/// Marks the focused scene as the main window, so menu commands that only
/// make sense there (⌘F Find Node) stay out of the other windows' way.
struct MainSceneFocusKey: FocusedValueKey {
    typealias Value = Bool
}

extension FocusedValues {
    var isMainScene: Bool? {
        get { self[MainSceneFocusKey.self] }
        set { self[MainSceneFocusKey.self] = newValue }
    }
}

/// The key window's identifier, observable for menu commands that depend
/// on which auxiliary window is in front (NSApp.keyWindow is not tracked).
@MainActor
@Observable
final class KeyWindowObserver {
    static let shared = KeyWindowObserver()

    private(set) var keyWindowID: String?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        update()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        })
        // While resigning, the old window may still be key: read on the next turn.
        observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            Task { @MainActor in self?.update() }
        })
    }

    private func update() {
        let id = NSApp.keyWindow?.identifier?.rawValue
        if id != keyWindowID { keyWindowID = id }
    }

    /// The popped-out Data Monitor window is key.
    var isMonitorWindowKey: Bool { Self.isWindow(keyWindowID, ofScene: WindowID.monitor) }

    /// SwiftUI names a scene's windows "<scene id>-AppWindow-<n>".
    nonisolated static func isWindow(_ identifier: String?, ofScene sceneID: String) -> Bool {
        guard let identifier, !sceneID.isEmpty else { return false }
        return identifier == sceneID || identifier.hasPrefix(sceneID + "-")
    }
}

/// What Edit ▸ Find (⌘F) does in the current context (unit tested).
enum FindCommandTarget: Equatable {
    /// Focus the Data Monitor's search field.
    case monitorSearch
    /// Find Node sheet in the main window.
    case globalSearch

    /// nil: the command is disabled (another window owns ⌘F, or nothing to search).
    static func resolve(mainWindowIsKey: Bool, monitorWindowIsKey: Bool, selectedTab: NavigationTab,
                        monitorPoppedOut: Bool, connected: Bool) -> FindCommandTarget? {
        if monitorWindowIsKey { return .monitorSearch }
        guard mainWindowIsKey else { return nil }
        // The tab shows a placeholder while the monitor is popped out.
        if selectedTab == .monitor && !monitorPoppedOut { return .monitorSearch }
        return connected ? .globalSearch : nil
    }
}
