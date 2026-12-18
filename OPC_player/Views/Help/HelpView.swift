//
//  HelpView.swift
//  OPC_player
//
//  In-app help / documentation, opened from the Help menu like a native macOS
//  app. Topic-per-feature guide covering the full workflow: connect, browse,
//  read/write, call methods, subscribe, events/alarms, model NodeSets, run the
//  simulation server, and review the history/log.
//
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

// Content Model

struct HelpSection: Identifiable {
    let id = UUID()
    var heading: String? = nil
    /// Paragraphs rendered as markdown (supports **bold**, `code`, etc.).
    var paragraphs: [String] = []
    /// Ordered step list (numbered).
    var steps: [String] = []
    /// Bullet list.
    var bullets: [String] = []
    /// Optional highlighted tip.
    var tip: String? = nil
}

struct HelpTopic: Identifiable {
    /// Stable across languages and launches (the German and English topics
    /// mirror each other and share their icon), so the selection survives a
    /// language switch and is remembered.
    var id: String { icon }
    let title: String
    let icon: String
    let summary: String
    let sections: [HelpSection]
}

// Help View

/// Opens the Help window at a topic ("?" buttons next to dialogs).
enum HelpNavigator {
    nonisolated static let topicKey = "help.topic"
    nonisolated static let languageKey = "help.language"

    /// Topic ids (the topic's icon) for links from other views.
    enum Topic: String {
        case connecting = "bolt.horizontal.circle"
        case subscriptions = "bell.badge"
        case events = "exclamationmark.triangle"
        case history = "clock.arrow.circlepath"
        case settings = "gearshape"
        case troubleshooting = "stethoscope"
    }

    @MainActor
    static func open(_ topic: Topic, using openWindow: OpenWindowAction) {
        UserDefaults.standard.set(topic.rawValue, forKey: topicKey)
        openWindow(id: WindowID.help)
    }
}

/// Small "?" button that opens the Help window at `topic`.
struct HelpLink: View {
    let topic: HelpNavigator.Topic
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button {
            HelpNavigator.open(topic, using: openWindow)
        } label: {
            Image(systemName: "questionmark.circle")
        }
        .buttonStyle(.borderless)
        .help(Text("Open Help"))
        .accessibilityLabel(Text("Help"))
    }
}

struct HelpView: View {
    /// Last topic and language, kept across launches.
    @AppStorage(HelpNavigator.topicKey) private var storedTopic = ""
    @AppStorage(HelpNavigator.languageKey) private var storedLanguage = ""
    @State private var search: String = ""

    private var language: HelpLanguage { HelpLanguage(rawValue: storedLanguage) ?? .system }

    private var topics: [HelpTopic] {
        var list = HelpContent.topics(for: language)
        // Before the shortcut overview, which stays last.
        list.insert(HelpContent.troubleshooting(for: language), at: max(list.count - 1, 0))
        return list
    }

    private var searchPrompt: String {
        language == .de ? "Hilfe durchsuchen" : "Search help"
    }
    private var navTitle: String {
        language == .de ? "iOPCPlayer-Hilfe" : "iOPCPlayer Help"
    }
    private var emptyTitle: String {
        language == .de ? "Thema wählen" : "Choose a topic"
    }
    private var emptyDescription: String {
        language == .de
            ? "Wähle links ein Thema, um die Anleitung zu lesen."
            : "Select a topic on the left to read the guide."
    }
    private var noResultsTitle: String {
        language == .de ? "Keine Treffer" : "No results"
    }

    private var query: String { search.trimmingCharacters(in: .whitespaces) }

    private var filteredTopics: [HelpTopic] {
        guard !query.isEmpty else { return topics }
        return topics.filter { $0.matches(query) }
    }

    private var selection: Binding<HelpTopic.ID?> {
        Binding(get: { storedTopic.isEmpty ? nil : storedTopic },
                set: { storedTopic = $0 ?? "" })
    }

    /// The selected topic while it matches the search, else the first match.
    private var shownTopic: HelpTopic? {
        let visible = filteredTopics
        return visible.first { $0.id == storedTopic } ?? visible.first
    }

