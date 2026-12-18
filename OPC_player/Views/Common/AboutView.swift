//
//  AboutView.swift
//  OPC_player
//
//  About view with author info, licenses, dependencies, and build information
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit

struct AboutView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab = 0
    @State private var databaseStats: DatabaseStats?
    /// Progress of Optimize (shared button with Settings ▸ History).
    @State private var historyActivity = HistoryActivity()

    /// Sections of the window, chosen in the header.
    private enum Section: Int, CaseIterable, Identifiable {
        case about, dependencies, licenses, buildInfo, storage

        var id: Int { rawValue }

        var title: LocalizedStringKey {
            switch self {
            case .about: "About"
            case .dependencies: "Dependencies"
            case .licenses: "Licenses"
            case .buildInfo: "Build Info"
            case .storage: "Storage"
            }
        }

        var symbol: String {
            switch self {
            case .about: "info.circle"
            case .dependencies: "shippingbox"
            case .licenses: "doc.text"
            case .buildInfo: "hammer"
            case .storage: "internaldrive"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Section picker instead of a tab bar: the window toolbar folded
            // the tabs into an overflow menu. The window's own close button,
            // Esc and ⌘W close it, so there is no extra title or close row.
            HStack(spacing: DesignTokens.Spacing.md) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)

                // Titles while they fit, symbols alone in a narrow window.
                ViewThatFits(in: .horizontal) {
                    sectionPicker(showsTitles: true)
                    sectionPicker(showsTitles: false)
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.sm)
            .liquidGlassBackground(.toolbar, in: Rectangle())
            .background {
                // Esc closes the window; never a focus stop of its own.
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .focusable(false)
                    .allowsHitTesting(false)
                    .opacity(0)
                    .accessibilityHidden(true)
            }

            Divider()

            Group {
                switch Section(rawValue: selectedTab) ?? .about {
                case .about: generalInfo
                case .dependencies: dependenciesView
                case .licenses: licensesView
                case .buildInfo: buildInfoView
                case .storage: storageView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 550, minHeight: 480)
        .task {
            databaseStats = await DatabaseManager.shared.getDatabaseStats()
        }
    }

    // General Info

    /// Intended use: a test and diagnostics tool (shared text, see IntendedUseNotice.swift).
    private var intendedUseNotice: some View {
        IntendedUseNoticeContent()
            .padding(DesignTokens.Spacing.md)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                    .strokeBorder(Color.orange.opacity(0.35), lineWidth: 0.5)
            )
            .padding(.horizontal, DesignTokens.Spacing.lg)
    }

    private func sectionPicker(showsTitles: Bool) -> some View {
        Picker("Section", selection: $selectedTab) {
            ForEach(Section.allCases) { section in
                Group {
                    if showsTitles {
                        Text(section.title)
                    } else {
                        Image(systemName: section.symbol)
                            .accessibilityLabel(Text(section.title))
                    }
                }
                .help(Text(section.title))
                .tag(section.rawValue)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    private var generalInfo: some View {
        ScrollView {
            VStack(spacing: DesignTokens.Spacing.xxl) {
                // App Icon and Title
                VStack(spacing: DesignTokens.Spacing.md) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 96, height: 96)

                    Text("iOPCPlayer")
                        .font(.title2)
                        .fontWeight(.bold)

                    Text("Version \(AppInfo.version) (\(AppInfo.build))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, DesignTokens.Spacing.md)
                        .padding(.vertical, DesignTokens.Spacing.xs)
                        .background(Color.secondary.opacity(0.08))
                        .clipShape(Capsule())
                }
                .padding(.top, DesignTokens.Spacing.lg)

                // Description
                Text("A professional OPC UA client for macOS featuring real-time data monitoring, node browsing, subscription management, and NodeSet XML editing, built with SwiftUI and a high-performance C++ backend powered by open62541.")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .padding(.horizontal, DesignTokens.Spacing.xxl)

                intendedUseNotice

                // Author card
                HStack(spacing: DesignTokens.Spacing.md) {
                    ZStack {
                        Circle()
                            .fill(Color.blue.opacity(0.12))
                            .frame(width: 40, height: 40)

                        Image(systemName: "person.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.blue)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Created by")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Text("Lucas Abdulwahed")
                            .font(.subheadline)
                            .fontWeight(.semibold)
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 2) {
                        Text("© 2024 – 2026")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        Text("MIT License")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(DesignTokens.Spacing.md)
                .liquidGlassBackground(.card)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                        .strokeBorder(Color.primary.opacity(0.05), lineWidth: 0.5)
                )
                .padding(.horizontal, DesignTokens.Spacing.lg)

                // The story behind the app
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        Image(systemName: "book.closed")
                            .foregroundStyle(.blue)
                        Text("Why this app exists")
                            .font(.subheadline)
                            .fontWeight(.semibold)
                    }

                    Text("I work on many software and PLC automation projects, and I kept needing a proper OPC UA client and NodeSet tool on the Mac. I couldn't find one that did what I needed on macOS, so in 2024 I started building my own. iOPCPlayer grew out of that real, daily need: connect to servers, model and simulate NodeSets, and test everything end-to-end, natively on macOS.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(DesignTokens.Spacing.md)
                .liquidGlassBackground(.card)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                        .strokeBorder(Color.primary.opacity(0.05), lineWidth: 0.5)
                )
                .padding(.horizontal, DesignTokens.Spacing.lg)

                // Features Grid
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    Text("FEATURES")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .tracking(0.5)
                        .padding(.horizontal, DesignTokens.Spacing.lg)

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                        FeatureTag(icon: "network", text: "Server Discovery")
                        FeatureTag(icon: "folder.badge.gearshape", text: "Node Browsing")
                        FeatureTag(icon: "doc.text", text: "Attribute R/W")
                        FeatureTag(icon: "function", text: "Method Calling")
                        FeatureTag(icon: "chart.line.uptrend.xyaxis", text: "Data Monitoring")
                        FeatureTag(icon: "bell", text: "Subscriptions & Events")
                        FeatureTag(icon: "lock.shield", text: "Sign & Encrypt")
                        FeatureTag(icon: "doc.badge.plus", text: "NodeSet Import/Export")
                        FeatureTag(icon: "cube.transparent.fill", text: "NodeSet Editor")
                        FeatureTag(icon: "clock.arrow.circlepath", text: "History Tracking")
                        FeatureTag(icon: "server.rack", text: "Several Servers at Once")
                        FeatureTag(icon: "play.circle", text: "Simulation Server")
                        FeatureTag(icon: "tablecells", text: "Data Points Explorer")
                        FeatureTag(icon: "speedometer", text: "Performance & Stress Tests")
                        FeatureTag(icon: "bell.badge", text: "Alarm Notifications")
                        FeatureTag(icon: "checkmark.shield", text: "Certificate Management")
                    }
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                }
            }
            .padding(.bottom, DesignTokens.Spacing.lg)
        }
    }

    // Dependencies

    private var dependenciesView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                DependencyCard(
                    name: "open62541",
                    version: "1.4.13",
                    description: "Open source OPC UA stack implementation.",
                    license: "MPL-2.0",
                    url: "https://open62541.org",
                    features: [
                        "Full OPC UA stack",
                        "Client/server support",
                        "Subscriptions & events"
                    ]
                )

                DependencyCard(
                    name: "SQLite",
                    version: "3.x (System)",
                    description: "Embedded SQL database engine.",
                    license: "Public Domain",
                    url: "https://sqlite.org",
                    features: [
                        "Local persistence",
                        "History storage"
                    ]
                )

                GroupBox("System Frameworks") {
                    VStack(alignment: .leading, spacing: 6) {
                        FrameworkRow(name: "SwiftUI", description: "UI framework with glass materials")
                        FrameworkRow(name: "Foundation", description: "Core utilities")
                        FrameworkRow(name: "Combine", description: "Reactive data bindings")
                        FrameworkRow(name: "Charts", description: "Data visualization")
                        FrameworkRow(name: "SQLite3", description: "Local persistence")
                    }
                }
            }
            .padding()
        }
    }

    // Licenses

    private var licensesView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("iOPCPlayer is © 2024 – 2026 Lucas Abdulwahed, released under the MIT License. The third-party components listed below are statically or dynamically linked or otherwise used by the application; their respective open-source notices apply and are reproduced here as required by their licenses.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 4)

                GroupBox("iOPCPlayer: MIT License") {
                    Text("""
Copyright © 2024 – 2026 Lucas Abdulwahed

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the “Software”), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED “AS IS”, WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

The open-source components listed below remain under their own licenses; nothing in this notice restricts your rights under those licenses with respect to those components.
""")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // OPC UA stack

                NoticeRow(
                    title: "open62541 v1.4.13",
                    license: "MPL-2.0",
                    detail: "Mozilla Public License 2.0 © 2014 – 2024 the open62541 authors. Statically linked C OPC UA stack providing client services, subscriptions, events, encryption interface, and NodeSet handling.",
                    url: "https://open62541.org",
                    sourceNote: "Source code: open62541 1.4.13 as released, plus small macOS fixes that are published in the patches folder of the iOPCPlayer source code.",
                    sourceLinks: [BundledLicense.open62541Source, BundledLicense.open62541Changes],
                    fullLicense: .mpl2
                )

                NoticeRow(
                    title: "Mbed TLS 3.x",
                    license: "Apache-2.0",
                    detail: "Apache License 2.0 © The Mbed TLS Contributors. Provides TLS / X.509 / cryptography primitives used by open62541 for OPC UA Sign and Sign & Encrypt security modes (Basic256Sha256, Aes128, Aes256).",
                    url: "https://www.trustedfirmware.org/projects/mbed-tls/",
                    fullLicense: .apache2
                )

                // open62541 bundled dependencies

                NoticeRow(
                    title: "PCG Random",
                    license: "Apache-2.0 / MIT",
                    detail: "Melissa O’Neill’s PCG random number generator, bundled in open62541/deps. Used internally for protocol nonces.",
                    url: "https://www.pcg-random.org"
                )

                NoticeRow(
                    title: "queue.h (BSD)",
                    license: "BSD-3-Clause",
                    detail: "FreeBSD-derived sys/queue.h used by open62541 internals. © The Regents of the University of California.",
                    url: "https://www.freebsd.org"
                )

                NoticeRow(
                    title: "base64 codec",
                    license: "BSD-2-Clause",
                    detail: "Public-domain / BSD base64 implementation bundled in open62541/deps.",
                    url: nil
                )

                // Apple-provided

                NoticeRow(
                    title: "Apple SDKs (SwiftUI, Foundation, Combine, Charts)",
                    license: "Apple SDK License",
                    detail: "Used as the macOS Tahoe UI layer (Liquid Glass), reactive bindings, and data visualisation. Provided under the Apple Developer Program License Agreement.",
                    url: "https://developer.apple.com/terms/"
                )

                NoticeRow(
                    title: "Apple Security & CommonCrypto",
                    license: "Apple SDK License",
                    detail: "Used for Keychain-backed credential storage (kSecClassInternetPassword), trust list, and SHA-256 anonymisation of stored usernames.",
                    url: "https://developer.apple.com/documentation/security"
                )

                NoticeRow(
                    title: "SQLite 3",
                    license: "Public Domain",
                    detail: "Embedded SQL database used for local history, events, and connection-statistics persistence. All code and documentation dedicated to the public domain.",
                    url: "https://sqlite.org"
                )

                // Toolchain

                NoticeRow(
                    title: "Swift 6 Standard Library & Runtime",
                    license: "Apache-2.0 with Runtime Library Exception",
                    detail: "© Apple Inc. and the Swift project authors. Distributed as part of Xcode 27.",
                    url: "https://swift.org/LICENSE.txt"
                )

                NoticeRow(
                    title: "LLVM libc++",
                    license: "Apache-2.0 with LLVM Exception",
                    detail: "C++ standard library used by the C++ OPC UA layer and the Objective-C++ bridge. © LLVM Project contributors.",
                    url: "https://libcxx.llvm.org"
                )

                NoticeRow(
                    title: "POSIX Threads (pthread)",
                    license: "System",
                    detail: "POSIX threading API used by the C++ background worker.",
                    url: nil
                )

                // Specifications

                NoticeRow(
                    title: "OPC UA Specification",
                    license: "OPC Foundation",
                    detail: "© OPC Foundation. NodeSet2 XML schema (Part 6) and information model concepts implemented in the NodeSet Editor and Exporter.",
                    url: "https://opcfoundation.org/about/opc-technologies/opc-ua/"
                )

                Text("OPC UA is a trademark of the OPC Foundation. iOPCPlayer is not affiliated with or endorsed by the OPC Foundation.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 6)

                Text("If a component is missing from this list please open an issue so it can be added. No usage data, telemetry, or analytics is collected by iOPCPlayer itself.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 4)
            }
            .padding()
        }
    }

    // Build Info

    private var buildInfoView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                GroupBox("Application") {
                    Grid(alignment: .leading, verticalSpacing: 6) {
                        buildInfoRow("Bundle ID", AppInfo.bundleId)
                        buildInfoRow("Version", "\(AppInfo.version) (\(AppInfo.build))")
                    }
                }

                GroupBox("Platform") {
                    Grid(alignment: .leading, verticalSpacing: 6) {
                        buildInfoRow("Target", localized: "macOS 26.0 (Tahoe) or later")
                        buildInfoRow("Built with", "Xcode 27 · macOS 27 SDK")
                        buildInfoRow("Architecture", "arm64 (Apple Silicon)")
                        buildInfoRow("Design", "Liquid Glass")
                        buildInfoRow("App Sandbox", localized: "Enabled")
                        buildInfoRow("Hardened Runtime", localized: "Enabled")
                    }
                }

                GroupBox("Languages") {
                    Grid(alignment: .leading, verticalSpacing: 6) {
                        buildInfoRow("Swift", localized: "6 (strict concurrency)")
                        buildInfoRow("C++", "C++26")
                        buildInfoRow("ObjC++", localized: "Bridge layer (ARC)")
                    }
                }

                GroupBox("Dependencies") {
                    Grid(alignment: .leading, verticalSpacing: 6) {
                        buildInfoRow("open62541", localized: Self.staticallyLinked("1.4.13"))
                        buildInfoRow("mbedTLS", localized: Self.staticallyLinked("3.x"))
                        buildInfoRow("SQLite", localized: "System")
                        buildInfoRow("Security / CommonCrypto", localized: "System")
                    }
                }

                GroupBox("Security") {
                    Grid(alignment: .leading, verticalSpacing: 6) {
                        buildInfoRow("Credentials", localized: "macOS Keychain")
                        buildInfoRow("Encryption", localized: "mbedTLS (Sign / Sign & Encrypt)")
                        buildInfoRow("PrivacyInfo", localized: "Manifest included")
                    }
                }
            }
            .padding()
        }
    }

    // Storage

    /// Overview plus Optimize (the shared button: plan, confirmation,
    /// progress); retention, cleanup and backup live in Settings ▸ History.
    private var storageView: some View {
        // Scrolls like the other sections when the window is small.
        ScrollView {
        VStack(spacing: 12) {
            if let stats = databaseStats {
                GroupBox("Local History") {
                    Grid(alignment: .leading, verticalSpacing: 8) {
                        storageRow("Sessions", icon: "list.bullet.rectangle", value: "\(stats.sessionCount)")
                        storageRow("Events", icon: "bell", value: "\(stats.eventCount)")
                        storageRow("Data Changes", icon: "chart.line.uptrend.xyaxis", value: "\(stats.dataChangeCount)")
                        storageRow("Connections", icon: "network", value: "\(stats.connectionCount)")
                        Divider()
                        storageRow("Size on disk", icon: "internaldrive", value: stats.fileSizeFormatted)
                    }
                }

                GroupBox("Location") {
                    HStack {
                        Text(stats.databasePath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer()

                        Button("Reveal") {
                            NSWorkspace.shared.selectFile(stats.databasePath, inFileViewerRootedAtPath: "")
                        }
                        .controlSize(.small)
                    }
                }

                HStack {
                    DatabaseOptimizeButton(activity: historyActivity, onFinished: reloadDatabaseStats)
                        .controlSize(.small)
                    Spacer()
                }
                HistoryActivityBar(activity: historyActivity)

                HStack {
                    Text("Retention, cleanup and backup are in Settings ▸ History.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    SettingsLink {
                        Text("History Settings…")
                    }
                    .controlSize(.small)
                }
            } else {
                ProgressView()
            }
        }
        .padding()
        }
    }

    /// "1.4.13 (static)", translated like the other build values.
    private static func staticallyLinked(_ version: String) -> LocalizedStringKey {
        "\(version) (static)"
    }

    private func reloadDatabaseStats() {
        Task { databaseStats = await DatabaseManager.shared.getDatabaseStats() }
    }

    private func storageRow(_ label: LocalizedStringKey, icon: String, value: String) -> some View {
        GridRow {
            Label(label, systemImage: icon)
            Spacer()
            Text(verbatim: value)
                .fontWeight(.medium)
        }
    }

    /// Value is a proper name or number (shown as is).
    private func buildInfoRow(_ label: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Text(verbatim: value)
                .font(.subheadline)
                .fontWeight(.medium)
        }
    }

    /// Value is translatable text.
    private func buildInfoRow(_ label: LocalizedStringKey, localized value: LocalizedStringKey) -> some View {
        GridRow {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.subheadline)
                .fontWeight(.medium)
        }
    }
}