    var body: some View {
        NavigationSplitView {
            List(selection: selection) {
                ForEach(filteredTopics) { topic in
                    // Long German titles wrap instead of being cut off.
                    Label(topic.title, systemImage: topic.icon)
                        .lineLimit(2)
                        .help(topic.title)
                        .tag(topic.id)
                }
            }
            .listStyle(.sidebar)
            .searchable(text: $search, placement: .sidebar, prompt: searchPrompt)
            // Last, so the split view sees it: placed before the search field
            // the width was ignored and the topic list shrank far below it.
            .navigationSplitViewColumnWidth(min: 240, ideal: 290, max: 400)
        } detail: {
            if let topic = shownTopic {
                HelpTopicDetail(topic: topic, highlight: query)
            } else if !query.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                ContentUnavailableView(emptyTitle,
                    systemImage: "questionmark.circle",
                    description: Text(emptyDescription))
            }
        }
        .navigationTitle(navTitle)
        .frame(minWidth: 820, minHeight: 560)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                // Hidden title gives VoiceOver a name without changing the toolbar layout.
                Picker("Language", selection: Binding(get: { language }, set: { storedLanguage = $0.rawValue })) {
                    ForEach(HelpLanguage.allCases) { lang in
                        Text(lang.label).tag(lang)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
        }
        .onAppear {
            if storedTopic.isEmpty || !topics.contains(where: { $0.id == storedTopic }) {
                storedTopic = topics.first?.id ?? ""
            }
        }
    }
}

extension HelpTopic {
    /// Case-insensitive match in title, summary and every text of the topic.
    func matches(_ query: String) -> Bool {
        let texts = [title, summary] + sections.flatMap { [$0.heading ?? "", $0.tip ?? ""] + $0.paragraphs + $0.steps + $0.bullets }
        return texts.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

/// Markdown text with the search term highlighted.
private func highlighted(_ markdown: String, _ query: String) -> AttributedString {
    var text = (try? AttributedString(markdown: markdown,
                                      options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
        ?? AttributedString(markdown)
    guard !query.isEmpty else { return text }
    var start = text.startIndex
    while start < text.endIndex,
          let range = text[start...].range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) {
        text[range].backgroundColor = Color.yellow.opacity(0.45)
        start = range.upperBound
    }
    return text
}

// Topic Detail

private struct HelpTopicDetail: View {
    let topic: HelpTopic
    var highlight = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 14) {
                    Image(systemName: topic.icon)
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(.tint)
                        .frame(width: 44, height: 44)
                        .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(topic.title)
                            .font(.largeTitle.bold())
                        Text(topic.summary)
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                }

                ForEach(topic.sections) { section in
                    HelpSectionView(section: section, highlight: highlight)
                }
            }
            .padding(28)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct HelpSectionView: View {
    let section: HelpSection
    var highlight = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let heading = section.heading {
                Text(highlighted(heading, highlight))
                    .font(.title2.bold())
                    .padding(.top, 4)
            }

            ForEach(Array(section.paragraphs.enumerated()), id: \.offset) { _, p in
                Text(highlighted(p, highlight))
                    .font(.body)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !section.steps.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(section.steps.enumerated()), id: \.offset) { idx, step in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("\(idx + 1)")
                                .font(.caption.bold().monospacedDigit())
                                .foregroundStyle(.white)
                                .frame(width: 20, height: 20)
                                .background(.tint, in: Circle())
                            Text(highlighted(step, highlight))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            if !section.bullets.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(section.bullets.enumerated()), id: \.offset) { _, b in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "circle.fill")
                                .font(.system(size: 5))
                                .foregroundStyle(.tertiary)
                                .padding(.top, 6)
                            Text(highlighted(b, highlight))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            if let tip = section.tip {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lightbulb.fill")
                        .foregroundStyle(Color.accessibleYellow)
                        .accessibilityHidden(true)
                    Text(highlighted(tip, highlight))
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}

// Troubleshooting & 2.0 behaviour

extension HelpContent {
    /// Common status codes and how connections, quitting and notifications
    /// behave. Lives here with the help window (HelpContent is generated
    /// centrally); the id matches `HelpNavigator.Topic.troubleshooting`.
    static func troubleshooting(for language: HelpLanguage) -> HelpTopic {
        language == .de ? troubleshootingDE : troubleshootingEN
    }

    private static let troubleshootingDE = HelpTopic(
        title: "Fehlerbehebung",
        icon: "stethoscope",
        summary: "Häufige Statuscodes, Verbindungsabbrüche, Beenden und Benachrichtigungen.",
        sections: [
            HelpSection(
                heading: "Häufige Statuscodes",
                bullets: [
                    "**BadTooManySessions**: der Server hat keine freien Sessions mehr (typisch bei S7-Steuerungen nach vielen Neustarts eines Clients). iOPCPlayer schließt beim Beenden jede Session; alte Sessions verfallen nach ihrem Session-Timeout. Session-Timeout in **Einstellungen ▸ Verbindung** verkürzen.",
                    "**BadSecureChannelClosed** / **BadConnectionClosed**: die Verbindung ist abgerissen. Die automatische Wiederverbindung startet von selbst; **Jetzt erneut versuchen** (⌥⌘R) überspringt die Wartezeit.",
                    "**BadUserAccessDenied** / **BadIdentityTokenInvalid**: Benutzername oder Passwort falsch, oder der Benutzer darf sich nicht anmelden. Das wird nicht automatisch wiederholt.",
                    "**BadCertificateUntrusted** / **BadCertificateInvalid** / **BadSecurityChecksFailed**: der Server vertraut dem Client-Zertifikat nicht. Das Zertifikat unter **Verbindung ▸ Zertifikate…** exportieren und auf dem Server als vertrauenswürdig eintragen.",
                    "**BadCertificateTimeInvalid**: das Zertifikat ist abgelaufen oder die Uhr von Server oder Mac geht falsch."
                ]
            ),
            HelpSection(
                heading: "Verbindungsabbruch",
                bullets: [
                    "Während der automatischen Wiederverbindung bleiben alle Ansichten stehen; ein Banner zeigt Versuch, nächsten Versuch und seit wann die Werte veraltet sind.",
                    "**⌥⌘R Erneut verbinden** behält Subscriptions, Monitored Items und den Event-Monitor; während einer Wiederverbindung heißt der Befehl **Jetzt erneut versuchen**.",
                    "**⇧⌘K Trennen** und **Serververbindung schließen** (⌥⇧⌘K) beenden Subscriptions, Event-Monitor und Aufzeichnung. Wenn dabei etwas verloren geht, fragt iOPCPlayer vorher.",
                    "Fällt eine Verbindung im Hintergrund aus, zeigen Seitenleiste, Statusleiste und optional das Dock-Symbol das an.",
                    "Kündigt der Server ein Herunterfahren an, zeigt ein Banner den Countdown und den Grund; optional kommt eine macOS-Benachrichtigung. Nach dem Neustart des Servers werden die Subscriptions automatisch wiederhergestellt.",
                    "**Ablage ▸ Zuletzt geöffnet** listet die gespeicherten Serverprofile mit Name und URL. Mit gedrückter ⌥-Taste (oder über **Als zusätzliche Verbindung öffnen**) bleibt die laufende Verbindung bestehen. Im leeren Fenster öffnet **Mit … verbinden** den Verbindungsdialog mit den Einstellungen des zuletzt genutzten Servers; **Einstellungen ▸ Verbindung** kann das beim Start anbieten."
                ]
            ),
            HelpSection(
                heading: "Schreibschutz",
                bullets: [
                    "**Verbindung ▸ Schreibschutz** (pro Verbindung, auch vor dem Verbinden) sperrt Schreiben, Methodenaufrufe, Alarmquittierung, Knotenverwaltung und History-Updates, bevor etwas an den Server geht. Gedacht für laufende Anlagen.",
                    "Ein Schloss in Statusleiste und Seitenleiste zeigt den Modus. Beim Ausschalten während einer Session fragt iOPCPlayer nach."
                ]
            ),
            HelpSection(
                heading: "Beenden",
                bullets: [
                    "Beim Beenden (⌘Q) fragt iOPCPlayer nach ungesicherten NodeSets und laufenden Tests, schließt dann alle Sessions auf den Servern (höchstens drei Sekunden) und beendet laufende Aufzeichnungen.",
                    "Nach einem Absturz werden offen gebliebene Aufzeichnungen beim nächsten Start geschlossen und als unterbrochen markiert."
                ]
            ),
            HelpSection(
                heading: "Benachrichtigungen",
                bullets: [
                    "In **Einstellungen ▸ Benachrichtigungen** lassen sich macOS-Benachrichtigungen für Verbindungsverlust und Wiederherstellung, angekündigtes Herunterfahren, neue Alarme ab einem Schweregrad und das Ende eines Langzeit-Performance-Monitors einschalten, optional mit Ton und Dock-Kennzeichen.",
                    "Hinweise der App (Toasts) bleiben im Verlauf der Statusleiste (Glocke), auch wenn sie schon verschwunden sind."
                ]
            ),
            HelpSection(
                heading: "NodeSet-Dateien",
                bullets: [
                    "**⌘O** öffnet eine Datei als Projekt (ersetzt das offene, fragt vorher). **⌥⇧⌘I In Projekt importieren…** führt eine Datei mit dem offenen Projekt zusammen.",
                    "**⌘S** sichert, **⇧⌘S** sichert unter; **Ablage ▸ Zuletzt geöffnet** listet Server und NodeSet-Dateien.",
                    "Der Export nach C++ lässt sich im Fortschrittsfenster mit **Abbrechen** (Esc) stoppen; dann wird nichts geschrieben."
                ]
            )
        ]
    )

    private static let troubleshootingEN = HelpTopic(
        title: "Troubleshooting",
        icon: "stethoscope",
        summary: "Common status codes, connection drops, quitting and notifications.",
        sections: [
            HelpSection(
                heading: "Common status codes",
                bullets: [
                    "**BadTooManySessions**: the server has no free sessions left (typical for S7 PLCs after a client restarted many times). iOPCPlayer closes every session when it quits; old sessions expire after their session timeout. Shorten the session timeout in **Settings ▸ Connection**.",
                    "**BadSecureChannelClosed** / **BadConnectionClosed**: the connection dropped. The automatic reconnect starts on its own; **Retry Now** (⌥⌘R) skips the wait.",
                    "**BadUserAccessDenied** / **BadIdentityTokenInvalid**: wrong user name or password, or the user may not log in. This is not retried automatically.",
                    "**BadCertificateUntrusted** / **BadCertificateInvalid** / **BadSecurityChecksFailed**: the server does not trust the client certificate. Export it under **Connection ▸ Certificates…** and trust it on the server.",
                    "**BadCertificateTimeInvalid**: the certificate expired, or the clock of the server or the Mac is wrong."
                ]
            ),
            HelpSection(
                heading: "Connection drops",
                bullets: [
                    "While the automatic reconnect runs, all views stay; a banner shows the attempt, the next try and since when the values are stale.",
                    "**⌥⌘R Reconnect** keeps subscriptions, monitored items and the event monitor; during a reconnect the command is **Retry Now**.",
                    "**⇧⌘K Disconnect** and **Close Server Connection** (⌥⇧⌘K) end subscriptions, the event monitor and the recording. iOPCPlayer asks first when something would be lost.",
                    "When a connection in the background fails, the sidebar, the status bar and optionally the Dock icon show it.",
                    "When the server announces a shutdown, a banner shows the countdown and the reason, optionally with a macOS notification. Subscriptions are restored automatically when the server is back.",
                    "**File ▸ Open Recent** lists the saved server profiles with name and URL. Hold ⌥ (or use **Open as Additional Connection**) to keep the running connection. In an empty window **Connect to …** opens the connection dialog with the last server's settings; **Settings ▸ Connection** can offer it at launch."
                ]
            ),
            HelpSection(
                heading: "Read-only mode",
                bullets: [
                    "**Connection ▸ Read-Only Mode** (per connection, also before connecting) blocks writes, method calls, alarm acknowledgement, node management and history updates before anything reaches the server. Meant for live plants.",
                    "A lock in the status bar and the sidebar shows the mode. Turning it off during a session asks first."
                ]
            ),
            HelpSection(
                heading: "Quitting",
                bullets: [
                    "On quit (⌘Q) iOPCPlayer asks about unsaved NodeSets and running tests, then closes every session on its server (at most three seconds) and ends running recordings.",
                    "After a crash, recordings left open are closed at the next launch and marked as interrupted."
                ]
            ),
            HelpSection(
                heading: "Notifications",
                bullets: [
                    "**Settings ▸ Notifications** turns on macOS notifications for connection loss and restore, announced shutdowns, new alarms from a severity and the end of a long-run performance monitor, optionally with sound and a Dock badge.",
                    "App messages (toasts) stay in the status bar's history (bell) after they disappeared."
                ]
            ),
            HelpSection(
                heading: "NodeSet files",
                bullets: [
                    "**⌘O** opens a file as the project (replaces the open one, asks first). **⌥⇧⌘I Import into Project…** merges a file into the open project.",
                    "**⌘S** saves, **⇧⌘S** saves as; **File ▸ Open Recent** lists servers and NodeSet files.",
                    "The C++ export stops with **Cancel** (Esc) in the progress overlay; nothing is written then."
                ]
            )
        ]
    )
}

#Preview {
    HelpView()
}