// Supporting Views

struct FeatureTag: View {
    let icon: String
    let text: LocalizedStringKey

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs + 2) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(Color.accentColor)

            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm + 2)
        .padding(.vertical, DesignTokens.Spacing.xs + 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.sm))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.sm)
                .strokeBorder(Color.primary.opacity(0.04), lineWidth: 0.5)
        )
    }
}

struct DependencyCard: View {
    let name: String
    let version: String
    let description: LocalizedStringKey
    let license: String
    let url: String
    let features: [LocalizedStringKey]

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(name)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Text(version)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(license)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.regularMaterial)
                        .clipShape(Capsule())
                }

                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 12) {
                    ForEach(features.indices, id: \.self) { index in
                        HStack(spacing: 2) {
                            Image(systemName: "checkmark")
                                .font(.caption2)
                                .foregroundStyle(.green)
                                .accessibilityHidden(true)
                            Text(features[index])
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}

/// Full license texts shipped in the app bundle (Apache 2.0 §4(a) asks for
/// a copy of the license; MPL 2.0 §3.2 for where the source is available).
enum BundledLicense: String, CaseIterable {
    case apache2 = "Apache-2.0"
    case mpl2 = "MPL-2.0"

    static let open62541Source = "https://github.com/open62541/open62541/tree/v1.4.13"
    static let open62541Changes = "https://gitlab.com/Lucas_360/iOPCPlayer/-/tree/main/patches"

    /// The license text, nil only if the resource is missing from the bundle.
    var text: String? {
        let bundle = Bundle.main
        guard let url = bundle.url(forResource: rawValue, withExtension: "txt")
            ?? bundle.url(forResource: rawValue, withExtension: "txt", subdirectory: "Licenses") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}

struct NoticeRow: View {
    let title: String
    let license: String
    let detail: LocalizedStringKey
    let url: String?
    /// Where the source code of the component is available.
    var sourceNote: LocalizedStringKey?
    var sourceLinks: [String] = []
    /// Shown in full, collapsed until opened.
    var fullLicense: BundledLicense?

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(title)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Spacer()
                    Text(license)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.regularMaterial)
                        .clipShape(Capsule())
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let urlString = url, let url = URL(string: urlString) {
                    Link(urlString, destination: url)
                        .font(.caption2)
                }
                if let sourceNote {
                    Text(sourceNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(sourceLinks, id: \.self) { urlString in
                    if let url = URL(string: urlString) {
                        Link(urlString, destination: url)
                            .font(.caption2)
                    }
                }
                if let fullLicense, let text = fullLicense.text {
                    DisclosureGroup {
                        Text(verbatim: text)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } label: {
                        Text("Full License Text")
                            .font(.caption)
                    }
                }
            }
        }
    }
}

struct FrameworkRow: View {
    let name: String
    let description: LocalizedStringKey

    var body: some View {
        HStack {
            Image(systemName: "shippingbox.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Text(name)
                .font(.caption)
                .fontWeight(.medium)
            HStack(spacing: 4) {
                Text(verbatim: "•")
                Text(description)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Spacer()
        }
    }
}

// App Info

enum AppInfo {
    static var name: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "iOPCPlayer"
    }

    static var bundleId: String {
        Bundle.main.bundleIdentifier ?? "com.LucasAapps.iOPCPlayer"
    }

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.0.1"
    }

    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "10"
    }
}

#Preview {
    AboutView()
}
