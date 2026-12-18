//
//  HelpContent.swift
//  OPC_player
//
//  The actual documentation text shown in HelpView. Kept separate so the
//  content can grow without touching the rendering code. The German and
//  English topics mirror each other and use the app's localized UI labels
//  ("Knoten-Browser", "Datenmonitor", "Ereignisse", …).
//
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

/// Language the in-app help is rendered in. Defaults to the language the app's
/// UI actually runs in (so the help matches the menus, also when the language
/// is overridden per app in System Settings), can be switched manually in the
/// Help window.
enum HelpLanguage: String, CaseIterable, Identifiable {
    case de
    case en

    var id: String { rawValue }
    var label: String { self == .de ? "Deutsch" : "English" }

    static var system: HelpLanguage {
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        return language.hasPrefix("de") ? .de : .en
    }
}

enum HelpContent {
    static func topics(for language: HelpLanguage) -> [HelpTopic] {
        language == .de ? germanTopics : englishTopics
    }

    static let germanTopics: [HelpTopic] = [
        overview,
        connecting,
        browsing,
        addressBar,
        readingWriting,
        callingMethods,
        customTypes,
        subscriptions,
        dataMonitor,
        eventsAlarms,
        workspaces,
        modeling,
        nodeSetManipulation,
        simulationServer,
        history,
        settings,
        shortcuts
    ]

    static let englishTopics: [HelpTopic] = [
        enOverview,
        enConnecting,
        enBrowsing,
        enAddressBar,
        enReadingWriting,
        enCallingMethods,
        enCustomTypes,
        enSubscriptions,
        enDataMonitor,
        enEventsAlarms,
        enWorkspaces,
        enModeling,
        enNodeSetManipulation,
        enSimulationServer,
        enHistory,
        enSettings,
        enShortcuts
    ]

    // 1 – Übersicht

    private static let overview = HelpTopic(
        title: "Übersicht",
        icon: "sparkles",
        summary: "Was iOPCPlayer kann und wie der typische Arbeitsablauf aussieht.",
        sections: [
            HelpSection(
                paragraphs: [
                    "**iOPCPlayer** ist ein nativer macOS-Client und -Modellierungswerkzeug für OPC UA. Du kannst dich mit echten Servern verbinden, den Adressraum browsen, Werte lesen und schreiben, Methoden aufrufen, Datenänderungen und Alarme abonnieren und eigene NodeSets modellieren, in einem eingebauten Simulationsserver starten und gegen sie testen."
                ]
            ),
            HelpSection(
                heading: "Nicht für sicherheitskritische Steuerung",
                paragraphs: [
                    "iOPCPlayer ist ein Werkzeug zum Testen von OPC-UA-Verbindungen, zum Erkunden von Servern und für Benchmarks. Die App ist **nicht für den industriellen Einsatz zertifiziert oder zugelassen** (zum Beispiel nach IEC 61508 oder IEC 62443).",
                    "Verwende sie nicht, um Maschinen, Anlagen oder Prozesse zu bedienen, zu steuern oder abzusichern, wenn ein Fehler Menschen gefährden, Geräte beschädigen oder die Produktion stoppen kann."
                ],
                tip: "An laufenden Anlagen verbindest du dich am besten mit einem Profil **Nur lesen (laufende Anlage)**: Dann sind Schreiben, Methodenaufrufe, Quittieren und Knotenverwaltung gesperrt."
            ),
            HelpSection(
                heading: "Typischer Arbeitsablauf",
                steps: [
                    "**Verbinden** mit einem Server (oder den eingebauten Simulationsserver starten).",
                    "**Browsen** im Knoten-Browser, einen Knoten auswählen.",
                    "**Lesen/Schreiben** von Werten, **Methoden aufrufen**.",
                    "**Subscriptions** anlegen und im **Datenmonitor** live verfolgen.",
                    "**Ereignisse/Alarme** empfangen.",
                    "Alles wird im **Verlauf** mitprotokolliert."
                ]
            ),
            HelpSection(
                heading: "Neu in 2.0",
                bullets: [
                    "**Verbinden:** Profile unter **Letzte Server**, Passwort im Schlüsselbund, **Server finden…** über LDS, LDS-ME und Bonjour, **Reverse Connect** und Profile mit **Nur lesen (laufende Anlage)**.",
                    "**Zertifikate:** Warnung mit altem und neuem Fingerabdruck, wenn sich ein Server-Zertifikat ändert. Zertifikaten außerhalb ihrer Gültigkeit lässt sich nicht mehr vertrauen.",
                    "**Wiederverbindung:** Subscriptions bleiben erhalten, **Jetzt erneut versuchen** (⌥⌘R) überspringt die Wartezeit. Das **Kommunikationsprotokoll** zeigt, was der OPC-UA-Stack protokolliert hat.",
                    "**Knoten-Browser:** **Ganzen Server durchsuchen**, Adressleiste mit `nsu=` und Browse-Pfaden (⌘L), filterbarer Tab **Referenzen**, Kopieren als Tabelle, Favoriten pro Server, **Wert schreiben…** und **Datenpunkte darunter anzeigen** im Kontextmenü.",
                    "**Schreiben & Methoden:** Matrix- und DateTime-Editor, Uncertain- und GoodX-Status mit den Ergebnissen der Eingabeargumente.",
                    "**Datenmonitor:** Trends mit Zeitachse und Zeitfenster, **Überwachungseinstellungen…** pro Element, **In Subscription verschieben**, Ziel-Subscription, ⌘C und CSV-Export.",
                    "**Ereignisse:** frei wählbarer Notifier, **Auswahl quittieren…**, einstellbare Größe des Ereignisprotokolls, Dock-Symbol bei Ereignissen mit hohem Schweregrad.",
                    "**Server-Verlauf:** aggregierte Werte, **Mehr laden**, Diagramm, CSV/JSON-Export und Löschen einzelner Werte.",
                    "**Arbeitsbereiche:** automatisch pro Server gesichert, als `.iopcworkspace`-Datei speicherbar, Elementlisten als CSV oder JSON, **Monitor aller Server** (⌥⇧⌘A).",
                    "**Schreibschutz** pro Verbindung, macOS-Benachrichtigungen, Aufräumregeln für den lokalen Verlauf.",
                    "**Simulationsserver:** Verschlüsselung, Benutzeranmeldung, optionaler Zugriff aus dem lokalen Netzwerk und Server-Verlauf für historisierende Variablen."
                ]
            ),
            HelpSection(
                heading: "Bereiche der Seitenleiste",
                bullets: [
                    "**Server**: ab zwei Verbindungen die Liste aller Server, darunter **Server hinzufügen…**.",
                    "**Browsen**: Knoten-Browser und Attribute.",
                    "**Überwachen**: Subscriptions, Ereignisse, Datenmonitor.",
                    "**Werkzeuge**: NodeSet-Import, NodeSet-Editor, Profi-Editor, Simulationsserver, Verlauf.",
                    "**Server** (unten, bei Verbindung): Verbindungs- und Server-Infos.",
                    "Menü **Fenster**: **Methoden & Programme** (⇧⌘M), **Datenpunkte** (⇧⌘D), **Datenmonitor in eigenem Fenster öffnen** (⇧⌘O) und **Monitor aller Server** (⌥⇧⌘A)."
                ],
                tip: "Alles unter **Werkzeuge** funktioniert auch ohne Verbindung. Du kannst NodeSets offline modellieren und exportieren. Die Bereiche der Seitenleiste sind kein **Arbeitsbereich**: Ein Arbeitsbereich sichert Subscriptions und Monitored Items eines Servers, siehe **Arbeitsbereiche & Monitor aller Server**."
            )
        ]
    )

    // 2 – Verbinden

    private static let connecting = HelpTopic(
        title: "Mit Servern verbinden",
        icon: "bolt.horizontal.circle",
        summary: "Server-URL eingeben oder ein Profil wählen, Endpunkt und Authentifizierung festlegen, verbinden (auch mit mehreren Servern gleichzeitig).",
        sections: [
            HelpSection(
                heading: "Verbindung herstellen",
                steps: [
                    "Menü **Verbindung ▸ Verbinden…** (⌘K), die Blitz-Taste in der Symbolleiste oder **Verbinden…** oben in der Seitenleiste.",
                    "Die **Server-URL** eingeben, z. B. `opc.tcp://localhost:4840`, oder unter **Letzte Server** ein Profil wählen: Ein Klick lädt seine Einstellungen und sucht die Endpunkte, ein Doppelklick verbindet direkt. Beim ersten Öffnen ist die URL aus **Einstellungen ▸ Allgemein ▸ Standard-Server** vorausgefüllt.",
                    "**Suchen** drücken: Die App fragt die Endpunkte des Servers ab. Unter **Endpunkt wählen** legst du mit dem Endpunkt **Sicherheitsmodus** und **Sicherheitsrichtlinie** fest. Vorausgewählt ist der Endpunkt, der zu **Einstellungen ▸ Sicherheit ▸ Bevorzugte Richtlinie** passt.",
                    "**Authentifizierung** wählen: Anonym, Benutzername/Passwort oder Zertifikat.",
                    "Für eine laufende Anlage **Nur lesen (laufende Anlage)** einschalten (siehe unten).",
                    "Bei Bedarf unter **Erweiterte Einstellungen** die Timeouts (Verbindung, Session) anpassen.",
                    "**Verbinden** drücken. Schlägt der Versuch fehl, nennt der Dialog Ursache und Service-Status; **Details** zeigt das Protokoll des Versuchs."
                ],
                tip: "Die Ampel oben in der Seitenleiste und in der Statusleiste zeigt den Zustand: **grün** verbunden, **gelb** verbindet bzw. verbindet neu, **rot** nicht verbunden oder Fehler. Rechtsklick darauf bietet Verbindungseinstellungen und Trennen."
            ),
            HelpSection(
                heading: "Verbindungsprofile (Letzte Server)",
                bullets: [
                    "Jeder Server, mit dem du dich verbindest, erscheint als Profil unter **Letzte Server**, mit Endpunkt, Anmeldung, Benutzername, Timeouts, **Nur lesen** und den Reverse-Connect-Einstellungen.",
                    "Kontextmenü einer Karte: **Umbenennen…** (leerer Name zeigt wieder den Namen des Servers), **Duplizieren** (z. B. derselbe Server mit einem anderen Benutzer) und **Aus „Letzte Server“ entfernen**.",
                    "Tippst du die URL eines Servers ein, für den ein Profil existiert, bietet der Dialog **Gespeicherte Einstellungen verwenden** an.",
                    "**Passwort im Schlüsselbund speichern:** Das Passwort wird erst gespeichert, wenn der Server die Anmeldung akzeptiert hat. Danach darf das Passwortfeld leer bleiben; **Vergessen** löscht das gespeicherte Passwort aus dem Schlüsselbund.",
                    "**Ablage ▸ Zuletzt geöffnet** zeigt dieselben Profile. **Verlauf löschen** leert beide Listen."
                ]
            ),
            HelpSection(
                heading: "Server finden (LDS, LDS-ME, Bonjour)",
                paragraphs: [
                    "**Server finden…** (Netzwerk-Symbol unter dem URL-Feld) findet Server, deren Adresse du nicht kennst. Der Menübefehl **Server suchen** (⌘D) ist etwas anderes: Er öffnet den Verbindungsdialog und sucht die Endpunkte der eingetragenen URL."
                ],
                bullets: [
                    "**Discovery-URL** eines Discovery-Servers (LDS) oder eines Servers eingeben und **Server finden** drücken: Die Liste zeigt alle Server, die er kennt (FindServers).",
                    "**Im Netzwerk suchen (LDS-ME)** fragt einen Discovery-Server mit Multicast-Erweiterung nach den Servern im Netzwerk (FindServersOnNetwork).",
                    "**Bonjour** listet Server, die sich per mDNS im lokalen Netzwerk ankündigen.",
                    "**Verwenden** übernimmt die URL in den Verbindungsdialog. Reine Clients lassen sich nicht verbinden."
                ]
            ),
            HelpSection(
                heading: "Reverse Connect",
                paragraphs: [
                    "Bei **Verbindungsart ▸ Auf Server warten (Reverse)** baut der Server die Verbindung zu deinem Mac auf, z. B. wenn eine Firewall nur Verbindungen aus dem Anlagennetz heraus erlaubt."
                ],
                bullets: [
                    "**Auf Port lauschen** (Standard 4844): Den Server so einrichten, dass er sich mit `opc.tcp://<dieser Mac>:4844` verbindet.",
                    "**Erwartete Server-URI:** die ApplicationUri des Servers. Andere Server werden abgelehnt, bevor Anmeldedaten gesendet werden. Empfohlen.",
                    "**Maximal warten** (Sekunden, Standard 60). **Warten beenden** oder **Trennen** bricht das Warten ab.",
                    "**Sicherheit:** Bei Signieren oder Signieren & Verschlüsseln muss das Server-Zertifikat schon vertraut sein (einmal direkt verbinden oder unter **Verbindung ▸ Zertifikate…** importieren). Der Kanal nutzt die Sicherheitsrichtlinie aus den Einstellungen."
                ]
            ),
            HelpSection(
                heading: "Nur lesen (laufende Anlage)",
                bullets: [
                    "Der Schalter im Verbindungsdialog wird im Profil gesichert und gilt ab dem Verbinden. Er sperrt Werte schreiben, Methodenaufrufe, Alarmquittierung, Knoten anlegen oder löschen und History-Updates. Lesen, Browsen, Subscriptions und History-Lesen funktionieren weiter.",
                    "Während einer Verbindung schaltest du den Modus mit **Verbindung ▸ Schreibschutz** um. Ein Schloss in Statusleiste und Seitenleiste zeigt ihn an (Details unter **Fehlerbehebung**)."
                ]
            ),
            HelpSection(
                heading: "Sicherheit",
                paragraphs: [
                    "Bei **Signieren** oder **Signieren & Verschlüsseln** erzeugt die App **automatisch** ihr eigenes Client-Instanz-Zertifikat, du musst nichts manuell einrichten. Das **Server-Zertifikat** wird beim ersten Verbinden in einem Trust-Dialog gezeigt (Subject, SHA-256-Fingerabdruck, Gültigkeit). Vergleiche den Fingerabdruck mit dem Server-Betreiber, bevor du vertraust."
                ],
                bullets: [
                    "**Keine**: unverschlüsselt, ohne Zertifikat. Gut für lokale Tests und den eingebauten Simulationsserver.",
                    "**Signieren** / **Signieren & Verschlüsseln**: verschlüsselter Kanal; das Client-Zertifikat wird automatisch erstellt (open62541 ist mit mbedTLS gebaut).",
                    "**Trust-on-first-use:** **Vertrauen & Verbinden** pinnt das Server-Zertifikat per **SHA-256**, **Nicht vertrauen** bricht ab. Eine sichere Verbindung vertraut nur dem gepinnten Zertifikat des Servers und importierten CA-Zertifikaten.",
                    "**Geändertes Zertifikat:** Legt ein bekannter Server (gleiche Adresse und Port) später ein anderes Zertifikat vor, erscheint die rote Warnung **Das Server-Zertifikat hat sich geändert** mit **Bisher vertraut** und **Jetzt vorgelegt** samt beiden SHA-256-Fingerabdrücken. **Abbrechen** ist die Vorgabe (↩ und Esc). **Vertrauenswürdiges Zertifikat ersetzen…** fragt ein zweites Mal (**Ersetzen und verbinden**) und entfernt das alte Zertifikat aus der Vertrauensliste. Vergleiche den neuen Fingerabdruck vorher mit dem Server-Betreiber.",
                    "**Gültigkeit:** Einem Zertifikat außerhalb seines Gültigkeitszeitraums (abgelaufen oder noch nicht gültig) lässt sich nicht vertrauen, auch nicht ausnahmsweise. Lass das Server-Zertifikat vom Betreiber erneuern oder prüfe die Uhren von Server und Mac.",
                    "**Verbindung ▸ Zertifikate…** (auch ohne Verbindung): Tab **Client-Zertifikat** zum Ansehen, **Exportieren…** (DER oder PEM, ohne privaten Schlüssel) für den Server-Administrator, **Erneuern…** und **Importieren…** eines eigenen Zertifikats mit Schlüssel. Tab **Vertrauenswürdige Server** zum Prüfen, **Vertrauen widerrufen** und **Zertifikat importieren…**; ein importiertes CA-Zertifikat vertraut allen Server-Zertifikaten, die es ausgestellt hat.",
                    "Eine Verbindung mit dem Sicherheitsmodus **Keine** und Benutzername/Passwort warnt, dass die Anmeldedaten im **Klartext** übertragen werden."
                ],
                tip: "Scheitert die Verbindung mit **Fehler 0x80120000 (BadCertificateInvalid)**, vertraut der Server dem Zertifikat der App nicht. Exportiere das Client-Zertifikat unter **Verbindung ▸ Zertifikate…** und markiere es auf dem Server als vertrauenswürdig (viele Server legen unbekannte Client-Zertifikate zunächst unter „Rejected“ ab), dann verbinde erneut. Für lokale Tests genügt der Sicherheitsmodus **Keine**."
            ),
            HelpSection(
                heading: "Lokales Netzwerk",
                paragraphs: [
                    "Beim ersten Zugriff auf einen Server oder eine PubSub-Multicast-Gruppe im lokalen Netzwerk fragt macOS, ob iOPCPlayer das **lokale Netzwerk** verwenden darf. Ohne diese Erlaubnis schlagen Verbindungen ins LAN fehl. Verbindungen zu `localhost` (z. B. zum eingebauten Simulationsserver) sind nicht betroffen."
                ],
                tip: "Hast du den Zugriff abgelehnt, erlaube ihn nachträglich unter **Systemeinstellungen ▸ Datenschutz & Sicherheit ▸ Lokales Netzwerk** und verbinde erneut."
            ),
            HelpSection(
                heading: "Mehrere Server gleichzeitig",
                paragraphs: [
                    "iOPCPlayer kann mit mehreren Servern parallel verbunden sein. Jede Verbindung hat ihren eigenen Adressraum, eigene Subscriptions, Ereignisse, eigene Datentypen und eine eigene Aufzeichnung im Verlauf. Das Fenster zeigt immer einen Server; die anderen laufen im Hintergrund weiter."
                ],
                bullets: [
                    "**Server hinzufügen…** in der Seitenleiste oder **Verbindung ▸ Serververbindung hinzufügen…** (⌥⌘K) öffnet den Verbindungsdialog für eine zusätzliche Verbindung. Der angezeigte Server bleibt im Fenster, bis die neue Verbindung steht. Wird der Dialog ohne Verbinden geschlossen, verschwindet der Eintrag wieder.",
                    "Öffnest du den Dialog auf einer bestehenden Verbindung und wählst einen anderen Server, heißt die Taste **Als zusätzliche Verbindung öffnen**: Die laufende Verbindung bleibt bestehen. **Diese Verbindung ersetzen** beendet sie und verbindet stattdessen hier.",
                    "Ist der Server schon in einer anderen Verbindung offen, bietet der Dialog **Verbindung zeigen** an.",
                    "Die Seitenleiste listet alle Server mit eigener Ampel. Ein Klick zeigt den Server im Fenster; **Verbindung ▸ Server** sowie ⌥⌘→ und ⌥⌘← wechseln ebenfalls.",
                    "Fenstertitel, Datenmonitor, „Methoden & Programme“ und „Datenpunkte“ folgen dem angezeigten Server. Auswahl und Suche merkt sich jede Verbindung.",
                    "Fehler einer Verbindung im Hintergrund erscheinen als Hinweis mit dem Servernamen.",
                    "**Serververbindung schließen** (⌥⇧⌘K, Kontextmenü oder Menü **Verbindung**) trennt eine Verbindung und entfernt sie aus der Liste."
                ],
                tip: "Die Aufzeichnung im Verlauf lässt sich pro Verbindung ein- und ausschalten; jede verbundene Verbindung schreibt ihre eigene Sitzung."
            ),
            HelpSection(
                heading: "Verbindungsabbruch & Wiederverbindung",
                bullets: [
                    "Bricht eine Verbindung ab, verbindet iOPCPlayer automatisch neu, mit Wartezeiten von 1 s bis 30 s. Ein Banner zeigt Versuch, nächsten Versuch und **Werte veraltet seit …**; die Ansichten bleiben stehen.",
                    "Nach dem Reconnect werden Subscriptions, Monitored Items (mit Sampling, Filter und Modus) und der Event-Monitor wiederhergestellt; Werte und Trends laufen weiter.",
                    "**Jetzt erneut versuchen** (im Banner oder ⌥⌘R) versucht es sofort und behält die Subscriptions. Bei dauerhaften Fehlern (Anmeldung, Zertifikat) hört die automatische Wiederverbindung auf, das Banner zeigt **Automatisches Neuverbinden gestoppt**.",
                    "**Erneut verbinden** (⌥⌘R) auf einer bestehenden Verbindung behält die Subscriptions ebenfalls. Änderst du während einer Wiederverbindung im Verbindungsdialog Anmeldung oder Timeouts, beginnt **Neue Session starten** eine neue Session ohne die Subscriptions.",
                    "**Trennen** (⇧⌘K) fragt vorher, wenn dabei Subscriptions oder eine Aufzeichnung enden (abschaltbar unter **Einstellungen ▸ Verbindung**)."
                ]
            ),
            HelpSection(
                heading: "Kommunikationsprotokoll",
                bullets: [
                    "**Kommunikationsprotokoll…** im Kopf von **Server-Info** und im Verbindungsdialog unter **Erweiterte Einstellungen** zeigt, was der OPC-UA-Stack für diese Verbindung protokolliert hat (Secure Channel, Session).",
                    "**Anzeigen** wählt die niedrigste Stufe (**Fehler**, **Warnungen**, **Info**, **Debug**); bei Debug schreibt der Stack zusätzliche Zeilen, solange das Fenster offen ist.",
                    "**Pausieren** hält die Liste an, **Kopieren** übernimmt die gezeigten Zeilen (z. B. für eine Support-Anfrage), **Leeren** leert sie."
                ]
            ),
            HelpSection(
                heading: "Multi-Server-Stresstest",
                paragraphs: [
                    "**Verbindung ▸ Multi-Server-Stresstest…** lastet mehrere Server gleichzeitig aus, standardmäßig **3 Minuten**. Der Test öffnet eigene, zusätzliche Sessions und stört die Verbindungen im Hauptfenster nicht."
                ],
                bullets: [
                    "**Server:** alle verbundenen Server (mit ihren Verbindungseinstellungen) und zusätzlich eingegebene Adressen (ohne Sicherheit, anonym).",
                    "**Last:** Dauer (1 bis 10 Minuten), parallele Clients pro Server (1 bis 4) und Anfragen pro Session (begrenzt oder so schnell wie möglich).",
                    "**Arbeitslast:** Werte lesen (Knoten pro Anfrage), Browse und eine Subscription mit wählbarer Anzahl Monitored Items und Sampling-Intervall. Die Knotenliste gilt für Lesen und Subscription.",
                    "**Ergebnis pro Server:** Anfragen pro Sekunde, Latenz p50/p95/p99/Max, Fehler und Fehlerquote, Notifications pro Sekunde, Verbindungsabbrüche und ein Urteil **Bestanden**, **Eingeschränkt** oder **Fehlgeschlagen**, dazu ein Durchsatz-Diagramm und die häufigsten Fehlermeldungen.",
                    "**Bericht exportieren** speichert das Ergebnis als JSON oder CSV. ⌘R startet, ⌘. stoppt den Test."
                ],
                tip: "Belaste nur Server, die du testen darfst, und nie eine laufende Anlage ohne Freigabe. Jeder Client öffnet eine Session für Anfragen und (mit Subscription) eine zweite, damit die Messung nicht von der eigenen Ereignisschleife verfälscht wird."
            ),
            HelpSection(
                heading: "Weitere Verbindungs-Befehle",
                bullets: [
                    "**Server suchen** (⌘D): öffnet den Dialog und startet die Suche nach Endpunkten automatisch.",
                    "**Server-Info** (⌘I): Tabs **Übersicht** (Anwendungsname, URIs), **Endpunkte**, **Namespaces**, **Fähigkeiten** und **Status & Diagnose**. **Fähigkeiten** zeigt die gemeldeten Profile, Operation Limits und Funktionen (Events, Historie, Auditing, PubSub); was der Server nicht meldet, erscheint als „nicht gemeldet“. **Status & Diagnose** zeigt Serverzustand, Service Level und die Diagnose-Zusammenfassung, alle 5 s aktualisiert.",
                    "**Erneut verbinden** (⌥⌘R, während einer Wiederverbindung **Jetzt erneut versuchen**) und **Trennen** (⇧⌘K). **Trennen** bricht auch einen laufenden Verbindungsversuch oder das Warten auf einen Reverse Connect ab.",
                    "**Schreibschutz** (ohne Kürzel): schaltet den Modus der angezeigten Verbindung, auch vor dem Verbinden.",
                    "**Performance-Test…** öffnet ein eigenes Fenster und misst die im Hauptfenster angezeigte Verbindung, mit zwei Modi. **Lese-Benchmark** (eigene Session): liest die eingetragenen Knoten (Standard `i=2258`, die Server-Zeit) 10- bis 5000-mal in Serie, ohne Pause, und zeigt p50/p95/Max, Durchsatz und ein Latenz-Diagramm. **Langzeit-Monitor**: liest die Knoten in einem festen Intervall (0,5 s bis 60 s) über 5 Minuten bis 24 Stunden oder bis zum Stopp, zählt Fehler und Notifications, protokolliert jeden Verbindungsabbruch, Reconnect und wiederhergestellte Sessions und berechnet die Verfügbarkeit. Endet ein Langzeit-Monitor, während iOPCPlayer im Hintergrund ist, kommt eine Benachrichtigung; ein Klick darauf öffnet das Fenster. Das Fenster erklärt unter **So wird gemessen**, was genau gemessen wird; das Ergebnis lässt sich als JSON oder CSV exportieren. ⌘R startet, ⌘. stoppt.",
                    "**Abfrage…**: findet alle Instanzen eines Typs über den OPC-UA-Query-Service: **Typ-NodeId** angeben (z. B. `i=58` für BaseObjectType), optional **Untertypen einschließen** und **Max. Ergebnisse** begrenzen, dann **Abfrage ausführen**. Die Treffer erscheinen als NodeId-Liste. Experimentell: Viele Server lehnen Query mit BadServiceUnsupported ab.",
                    "**Ablage ▸ Zuletzt geöffnet** listet die Serverprofile mit Name und URL sowie zuletzt geöffnete NodeSet-Dateien. Ein Server-Eintrag öffnet den Verbindungsdialog mit dem Profil (verbunden wird erst mit **Verbinden**, der Trust-Dialog wird nie übersprungen); ist der Server schon verbunden, wird er angezeigt. Mit gedrückter ⌥-Taste oder über **Als zusätzliche Verbindung öffnen** bleibt die laufende Verbindung bestehen.",
                    "Im leeren Fenster öffnet **Mit … verbinden** den Verbindungsdialog mit den Einstellungen des zuletzt genutzten Servers. Unter **Einstellungen ▸ Verbindung ▸ Start** lässt sich das beim Start anbieten."
                ]
            ),
            HelpSection(
                heading: "Server-Zertifikate (GDS-Push)",
                paragraphs: [
                    "GDS-Push (Remote-Verwaltung der Server-Zertifikate/Trust-Lists) wird über die **Standard-Methoden** des `ServerConfiguration`-Objekts ausgeführt, dafür braucht es kein eigenes Panel."
                ],
                steps: [
                    "Mit dem Server verbinden (mit Admin-Rechten).",
                    "Im Knoten-Browser zu **Server ▸ ServerConfiguration** navigieren.",
                    "Die Methode (z. B. **CreateSigningRequest**, **UpdateCertificate**, **GetRejectedList**) per Kontextmenü **Methode aufrufen…** starten und die Argumente ausfüllen."
                ],
                tip: "So nutzt du die vorhandene, generische Methoden-Aufruf-UI für GDS-Push, ohne ein separates Werkzeug."
            )
        ]
    )

    // 3 – Browsen

    private static let browsing = HelpTopic(
        title: "Adressraum browsen",
        icon: "list.bullet.indent",
        summary: "Durch den Knotenbaum navigieren, suchen, filtern, Knoten auswählen und kopieren.",
        sections: [
            HelpSection(
                paragraphs: [
                    "Der **Knoten-Browser** (⌘1) zeigt den Adressraum als aufklappbaren Baum. Knoten werden bei Bedarf nachgeladen, wenn du sie aufklappst."
                ],
                bullets: [
                    "**Pfeil/Disclosure** aufklappen, um Kindknoten zu laden.",
                    "**Klick** auf einen Knoten zeigt rechts seine Details. Öffnest du einen Knoten per NodeId oder Suche, klappt der Baum den Pfad dorthin auf.",
                    "**⌘-Klick** / **⇧-Klick** wählt mehrere Knoten aus. Ziehen überträgt alle ausgewählten Knoten, z. B. in den **Datenmonitor**.",
                    "**Suchfeld** (⌥⌘F) filtert den geladenen Baum nach DisplayName, BrowseName und NodeId. ↩ oder die Taste daneben listet alle Treffer, auch die der Server-Suche.",
                    "**Filter-Menü**: **Variablen anzeigen** / **Methoden anzeigen**; **Server-NodeManagement-Aktionen anzeigen** blendet die NodeManagement-Befehle im Kontextmenü ein.",
                    "**Schnellnavigation** zu Objects, Types, Views und Server.",
                    "Im Menü **Auf-/Einklappen**: **Alle aufklappen**, **Alle einklappen**, **Bis Ebene 2 aufklappen** oder **Bis Ebene 3 aufklappen**.",
                    "**Baum aktualisieren** lädt neu und behält aufgeklappte Knoten und Auswahl.",
                    "**⌘C** kopiert die ausgewählten Knoten als Tabelle (NodeId, `nsu=`-Form, Name, Pfad, Knotenklasse), z. B. für eine Tabellenkalkulation."
                ]
            ),
            HelpSection(
                heading: "Kontextmenü auf einem Knoten",
                bullets: [
                    "**NodeId kopieren**, **NodeId kopieren (nsu=)**, **Anzeigenamen kopieren**, **Browse-Pfad kopieren** und **Als Tabelle kopieren**: bei Mehrfachauswahl für alle ausgewählten Knoten.",
                    "**Wert lesen** und **Wert schreiben…** (bei Variablen). **Wert schreiben…** öffnet den geprüften Schreib-Editor als Dialog.",
                    "**Server-Verlauf lesen…** öffnet den **Verlauf** mit den ausgewählten Variablen; **Aufgezeichneter Verlauf dieses Knotens…** zeigt die lokal aufgezeichneten Werte.",
                    "**Zum Datenmonitor hinzufügen** (⌃⌘M): Variablen direkt, Objekte und Ordner mit allen Variablen darunter; wirkt auf die ganze Auswahl. Mit mehreren Subscriptions wählt **Zur Subscription hinzufügen** die Ziel-Subscription.",
                    "**Datenpunkte darunter anzeigen** (bei Objekten) öffnet das Fenster **Datenpunkte** und scannt nur diesen Teilbaum.",
                    "**Als Event Notifier verwenden** (bei Objekten) trägt den Knoten in den Event-Monitor ein und öffnet **Ereignisse**; dort mit **Änderungen übernehmen** aktivieren. Gesperrt, wenn das EventNotifier-Attribut des Knotens keine Ereignisse erlaubt.",
                    "**Methode aufrufen…** (bei Methoden).",
                    "**Zu Favoriten hinzufügen**.",
                    "**Alle aufklappen**, **Alle einklappen** und **Aktualisieren** für den Teilbaum.",
                    "**Server-NodeManagement**: Knoten direkt auf dem Server anlegen oder löschen (siehe unten, nur wenn im Filter-Menü eingeblendet)."
                ],
                tip: "Bei einer schreibgeschützten Verbindung sind Schreiben, Methodenaufrufe und NodeManagement im Menü gesperrt. Vor- und Zurück-Pfeile (⌘[ / ⌘]) in der Adressleiste folgen deiner Navigationshistorie, siehe **Adressleiste**."
            ),
            HelpSection(
                heading: "Knoten auf dem Server anlegen und löschen",
                paragraphs: [
                    "Das Untermenü **Server-NodeManagement** im Kontextmenü ändert den Adressraum des verbundenen Servers über die NodeManagement-Services (AddNodes/DeleteNodes). Der Server muss diese Services unterstützen und der Sitzung die nötigen Rechte geben."
                ],
                bullets: [
                    "**Objekt hier hinzufügen…** / **Variable hier hinzufügen…**: legt unter dem gewählten Knoten ein Objekt bzw. eine Variable an: BrowseName, Namespace, optional Anzeigename und gewünschte NodeId, bei Variablen zusätzlich der Datentyp (z. B. Double, Int32, String).",
                    "**Knoten auf dem Server löschen…**: entfernt den Knoten nach einer **Rückfrage** endgültig vom Server."
                ],
                tip: "Diese Befehle ändern den echten Server. Probiere sie am besten zuerst mit dem eingebauten Simulationsserver aus."
            ),
            HelpSection(
                heading: "Suche im ganzen Server",
                paragraphs: [
                    "**Bearbeiten ▸ Knoten suchen…** (⌘F) benötigt eine Verbindung und durchsucht den geladenen Baum nach DisplayName, BrowseName oder NodeId (mindestens 2 Zeichen). Der Suchbereich lässt sich auf **Alle**, **Objekte**, **Variablen**, **Methoden** oder **Typen** eingrenzen. Ein Treffer (Doppelklick oder der Pfeil rechts) springt direkt zum Knoten im Browser.",
                    "Findet die Suche nur einen Teil, durchsucht **Ganzen Server durchsuchen** auch den Adressraum unter Objects (im Suchdialog und in der Trefferliste des Knoten-Browsers). Der Fortschritt steht über den Treffern; **Abbrechen** stoppt die Suche, bisherige Treffer bleiben."
                ],
                tip: "Ändert sich das Modell des Servers, meldet die Suche ihren Index als veraltet. Ist der Datenmonitor aktiv, setzt ⌘F den Cursor stattdessen in dessen Suchfeld."
            )
        ]
    )

    // 3b – Adressleiste

    private static let addressBar = HelpTopic(
        title: "Adressleiste",
        icon: "link",
        summary: "Knoten per NodeId oder Browse-Pfad ansteuern, Verlauf, Favoriten und Schnellnavigation nutzen.",
        sections: [
            HelpSection(
                paragraphs: [
                    "Die **Adressleiste** über dem Knoten-Browser zeigt die NodeId des ausgewählten Knotens und seinen Pfad als Breadcrumb. Ein Klick auf ein Pfad-Element springt zu diesem Knoten; sein Kontextmenü kopiert NodeId, `nsu=`-Form oder Browse-Pfad."
                ]
            ),
            HelpSection(
                heading: "NodeId oder Pfad eingeben",
                steps: [
                    "Auf die NodeId links in der Adressleiste klicken oder ⌘L drücken.",
                    "NodeId eingeben, z. B. `ns=2;s=MyNode`, `i=85` oder `nsu=urn:example;i=5`, oder einen Browse-Pfad wie `/Objects/2:Line1`. Während der Eingabe schlägt die Leiste passende zuletzt besuchte und bereits geladene Knoten vor; ↑ und ↓ wählen einen Vorschlag.",
                    "Mit ↩ oder dem Pfeil bestätigen. Esc oder **Abbrechen** schließt das Eingabefeld."
                ],
                bullets: [
                    "Format: `ns=<n>;i=<Zahl>`, `ns=<n>;s=<Text>`, `ns=<n>;g=<GUID>` oder `ns=<n>;b=<Base64>` (numerisch, String, GUID, ByteString). Statt `ns=<n>` geht auch `nsu=<Namespace-URI>`, unabhängig vom Namespace-Index des Servers.",
                    "Ohne `ns=` gilt Namespace 0: `i=85` bedeutet `ns=0;i=85` (der Ordner Objects).",
                    "Browse-Pfade beginnen mit `/`; vor jedem BrowseName steht sein Namespace-Index (`2:Line1`). Der Server löst den Pfad auf (TranslateBrowsePaths).",
                    "Noch nicht geladene Knoten werden vom Server nachgeladen und im Browser ausgewählt.",
                    "Ungültige Eingaben und unbekannte Namespace-URIs werden direkt unter der Adressleiste gemeldet."
                ]
            ),
            HelpSection(
                heading: "Navigation & Menüs",
                bullets: [
                    "**Zurück** (⌘[) und **Vorwärts** (⌘]) folgen deiner Navigationshistorie.",
                    "**Browse-Verlauf**: Menü neben den Pfeilen mit den zuletzt besuchten Knoten zum direkten Anspringen.",
                    "**Favoriten** gelten pro Server. Der Favoriten-Knopf fügt den aktuellen Knoten hinzu oder entfernt ihn; das Favoriten-Menü öffnet gespeicherte Knoten, listet die Favoriten anderer Server unter **Andere Server** und bietet **Favoriten exportieren…** und **Favoriten importieren…**. **Alle Favoriten löschen…** leert die Liste nach Rückfrage. Favoriten aus Version 1.x gehören zu keinem Server und erscheinen bei jedem Server, bis du sie entfernst.",
                    "**Schnellnavigation**: springt zu Objects, Types, Views oder Server.",
                    "**Knoten aktualisieren** (⌘R): lädt den ausgewählten Knoten neu.",
                    "**Letzte Knoten**: Menü neben dem Browse-Verlauf mit den zuletzt besuchten Knoten, unabhängig von Zurück und Vorwärts."
                ]
            )
        ]
    )

    // 4 – Lesen/Schreiben

    private static let readingWriting = HelpTopic(
        title: "Werte lesen & schreiben",
        icon: "number",
        summary: "Aktuellen Wert, Datentyp, Status und Zeitstempel ansehen und schreibbare Variablen ändern.",
        sections: [
            HelpSection(
                heading: "Lesen",
                steps: [
                    "Eine Variable im Knoten-Browser auswählen.",
                    "Im Detail-Bereich den Tab **Wert** öffnen.",
                    "Aktueller Wert, Datentyp, Status (Good/Bad) und Server-Zeitstempel werden angezeigt.",
                    "Mit dem **Aktualisieren**-Knopf (oder ⇧⌘R) erneut lesen."
                ],
                tip: "Während einer Wiederverbindung zeigt der Tab **Veraltet (verbindet neu)** und den zuletzt gelesenen Wert."
            ),
            HelpSection(
                heading: "Schreiben",
                paragraphs: [
                    "Ist die Variable schreibbar (AccessLevel enthält Write), erscheint unter dem Wert ein Eingabefeld. Der passende Editor wird aus dem Server-Datentyp abgeleitet.",
                    "Für **Strukturen**, **Enumerationen** und **Arrays** erscheint ein Formular, vorbelegt mit dem aktuellen Wert: ein Feld pro Strukturfeld, eine Auswahl für Enumerationen, Elemente lassen sich hinzufügen und entfernen. **Auf aktuellen Wert zurücksetzen** verwirft die Änderungen."
                ],
                steps: [
                    "Neuen Wert eingeben (Typ wird geprüft).",
                    "**Schreiben** drücken (oder ⌘↩). Ungültige Eingaben (rot markiert) sperren das Schreiben. Lässt sich der aktuelle Wert einer Struktur nicht dekodieren, startet das Formular mit Standardwerten und fragt vor dem Schreiben nach."
                ]
            ),
            HelpSection(
                heading: "Matrizen, Arrays und Zeitstempel",
                bullets: [
                    "**Matrix:** Werte mit ValueRank ≥ 2 werden als Matrix bearbeitet, zweidimensionale als Raster mit Zeilen und Spalten. Die Anzahl der Elemente bleibt fest.",
                    "**Array:** Werte durch `;` oder Zeilenumbrüche getrennt. Hat die Eingabe eine andere Länge als das aktuelle Array, fragt **Mit neuer Länge schreiben…** nach.",
                    "**DateTime:** Datum und Uhrzeit per Auswahl, die Sekunden mit Millisekunden im Feld daneben. Das Menü daneben bietet **Jetzt**, **Keine Zeit (null)**, `MaxDateTime` und **Als ISO 8601 kopieren**.",
                    "**Wert schreiben…** im Kontextmenü von Knoten-Browser, Datenmonitor und **Monitor aller Server** öffnet denselben geprüften Editor als Dialog."
                ],
                tip: "Bei einer schreibgeschützten Verbindung ist Schreiben ausgeschaltet. Erlaubt der Server das Schreiben laut AccessLevel, aber nicht für den angemeldeten Benutzer, weist der Tab auf UserAccessLevel hin."
            ),
            HelpSection(
                heading: "Attribute & Referenzen",
                bullets: [
                    "Tab **Attribute**: NodeId, BrowseName, NodeClass, DataType, AccessLevel, WriteMask, Historizing u. a.",
                    "Tab **Referenzen**: Vorwärts- und Rückwärts-Referenzen, filterbar nach **Referenztyp**, **Richtung** und mit **Ziele filtern**. Lange Listen laden mit **… weitere anzeigen** nach. Per **Anzeigen** zum Ziel springen; das Kontextmenü bietet **Im Baum zeigen**, **NodeId kopieren** (auch `nsu=`) und **Referenztyp kopieren**.",
                    "Tab **Info**: TypeDefinition, Elternknoten, Server-Informationen."
                ]
            )
        ]
    )

    // 5 – Methoden

    private static let callingMethods = HelpTopic(
        title: "Methoden & Programme aufrufen",
        icon: "function",
        summary: "Methodenknoten mit Eingabeargumenten aufrufen und Ausgabeargumente lesen.",
        sections: [
            HelpSection(
                steps: [
                    "Einen **Methoden**-Knoten auswählen (oder Kontextmenü **Methode aufrufen…**).",
                    "Im Tab **Methode** die **Eingabeargumente** ausfüllen. Jedes Argument hat einen Editor passend zum Datentyp, auch für eigene **Strukturen** des Servers (z. B. ein 6-DoF-Typ als Formular mit allen Feldern), Enumerationen, Arrays, Matrizen und DateTime.",
                    "**Methode aufrufen** drücken (oder ⌘↩). Solange ein Feld einen ungültigen Wert enthält (rot markiert), bleibt der Aufruf gesperrt.",
                    "Die **Ausgabeargumente** und der Status werden angezeigt."
                ]
            ),
            HelpSection(
                heading: "Status und Argument-Ergebnisse",
                bullets: [
                    "Liefert der Server einen eingeschränkten Status (**Uncertain** oder **Good** mit Zusatzcode), zeigt die Ausgabe einen Hinweis mit dem erklärten Status. Im Aufrufverlauf steht dann ein Warnsymbol.",
                    "Meldet der Server ein Ergebnis für einzelne Eingabeargumente, steht es unter **Ergebnisse der Eingabeargumente**, mit Argumentname und Status.",
                    "Bei einer schreibgeschützten Verbindung sind Methodenaufrufe gesperrt; die Eingabefelder bleiben bearbeitbar. Erlaubt bleiben ConditionRefresh, ConditionRefresh2 und GetMonitoredItems, weil sie nichts ändern."
                ]
            ),
            HelpSection(
                paragraphs: [
                    "Das übergeordnete Objekt der Methode wird automatisch bestimmt (für den Call-Service nötig). Jeder Aufruf (Erfolg wie Fehler) wird im **Verlauf ▸ Methodenaufrufe** mit Ein- und Ausgabeargumenten protokolliert."
                ],
                tip: "Methoden des eingebauten Simulationsservers werden mit ihrer modellierten Signatur registriert und kehren erfolgreich zurück. Ideal, um den Call-Ablauf End-to-End zu testen."
            ),
            HelpSection(
                heading: "Fenster „Methoden & Programme“ (⇧⌘M)",
                paragraphs: [
                    "**Fenster ▸ Methoden & Programme** durchsucht den Adressraum automatisch und listet alle **Programme** und **Methoden**, gruppiert nach ihrem Objekt. Suche und der Filter Alle / Programme / Methoden grenzen die Liste ein. **Neu laden** (⌘R) scannt erneut."
                ],
                bullets: [
                    "**Programme** (ProgramStateMachineType, Objekte in einem Ordner „Programs“ oder mit CurrentState und Start/Halt/Reset) zeigen ihren **aktuellen Zustand** und den **letzten Übergang** live und alle Methoden als Aktionen.",
                    "Methoden ohne Parameter starten direkt; **Halt** und **Reset** fragen vorher nach. Methoden mit Parametern öffnen das Formular mit **Eingaben ausfüllen**.",
                    "Der **Aufrufverlauf** zeigt jeden Aufruf mit Ein- und Ausgaben; **Aufruf wiederholen** führt ihn nach einer Rückfrage erneut aus.",
                    "**Im Browser zeigen** springt im Hauptfenster zum Knoten.",
                    "Ändert sich der Adressraum auf dem Server, zeigt das Fenster einen Hinweis mit **Neu scannen**."
                ],
                tip: "Nicht ausführbare Methoden (Executable/UserExecutable = false) sind gesperrt, mit Begründung. Lehnt der Server einen Aufruf ab, zeigt die Meldung den OPC-UA-Statusnamen mit Code und Klartext (z. B. `BadInvalidState (0x80AF0000)`: das Programm ist in einem Zustand, in dem das nicht erlaubt ist) und bei Eingabefehlern das betroffene Argument."
            )
        ]
    )

    // 5b – Eigene Datentypen & Datenpunkte

    private static let customTypes = HelpTopic(
        title: "Eigene Datentypen & Datenpunkte",
        icon: "square.stack.3d.up",
        summary: "Strukturen und Enumerationen des Servers lesen und schreiben, alle Datenpunkte im Überblick.",
        sections: [
            HelpSection(
                heading: "Eigene Datentypen",
                paragraphs: [
                    "Server definieren oft eigene **Strukturen** (z. B. eine Position mit sechs Achsen), **Unions** und **Enumerationen**. iOPCPlayer liest ihre Definition automatisch vom Server (Attribut DataTypeDefinition, bei älteren Servern das Datentyp-Wörterbuch) und zeigt die Werte mit allen Feldern an: im Detail-Bereich, im Datenmonitor, bei Methodenergebnissen und in Ereignissen.",
                    "Beim Schreiben und bei Methodenaufrufen erscheinen diese Typen als Formular. Eigene einfache Typen (z. B. ein Alias von Double) werden mit ihrem Basistyp geschrieben."
                ]
            ),
            HelpSection(
                heading: "Fenster „Datenpunkte“ (⇧⌘D)",
                bullets: [
                    "**Datenpunkte**: alle Variablen unter Objects als Tabelle oder **nach Objekt gruppiert**, mit Datentyp, Wert, Status, Quellzeit und Zugriff. Suche und Filter nach Datentyp, **Beschreibbar**, **Protokolliert** und **Eigene Typen**.",
                    "**Live** (⌘L) liest die sichtbaren Datenpunkte regelmäßig (1, 2 oder 5 s); **Werte lesen** liest einmal. ⌥⌘F setzt den Cursor in die Suche, **Neu scannen** (⌘R) scannt erneut.",
                    "**Datenpunkte darunter anzeigen** im Kontextmenü des Knoten-Browsers scannt nur den Teilbaum unter einem Objekt.",
                    "Ändert sich der Adressraum auf dem Server, zeigt das Fenster einen Hinweis mit **Neu scannen**.",
                    "Kontextmenü: **Zum Datenmonitor hinzufügen**, **Änderungen protokollieren**, **Schreiben…**, **NodeIds kopieren**, **Im Browser zeigen**. Zeilen lassen sich in den Datenmonitor ziehen. Bei einer schreibgeschützten Verbindung ist **Schreiben…** gesperrt.",
                    "**Änderungsprotokoll**: die markierten Knoten und ihre letzten Wertänderungen, mit den Schaltern **Sitzung aufzeichnen** und **Nur markierte Knoten aufzeichnen**.",
                    "**Server-Typen**: **Server-Typen ermitteln** liest alle Strukturen und Enumerationen des Servers und zeigt ihre Felder bzw. Werte."
                ],
                tip: "„Änderungen protokollieren“ überwacht den Datenpunkt und speichert jede Änderung in der aufgezeichneten Sitzung (siehe **Verlauf & Protokollierung**)."
            )
        ]
    )

    // 6 – Subscriptions

    private static let subscriptions = HelpTopic(
        title: "Subscriptions",
        icon: "bell.badge",
        summary: "Datenänderungen abonnieren, mit Publishing-Intervall, Lifetime, KeepAlive und Filtern.",
        sections: [
            HelpSection(
                heading: "Subscription anlegen",
                paragraphs: [
                    "Alle Parameter werden bis zum Server durchgereicht (OPC UA Teil 4 §5.13.2). Die angelegte Subscription zeigt Intervall, KeepAlive, Lifetime und Priorität in der Liste; hat der Server einen Wert geändert, steht der angefragte Wert in Klammern."
                ],
                steps: [
                    "**Überwachen ▸ Subscriptions** (⌘3) öffnen.",
                    "**Neue Subscription** (⇧⌘N) drücken.",
                    "**Publishing-Intervall** (vorbelegt mit dem Standardwert aus den Einstellungen), **Lifetime Count**, **Max KeepAlive Count**, **Max. Benachrichtigungen / Publish** und **Priorität** setzen.",
                    "**Publishing aktiviert** ein- oder ausschalten.",
                    "**Erstellen** drücken."
                ]
            ),
            HelpSection(
                heading: "Subscriptions verwalten",
                bullets: [
                    "**Subscription bearbeiten…** ändert Intervall, Lifetime, KeepAlive und Priorität einer bestehenden Subscription; **Vom Server gewährt** zeigt, was der Server übernommen hat.",
                    "**Neue Elemente hier hinzufügen** macht die Subscription zum **Ziel für neue Elemente**: Dorthin gehen **Zum Datenmonitor hinzufügen**, Drag & Drop und importierte Elementlisten. Die Wahl merkt sich iOPCPlayer pro Server.",
                    "**Subscription löschen…** entfernt sie samt ihren Monitored Items nach einer Rückfrage auf dem Server.",
                    "Verwirft der Server eine Subscription, legt iOPCPlayer sie automatisch neu an (**Wartet auf Neuanlage**, mit **Jetzt erneut versuchen**)."
                ]
            ),
            HelpSection(
                heading: "Monitored Items",
                bullets: [
                    "Variable im Browser per Kontextmenü **Zum Datenmonitor hinzufügen** (⌃⌘M) aufnehmen oder in den Datenmonitor ziehen.",
                    "Neue Elemente übernehmen **Sampling-Intervall** und **Queue-Größe** aus den Einstellungen.",
                    "**Monitored-Item-Einstellungen…** bzw. **Überwachungseinstellungen…** im Datenmonitor: Sampling-Intervall, Queue-Größe, **Älteste verwerfen**, **Monitoring-Modus** (Deaktiviert/Sampling/Reporting) und **DataChange-Filter** mit Trigger (Status / Status + Wert / Status + Wert + Zeitstempel) und Deadband (Absolut/Prozent). Die Werte, die der Server gewährt hat, stehen darunter.",
                    "**In Subscription verschieben** legt die ausgewählten Elemente in einer anderen Subscription mit denselben Einstellungen neu an und entfernt sie danach hier.",
                    "**Überwachung stoppen** entfernt das Element. Mehrere Elemente auswählen (⌘-Klick, ⇧-Klick für einen Bereich, auch bei den Karten) und mit **N Elemente nicht mehr überwachen** im Kontextmenü oder mit ⌫ gemeinsam entfernen; dasselbe geht in der Liste unter **Subscriptions**."
                ],
                tip: "Mit ⇧⌘P kannst du das Publishing aller Subscriptions pausieren/fortsetzen."
            )
        ]
    )

    // 7 – Datenmonitor

    private static let dataMonitor = HelpTopic(
        title: "Datenmonitor",
        icon: "chart.line.uptrend.xyaxis",
        summary: "Live-Werte aller überwachten Elemente mit Sparklines, Trends und Statistik.",
        sections: [
            HelpSection(
                paragraphs: [
                    "Der **Datenmonitor** (⌘5) zeigt alle Monitored Items aus allen Subscriptions live. Jede Datenänderung wird genau einmal in die Zeitreihe übernommen."
                ],
                bullets: [
                    "**Karten** (⌃⌘2): Kachel pro Element mit großem Wert, Trendpfeil, Sparkline und Min/Max/Ø.",
                    "**Tabelle** (⌃⌘1): kompakte Ansicht mit Status, Wert, Trend und Zeitstempel.",
                    "**Dashboard** (⌃⌘3): Trenddiagramm für das ausgewählte Element plus Elementliste.",
                    "**Suche** filtert nach Name/NodeId; ⌘F setzt den Cursor hinein, solange der Datenmonitor aktiv ist.",
                    "**Aktualisierung pausieren** (⌃⌘P) hält die Wertanzeige **und** die Sparklines an; **Aktualisierung fortsetzen** zeigt wieder Live-Werte.",
                    "**Zeitstempel** ein-/ausblenden (Voreinstellung unter **Einstellungen ▸ Allgemein**).",
                    "Strukturen zeigen ihre Felder; die Listen-Taste daneben öffnet alle Felder als Baum."
                ],
                tip: "Numerische und boolesche Werte werden aus dem typisierten Wert extrahiert. Sinus-/Zähler-/Toggle-Verläufe des Simulationsservers erscheinen sofort als saubere Kurven."
            ),
            HelpSection(
                heading: "Trends",
                bullets: [
                    "Das Dashboard zeigt den Trend des ausgewählten Elements mit Zeitachse. Wählst du mehrere Elemente aus, teilen sie sich ein Diagramm (bis zu 8 Kurven); **Normieren** skaliert jede Kurve auf 0–100 % ihres Bereichs.",
                    "**Zeitfenster** 1 min, 5 min, 15 min oder 1 h; **Vergrößern** und **Verkleinern** wechseln das Fenster. Gehalten wird die letzte Stunde.",
                    "Das Export-Menü des Trends bietet **Trend als CSV exportieren…**, **Diagramm als PNG exportieren…** und **Trenddaten kopieren**.",
                    "Min, Max und Ø der Karten gelten seit dem Hinzufügen des Elements bzw. seit **Trends und Statistik zurücksetzen…**."
                ]
            ),
            HelpSection(
                heading: "Aktionen für Elemente",
                bullets: [
                    "Kontextmenü eines Elements: **Im Knoten-Browser zeigen**, **Attribute anzeigen**, **Verlauf öffnen** (öffnet den Server-Verlauf mit diesem Knoten), **Wert schreiben…**, **Überwachungseinstellungen…**, **NodeId kopieren**, **Wert kopieren**.",
                    "Bei booleschen Werten schaltet **Auf Wahr umschalten…** bzw. **Auf Falsch umschalten…** den Wert nach einer Rückfrage um.",
                    "Für mehrere ausgewählte Elemente: **Verlauf für N Elemente öffnen**, **N NodeIds kopieren**, **N Elemente als Text kopieren**, **Als CSV exportieren…**, **N Elemente in Subscription verschieben** und **N Elemente nicht mehr überwachen**.",
                    "**⌘C** kopiert die NodeIds der Auswahl, eine pro Zeile; Tabellenkalkulationen erhalten dabei Zeilen mit allen Spalten.",
                    "Das Menü **Exportieren, kopieren und zurücksetzen** in der Symbolleiste: **Elemente als Text kopieren**, **Elemente als CSV exportieren…**, **Trends und Statistik zurücksetzen…** und **Überwachung aller Elemente stoppen…**.",
                    "Bei einer schreibgeschützten Verbindung sind Schreiben und Umschalten gesperrt."
                ]
            ),
            HelpSection(
                heading: "Hinzufügen per Drag & Drop",
                bullets: [
                    "Knoten aus dem **Knoten-Browser** (auch mehrere) oder Zeilen aus dem Fenster **Datenpunkte** in den Datenmonitor ziehen.",
                    "Ein Objekt oder Ordner fügt **alle Datenpunkte darunter** hinzu. Ab 100 Datenpunkten fragt die App nach; der Fortschritt lässt sich abbrechen.",
                    "Neue Elemente gehen in die **Ziel-Subscription**. Bei mehreren Subscriptions wählt die Taste **Ziel** in der Symbolleiste sie aus (**Neue Elemente hinzufügen zu**); die Wahl gilt pro Server.",
                    "Hältst du beim Loslassen ⌥ gedrückt, fragt **Zu welcher Subscription hinzufügen?** nach der Subscription.",
                    "Bereits überwachte Knoten werden übersprungen; eine Meldung fasst das Ergebnis zusammen."
                ]
            ),
            HelpSection(
                heading: "Während einer Wiederverbindung",
                bullets: [
                    "Die Werte bleiben stehen und werden grau angezeigt; es sind die zuletzt empfangenen.",
                    "Nach dem Reconnect legt iOPCPlayer die Elemente mit ihren Einstellungen wieder an (**Monitored Items werden wiederhergestellt…**). Was noch nicht angelegt werden konnte, wird automatisch erneut versucht."
                ]
            ),
            HelpSection(
                heading: "Eigenes Fenster, Kompakt & Sortierung",
                bullets: [
                    "**Datenmonitor-Bereich** (⌥⌘5 oder die Diagramm-Taste in der Symbolleiste) zeigt den Datenmonitor rechts oder (per Umschalt-Taste im Bereich) oben quer über dem Inhalt, mit Karten, Tabelle und Dashboard. So bleiben die Werte beim Browsen sichtbar. Knoten lassen sich direkt in den Bereich ziehen.",
                    "**In eigenem Fenster öffnen** (⇧⌘O) verschiebt den Datenmonitor in ein separates Fenster; **Zurück ins Hauptfenster** oder das Schließen des Fensters holt ihn zurück. Auf dieses Fenster lassen sich auch Elementlisten (CSV, JSON, `.iopcworkspace`) ziehen.",
                    "**Layout und Sortierung**: Dichte **Standard** oder **Kompakt** (mehr Einträge pro Bildschirm, optional ohne Sparklines) und Sortierung.",
                    "Ansicht, Sortierung, Suche und Auswahl bleiben erhalten, wenn du zwischen Tabs wechselst."
                ]
            )
        ]
    )

    // 8 – Ereignisse & Alarme

    private static let eventsAlarms = HelpTopic(
        title: "Ereignisse & Alarme",
        icon: "exclamationmark.triangle",
        summary: "Server-Ereignisse und Alarme mit allen Feldern, aktuellen Alarmzuständen und Filtern.",
        sections: [
            HelpSection(
                heading: "Event-Monitor einrichten",
                paragraphs: [
                    "Die Status-Taste in der Symbolleiste („Keine Überwachung“ bzw. „Überwache …“) öffnet die **Event-Monitor-Einstellungen**: **Notifier**, Ereignis-Typ (Standardtypen oder die eigenen **Server-Typen**), die gelieferten **Felder** und ein server-seitiger **Schweregrad**-Filter.",
                    "Der Typ-Filter (OfType) und der Schweregrad-Filter wirken auf dem Server, er sendet nur passende Ereignisse. Wählst du einen Server-Typ, werden seine eigenen Felder automatisch mit abgefragt."
                ],
                steps: [
                    "**Überwachen ▸ Ereignisse** (⌘4) öffnen.",
                    "Die Status-Taste drücken, Notifier, Typ und Felder wählen.",
                    "**Ereignisüberwachung starten** bzw. **Änderungen übernehmen** drücken. Der laufende Monitor wird ersetzt, Ereignisse kommen nicht doppelt."
                ]
            ),
            HelpSection(
                heading: "Notifier",
                bullets: [
                    "Standard ist das Server-Objekt (`i=2253`), das alle Ereignisse des Servers meldet; die Taste **Server** stellt es wieder ein.",
                    "Für einen Teil der Anlage (z. B. einen Bereich) die NodeId eines Objekts mit EventNotifier-Attribut eintippen, im Knoten-Browser auswählen und **Auswahl verwenden** drücken oder einen Knoten auf die Event-Monitor-Taste ziehen.",
                    "Schneller geht **Als Event Notifier verwenden** im Kontextmenü des Knoten-Browsers; danach **Änderungen übernehmen**."
                ]
            ),
            HelpSection(
                heading: "Ereignisse ansehen",
                bullets: [
                    "**Ereignisprotokoll**: jede Meldung als Tabelle mit Zeit, Schweregrad, Quelle, Nachricht, Ereignis-Typ, Condition und Zustand. Ereignisse ohne Time-Feld zeigen **(keine Zeit)** und stehen beim Sortieren nach Zeit am Ende.",
                    "**Alarme**: der aktuelle Zustand jeder Condition. **Conditions aktualisieren** fragt die Zustände beim Server ab (ConditionRefresh); **Erledigte anzeigen** blendet inaktive, quittierte Alarme ein.",
                    "Zustands-Badges: **Aktiv/Inaktiv**, **Quittiert/Unquittiert**, **Bestätigt**, **Stillgelegt**, **Unterdrückt**. Der **Zustandsfilter** zeigt z. B. nur aktive oder unquittierte Alarme. Die Seitenleiste zählt die unquittierten Alarme.",
                    "Die **Details** (⌥⌘I) zeigen **alle Felder** des ausgewählten Ereignisses, Strukturen als Baum, dazu den Condition-Verlauf; **Als Text kopieren** und **Als JSON kopieren**.",
                    "Bei Alarmen: **Quittieren**, **Bestätigen**, **Kommentar hinzufügen**, **Aktivieren/Deaktivieren** und Stilllegen, im Kontextmenü und in den Details. Deaktivieren und Stilllegen unterdrücken Alarme auf der Anlage und werden deshalb vorher abgefragt.",
                    "Mehrere Alarme auswählen und **Auswahl quittieren…** drücken quittiert sie gemeinsam, mit optionalem Kommentar und Fortschritt.",
                    "Empfangene Ereignisse werden im **Verlauf** protokolliert."
                ],
                tip: "Im Simulationsserver **Ereignisse und Alarme erzeugen** einschalten, um periodisch Test-Ereignisse mit wechselndem Schweregrad und wechselnde Alarmzustände zu erzeugen."
            ),
            HelpSection(
                heading: "Weitere Aktionen",
                bullets: [
                    "Das Menü **Weitere Aktionen** in der Symbolleiste bietet **Angezeigte Ereignisse als CSV exportieren…**, **Angezeigte Ereignisse als JSON exportieren…**, **Alle angezeigten Alarme quittieren…**, die **Größe des Ereignisprotokolls** (1.000 bis 50.000 Ereignisse pro Verbindung, Standard 5.000; ältere fallen zuerst heraus) und **Dock-Symbol bei neuen Ereignissen hüpfen lassen** (ab Schweregrad 500, 700 oder 900, nur wenn iOPCPlayer im Hintergrund ist).",
                    "Beide Einstellungen gibt es auch unter **Einstellungen ▸ Überwachung ▸ Ereignisse**.",
                    "Bei einer schreibgeschützten Verbindung sind Quittieren, Bestätigen und die übrigen Alarmaktionen gesperrt; Ereignisse empfangen und **Conditions aktualisieren** funktionieren weiter."
                ]
            )
        ]
    )

    // 8b – Arbeitsbereiche & Monitor aller Server

    private static let workspaces = HelpTopic(
        title: "Arbeitsbereiche & Monitor aller Server",
        icon: "rectangle.stack",
        summary: "Überwachte Elemente pro Server sichern und wiederherstellen, als Datei weitergeben und alle Server in einer Tabelle sehen.",
        sections: [
            HelpSection(
                paragraphs: [
                    "Ein **Arbeitsbereich** hält fest, was du auf einem Server überwachst: Subscriptions, Monitored Items mit ihren Einstellungen (Sampling, Queue, Filter, Modus), den Event-Monitor und die protokollierten Knoten. Mit den Bereichen der Seitenleiste (Browsen, Überwachen, Werkzeuge) hat er nichts zu tun."
                ]
            ),
            HelpSection(
                heading: "Automatisch pro Server",
                bullets: [
                    "iOPCPlayer sichert den Arbeitsbereich jedes Servers (pro Endpunkt-URL) auf diesem Mac: kurz nach jeder Änderung, beim Trennen und beim Beenden. Passwörter bleiben im Schlüsselbund.",
                    "Verbindest du dich das nächste Mal mit diesem Server, fragt ein Banner **Letzten Arbeitsbereich wiederherstellen (N Elemente)?**. **Wiederherstellen** legt Subscriptions, Elemente und Event-Monitor wieder an.",
                    "Mit **Nicht jetzt** arbeitest du ohne die gesicherten Elemente weiter; deine nächsten Änderungen ersetzen den gesicherten Arbeitsbereich.",
                    "Mit **Einstellungen ▸ Verbindung ▸ Letzten Arbeitsbereich eines Servers automatisch wiederherstellen** geschieht das ohne Nachfrage.",
                    "Eine leere Liste nach Trennen oder Wiederverbindung überschreibt den gesicherten Arbeitsbereich nie. Eine Wiederverbindung behält die Subscriptions ohnehin, dann erscheint kein Banner."
                ]
            ),
            HelpSection(
                heading: "Letzte Sitzung beim Start",
                bullets: [
                    "Mit **Einstellungen ▸ Verbindung ▸ Letzte Sitzung beim Start wiederherstellen** (standardmäßig aus) fragt beim Start ein Banner **Letzte Sitzung wiederherstellen?** nach den Servern, die beim Beenden offen waren.",
                    "**Verbinden** verbindet diese Server und stellt ihre Elemente wieder her. Server, die eine Anmeldung oder eine Zertifikatsentscheidung brauchen, öffnen nacheinander den Verbindungsdialog. **Ausblenden** verwirft das Angebot.",
                    "Verbindest du einen dieser Server von Hand, solange das Banner angezeigt wird, werden seine Elemente ebenfalls wiederhergestellt.",
                    "Bietet das Banner den zuletzt genutzten Server schon an, öffnet **Beim Start mit dem letzten Server verbinden** keinen zweiten Dialog."
                ]
            ),
            HelpSection(
                heading: "Arbeitsbereich-Dateien",
                bullets: [
                    "**Ablage ▸ Arbeitsbereich sichern…** speichert alle offenen Server mit Session in eine `.iopcworkspace`-Datei: das Profil ohne Passwort (URL, Sicherheit, Anmeldung, Benutzer, Nur lesen, Name, Reverse Connect), Subscriptions, Elemente, Event-Monitor und protokollierte Knoten.",
                    "**Ablage ▸ Arbeitsbereich öffnen…** oder ein Doppelklick auf die Datei im Finder öffnet sie. Pro Server gilt: Ist er schon verbunden, kommen die Elemente dazu (Duplikate werden übersprungen). Ohne Sicherheit, mit anonymer Anmeldung und ohne Reverse Connect verbindet iOPCPlayer direkt. Sonst öffnet sich nacheinander der Verbindungsdialog; Trust-Dialog und Anmeldung laufen wie gewohnt, fehlende Profile werden ohne Passwort angelegt.",
                    "Ein nicht erreichbarer Server hält die anderen nicht auf.",
                    "NodeIds werden mit Namespace-URI (`nsu=`) gespeichert und auf dem Server neu zugeordnet. Elemente mit einem Namespace, den der Server nicht kennt, werden gemeldet und nicht angelegt. Dateien einer neueren Version lehnt iOPCPlayer mit einer Meldung ab."
                ]
            ),
            HelpSection(
                heading: "Elementlisten (CSV, JSON)",
                bullets: [
                    "**Ablage ▸ Monitored Items ▸ In Datenmonitor importieren…** liest eine Liste in die Ziel-Subscription der angezeigten Verbindung. **Aus Datenmonitor exportieren…** speichert deren Elemente als CSV oder JSON, je nach Dateiendung.",
                    "CSV-Spalten: `NodeId`, `DisplayName`, `SamplingInterval`, `QueueSize`, `DiscardOldest`, `Trigger`, `DeadbandType`, `DeadbandValue`, `MonitoringMode`. Die Kopfzeile ist optional (ohne sie gelten NodeId und Name). Trennzeichen Komma, Semikolon oder Tab, Dezimalkomma ist erlaubt, Zeilen mit `#` sind Kommentare.",
                    "JSON: ein Array von Objekten mit denselben Feldern (`nodeId`, `displayName`, …) oder einfach ein Array von NodeIds.",
                    "NodeIds in der Form `nsu=` oder `ns=`; höchstens 10.000 Elemente pro Datei. Beim Export bekommen Zellen, die eine Tabellenkalkulation als Formel ausführen würde, einen Apostroph.",
                    "CSV-, JSON- und `.iopcworkspace`-Dateien lassen sich auch auf das Datenmonitor-Fenster (⇧⌘O) ziehen."
                ]
            ),
            HelpSection(
                heading: "Monitor aller Server (⌥⇧⌘A)",
                bullets: [
                    "**Fenster ▸ Monitor aller Server** zeigt die Elemente aus den Datenmonitoren aller Verbindungen in einer Tabelle: Server, Name, Wert, Status, Quell- und Serverzeit, NodeId. Das Feld oben filtert nach Server, Name oder NodeId.",
                    "Bei Wiederverbindung oder getrennter Verbindung zeigt die Zeile ein Uhr-Symbol (**Verbindung unterbrochen: letzter bekannter Wert**) und den letzten Wert in Grau.",
                    "Kontextmenü: **Im Datenmonitor zeigen**, **Verlauf öffnen**, **Wert schreiben…** (gesperrt bei Schreibschutz), **Auf anderen Servern vergleichen…**, **NodeId kopieren** und **Überwachung stoppen** (auch mit ⌫). Jede Aktion läuft auf der Verbindung des Elements.",
                    "**Trend:** Elemente verschiedener Server auswählen. Bis zu 8 Kurven erscheinen in einem Diagramm, jede um die Zeitabweichung ihres Servers auf die Zeit des Macs verschoben; **Zeitfenster** und **Normieren** wie im Datenmonitor.",
                    "**Auf anderen Servern vergleichen…** (ab zwei verbundenen Servern) sucht den Knoten mit demselben Browse-Pfad auf den anderen Verbindungen, ersatzweise dieselbe NodeId (markiert mit **gleiche NodeId**). Die Werte stehen nebeneinander und werden einmal pro Sekunde gelesen; **Auf anderen Servern überwachen** nimmt die gefundenen Knoten in die Datenmonitore ihrer Server auf."
                ],
                tip: "Gleiche Anlagen mit gleichem Modell (z. B. mehrere Linien) lassen sich so direkt vergleichen, auch wenn die Namespace-Indizes der Server verschieden sind."
            )
        ]
    )

    // 9 – Modellieren

    private static let modeling = HelpTopic(
        title: "NodeSets erstellen & bearbeiten",
        icon: "cube.transparent",
        summary: "Eigene Informationsmodelle anlegen: Typen, Objekte, Variablen, Methoden, Referenzen.",
        sections: [
            HelpSection(
                heading: "Editoren",
                bullets: [
                    "**NodeSet-Editor**: schlanker Editor zum Anlegen/Bearbeiten einzelner Knoten. **Mit Assistent erstellen** führt in vier Schritten (Knotentyp, Identität, Eigenschaften, Prüfen) durch das Anlegen eines Knotens und meldet Eingabefehler, bevor der Knoten entsteht.",
                    "**Profi-Editor**: vollständige Modellierung mit Typen, Events, State Machines und Programmen; auch als eigenes Fenster (⌥⌘E).",
                    "**NodeSet-Import**: bestehende NodeSet2.xml-Dateien in den Import-Tab laden und untersuchen; **Im Profi-Editor öffnen** übernimmt das importierte NodeSet zum Bearbeiten in den Profi-Editor. **Ablage ▸ NodeSet öffnen…** (⌘O) öffnet eine Datei dagegen direkt im Profi-Editor."
                ]
            ),
            HelpSection(
                heading: "Knoten modellieren",
                bullets: [
                    "**NodeClass** wählen (Object, Variable, Method, ObjectType, VariableType, ReferenceType, DataType, View).",
                    "BrowseName, DisplayName, Beschreibung, DataType, Wert, AccessLevel, ValueRank, WriteMask setzen.",
                    "**Referenzen** hinzufügen (HasComponent, HasProperty, HasTypeDefinition, Organizes …) mit Richtung und Ziel.",
                    "**Modeling Rule** für Instanzdeklarationen (Mandatory/Optional …).",
                    "Bei **Methoden**: Ein- und Ausgabeargumente definieren.",
                    "Bei **DataTypes**: Struktur-Felder / Enum-Werte."
                ]
            ),
            HelpSection(
                heading: "Sichern & Exportieren",
                bullets: [
                    "**NodeSet sichern** (⌘S) sichert in die geöffnete Datei, **NodeSet sichern unter…** (⇧⌘S) als neue NodeSet2.xml. Ist der klassische NodeSet-Editor vorn, gelten beide für sein NodeSet, sonst für das Projekt im Profi-Editor.",
                    "**NodeSet öffnen…** (⌘O) ersetzt das offene Projekt (fragt bei ungesicherten Änderungen). **In Projekt importieren…** (⌥⇧⌘I) führt eine Datei mit dem offenen Projekt zusammen; Knoten mit vorhandener NodeId werden übersprungen.",
                    "Hat das NodeSet Validierungsfehler, fragt iOPCPlayer vor dem Sichern (**Trotzdem sichern**). **Nicht mehr fragen** schaltet die Frage ab; wieder einschalten unter **Einstellungen ▸ Allgemein ▸ NodeSet-Editor**.",
                    "**Als C++-Server-Code exportieren…** (⇧⌘E): generierter open62541-Code. Esc oder **Abbrechen** stoppt einen laufenden Export; dann wird nichts geschrieben.",
                    "Änderungen in den Editoren lassen sich mit **Bearbeiten ▸ Widerrufen** (⌘Z) zurücknehmen. Endet iOPCPlayer vor dem Sichern, bietet der Profi-Editor beim nächsten Öffnen **Nicht gesichertes Projekt wiederherstellen?** an."
                ],
                tip: "Das aktive Modell aus beiden Editoren steht direkt im Simulationsserver zum Laden bereit."
            )
        ]
    )

    // 9b – NodeSet-Manipulation (Schritt für Schritt)

    private static let nodeSetManipulation = HelpTopic(
        title: "NodeSet-Manipulation",
        icon: "square.stack.3d.up.badge.a",
        summary: "Konkrete Rezepte: Typen, Instanzen, Variablen, Methoden, DataTypes und Referenzen aufbauen.",
        sections: [
            HelpSection(
                heading: "Neues NodeSet anlegen",
                steps: [
                    "**Profi-Editor** öffnen (⌥⌘E) oder **NodeSet-Editor** unter Werkzeuge.",
                    "Projektkopf setzen: **Namespace-URI** (z. B. `http://example.com/UA/`), **Version** und **PublicationDate**.",
                    "Optional **Aliases** (z. B. `Double → i=11`) und **NamespaceUris** pflegen. Sie machen Referenzen lesbarer und den Export kompakter."
                ],
                tip: "Vergib NodeIds in **deinem** Namespace (ns≥1). Namespace 0 ist für den Standard reserviert. Jede NodeId muss eindeutig sein."
            ),
            HelpSection(
                heading: "ObjectType mit Komponenten (Modellierung)",
                steps: [
                    "Knoten der NodeClass **ObjectType** anlegen, BrowseName/DisplayName setzen, ggf. **Ist abstrakt**.",
                    "Über **HasSubtype** vom passenden Basistyp ableiten (Standard: BaseObjectType).",
                    "Komponenten hinzufügen: Referenz **HasComponent** (Objekte/Variablen/Methoden) bzw. **HasProperty** (Properties).",
                    "Für jede Instanzdeklaration die **Modeling Rule** wählen (Mandatory, Optional, MandatoryPlaceholder …). Der Export emittiert automatisch die korrekte HasModellingRule-Referenz (i=78/i=80/…)."
                ]
            ),
            HelpSection(
                heading: "VariableType",
                bullets: [
                    "NodeClass **VariableType**, von BaseDataVariableType (oder einem eigenen) per **HasSubtype** ableiten.",
                    "**Datentyp**, **Value Rank** und optional einen Standard-**Wert** setzen.",
                    "Wird beim Instanziieren über **HasTypeDefinition** referenziert."
                ]
            ),
            HelpSection(
                heading: "Instanz aus einem Typ erzeugen",
                steps: [
                    "Knoten der NodeClass **Object** (oder **Variable**) anlegen.",
                    "**Eltern-NodeId** auf den Elternknoten setzen.",
                    "Platzierungs-Referenz wählen (HasComponent / HasProperty / Organizes …). Die inverse Referenz zum Parent bestimmt den tatsächlichen Referenztyp.",
                    "**HasTypeDefinition** auf den ObjectType/VariableType zeigen lassen."
                ],
                tip: "Der Simulationsserver übernimmt TypeDefinition und Platzierungs-Referenztyp 1:1 aus dem Modell. Die Instanz erscheint im Browser mit ihrem echten Typ."
            ),
            HelpSection(
                heading: "Variable mit Wert, Typ und Array",
                bullets: [
                    "**Datentyp** als Alias (`Double`) oder NodeId (`i=11`).",
                    "**Wert** als Text, beim Laden in den Sim-Server typgerecht konvertiert.",
                    "**Zugriffsebene** (Read/Write …) und **Write Mask** setzen.",
                    "**Value Rank**: −1 Skalar, 1 eindimensionales Array, ≥2 Matrix; **Array-Dimensionen** angeben."
                ]
            ),
            HelpSection(
                heading: "Methode mit Argumenten",
                steps: [
                    "NodeClass **Method** anlegen, per **HasComponent** unter ein Objekt/ObjectType hängen.",
                    "**Eingabeargumente** definieren: Name, DataType, ValueRank, Beschreibung.",
                    "**Ausgabeargumente** analog.",
                    "Im Sim-Server wird die Methode mit voller Signatur registriert. Der Call-Service prüft Argumentanzahl/-typen."
                ]
            ),
            HelpSection(
                heading: "ReferenceType & DataType",
                bullets: [
                    "**ReferenceType**: NodeClass ReferenceType, **Symmetrisch**/**Inverser Name** setzen, von References/HierarchicalReferences ableiten.",
                    "**DataType (Struktur)**: Struktur-Felder mit Name, DataType, ValueRank, Optional/Union anlegen.",
                    "**DataType (Enumeration)**: Enum-Werte mit Name und numerischem Wert anlegen."
                ]
            ),
            HelpSection(
                heading: "Referenzen verwalten",
                bullets: [
                    "Pro Knoten beliebige Referenzen: Referenztyp (HasComponent, HasProperty, HasTypeDefinition, Organizes, HasNotifier, GeneratesEvent …), **Vorwärts** (aus für eine inverse Referenz) und **Ziel-NodeId**.",
                    "Das Ziel wird live aufgelöst und mit lesbarem Namen angezeigt.",
                    "Beim Laden in den Sim-Server wird der komplette Referenzgraph repliziert (Duplikate werden ignoriert)."
                ]
            ),
            HelpSection(
                heading: "Importieren, prüfen, exportieren",
                steps: [
                    "Bestehende **NodeSet2.xml** über **Ablage ▸ NodeSet öffnen…** (⌘O) laden (sie öffnet im **Profi-Editor**) oder im **NodeSet-Import**-Tab importieren und per **Im Profi-Editor öffnen** übernehmen, dann weiterbearbeiten.",
                    "Auf Eindeutigkeit der NodeIds und vorhandene Referenz-Ziele achten.",
                    "**NodeSet sichern unter…** (⇧⌘S) als NodeSet2.xml (UA Part 6 §F).",
                    "**Als C++-Server-Code exportieren…** (⇧⌘E) für open62541.",
                    "**Im Sim-Server laden → starten → verbinden** und das Modell End-to-End testen."
                ],
                tip: "Reihenfolge beim Laden ist automatisch: erst Typen (DataType → ReferenceType → ObjectType → VariableType), dann Instanzen. So existieren HasTypeDefinition-Ziele rechtzeitig."
            )
        ]
    )

    // 10 – Simulationsserver

    private static let simulationServer = HelpTopic(
        title: "Simulationsserver",
        icon: "server.rack",
        summary: "Dein modelliertes NodeSet in einem echten, eingebauten OPC-UA-Server hosten und testen.",
        sections: [
            HelpSection(
                paragraphs: [
                    "Der **Simulationsserver** lädt dein Modell in einen lokal laufenden OPC-UA-Server (open62541), sodass du ohne externen Server den kompletten Ablauf testen kannst: modellieren → laden → starten → verbinden → browsen/lesen/abonnieren."
                ],
                steps: [
                    "**Werkzeuge ▸ Simulationsserver** öffnen (⌘7).",
                    "**Modell in den Server laden** (lädt das aktive NodeSet inkl. TypeDefinitions, Referenzen und Methoden-Signaturen) oder **Aus Datei laden…**. Ein laufendes Laden lässt sich mit **Laden abbrechen** stoppen.",
                    "Port wählen (Standard 4840) und **Server starten** drücken. Ist der Port belegt, hilft **Nächsten freien Port verwenden**.",
                    "**Client mit diesem Server verbinden** öffnet den Verbindungsdialog, vorbereitet für den Endpunkt des Servers; dort **Verbinden** drücken. Eine bestehende Verbindung zu einem anderen Server bleibt offen.",
                    "Browsen, lesen, abonnieren, wie bei einem echten Server."
                ],
                tip: "**Verbindung ▸ Simulationsserver starten** (⌃⌥⌘S) startet den Server auch aus jedem anderen Tab und lädt dabei das Editor-Modell, falls der Server noch keins hat. Läuft er, stoppt derselbe Befehl ihn (**Simulationsserver stoppen**)."
            ),
            HelpSection(
                heading: "Schnelleinstieg per Demo",
                bullets: [
                    "**Demo jetzt testen**: lädt das eingebaute Beispielmodell und startet den Server in einem Klick; danach **Client mit diesem Server verbinden** wählen und im Verbindungsdialog **Verbinden** drücken.",
                    "**Demo-Modell laden**: lädt nur das Beispielmodell in den Server, ohne ihn zu starten."
                ]
            ),
            HelpSection(
                heading: "Simulation",
                bullets: [
                    "**Variablenwerte animieren**: treibt skalare numerische und boolesche Variablen (Zahlen schwingen um ihren Startwert, Ganzzahlen zählen hoch, Booleans wechseln, Enumerationen laufen durch ihre Werte), damit Subscriptions echte Live-Daten zeigen. Variablen, die ein Client geschrieben hat, behalten ihren Wert.",
                    "**Ereignisse und Alarme erzeugen**: feuert alle 3 Sekunden ein Ereignis mit wechselndem Schweregrad (Quelle und Typ wählbar) und schaltet modellierte Alarm-Conditions zwischen aktiv und inaktiv, sodass Quittieren und Bestätigen testbar sind.",
                    "**Per PubSub veröffentlichen (UADP)**: publiziert die geladenen numerischen/booleschen Variablen als UADP-DataSet über UDP-Multicast (Intervall und Multicast-URL einstellbar); erst nach dem Server-Start aktivierbar.",
                    "**Per PubSub abonnieren**: empfängt ein UADP-DataSet vom eigenen oder einem externen Publisher (Sub-URL) und spiegelt jedes Feld in den browsbaren Ordner „PubSubSubscribed“.",
                    "**Server-Verlauf:** Variablen, die im Modell **Historizing** gesetzt haben, speichern ihre Werte im Speicher (bis zu 1000 Werte pro Variable, höchstens 500 Variablen). Sie lassen sich im **Server-Verlauf** lesen, auch mit HistoryUpdate.",
                    "**Serverprotokoll** zeigt die Meldungen des Servers; **Protokoll kopieren** übernimmt sie."
                ],
                tip: "Bindet der Server nicht (Status zeigt einen Fehler statt „Läuft“), ist meist der Port belegt. Ein anderer Port hilft. Für PubSub-Multicast fragt macOS beim ersten Mal nach dem Zugriff auf das **lokale Netzwerk**; ohne diese Erlaubnis werden keine Pakete gesendet oder empfangen."
            ),
            HelpSection(
                heading: "Sicherheit & Netzwerk",
                bullets: [
                    "**Verbindungen verschlüsseln** bietet Basic256Sha256, Aes128-Sha256-RsaOaep und Aes256-Sha256-RsaPss (Signieren und Signieren & Verschlüsseln) mit einem selbst signierten Server-Zertifikat, zum Testen von Zertifikatsvertrauen und sicheren Verbindungen. Optional zusätzlich ein unverschlüsselter Endpunkt; ohne **Jedes Client-Zertifikat akzeptieren** vertraut der Server nur dem Client-Zertifikat dieser App.",
                    "**Benutzeranmeldung verlangen** lehnt anonyme Sessions ab; der Client meldet sich mit dem eingetragenen **Benutzer** an. Das Passwort liegt im Schlüsselbund.",
                    "**Verbindungen aus dem lokalen Netzwerk erlauben:** Standardmäßig lauscht der Server nur auf diesem Mac. Der Zugriff aus dem Netzwerk setzt Verschlüsselung und Benutzeranmeldung voraus, weil das Modell beschreibbar ist.",
                    "Diese Einstellungen gelten ab dem nächsten Start des Servers."
                ]
            ),
            HelpSection(
                heading: "Reverse Connect",
                bullets: [
                    "Die Karte **Reverse Connect** lässt den laufenden Server einen Client anwählen, der auf ihn wartet, z. B. den Verbindungsdialog im Modus **Reverse Connect** auf Port 4844. **Client-URL** mit Port eintragen (Standard opc.tcp://localhost:4844) und **Hinzufügen** drücken.",
                    "Der Server wählt jeden eingetragenen Client an, bis du ihn entfernst oder den Server stoppst. Andere Computer wählt er nur an, wenn **Verbindungen aus dem lokalen Netzwerk erlauben** beim Start eingeschaltet war."
                ]
            )
        ]
    )

    // 11 – Verlauf

    private static let history = HelpTopic(
        title: "Verlauf & Protokollierung",
        icon: "clock.arrow.circlepath",
        summary: "Lokales Protokoll von Datenänderungen, Ereignissen, Verbindungen und Methodenaufrufen, dazu den Server-Verlauf.",
        sections: [
            HelpSection(
                paragraphs: [
                    "Der **Verlauf** (⌘6) speichert die App-Aktivität in einer lokalen SQLite-Datenbank (Zeitstempel auf die Millisekunde) und kann zusätzlich den **Server-Verlauf** (HistoryRead) abfragen. Die **Quelle** wählt **Lokale DB**, **Sitzungen** oder **Server-Verlauf**."
                ],
                bullets: [
                    "**Lokale DB** mit Tabs: **Ereignisse**, **Datenänderungen**, **Verbindungen**, **Methodenaufrufe**.",
                    "**Sitzungen**: jede Verbindung wird als Sitzung aufgezeichnet: Datenänderungen, Ereignisse, Schreibzugriffe, Methodenaufrufe sowie Verbindungs- und Subscription-Meldungen in einer Zeitleiste mit Filtern nach Art und Suche.",
                    "**Such**feld filtert die aktuelle Tabelle.",
                    "Der **Aufnahme-Schalter** schaltet die Protokollierung an/aus."
                ]
            ),
            HelpSection(
                heading: "Server-Verlauf",
                bullets: [
                    "**NodeId** eintragen (oder einen Knoten auf das Feld ziehen bzw. **Auswahl verwenden**), **Zeitraum** wählen (letzte 15 Minuten bis letzte 7 Tage oder eigener Bereich, optional **Bis jetzt**) und **Verlauf lesen** drücken.",
                    "Modus **Rohwerte**: die gespeicherten Werte des Knotens (sofern der Server Historizing unterstützt).",
                    "Modus **Aggregiert**: der Server berechnet einen Wert pro **Intervall** (HistoryReadProcessed). **Aggregat**: Average, Minimum, Maximum, Interpolative, Time Average, Total, Range, Count, Start, End oder Delta. **Intervall**: von 1 Sekunde bis 1 Tag, **Automatisch** (etwa 300 Werte für den Zeitraum) oder der ganze Zeitraum.",
                    "Modus **Ereignisse**: historische Ereignisse eines Knotens (z. B. des Server-Objekts `i=2253`) im Zeitraum, mit Zeit, Nachricht und Schweregrad.",
                    "Liefert der Server mehr Werte, liest **Mehr laden** die nächsten nach dem letzten angezeigten Zeitstempel. Ein laufendes Lesen lässt sich abbrechen; die bisher empfangenen Werte bleiben.",
                    "**Anzeige** wechselt zwischen **Tabelle** und **Diagramm** (mit Minimum, Maximum und Mittelwert; braucht mindestens zwei numerische oder boolesche Werte mit Status Good oder Uncertain).",
                    "**Exportieren** ▸ **CSV exportieren…** / **JSON exportieren…** speichert die angezeigten Einträge mit Quell- und Server-Zeitstempel und Status."
                ]
            ),
            HelpSection(
                heading: "Server-Verlauf ändern (HistoryUpdate)",
                bullets: [
                    "Im Modus Rohwerte: **Wert einfügen…** (Wert mit Datentyp und Quellzeit), **Auswahl ersetzen…** (den Wert am Zeitstempel der ausgewählten Zeile), **Auswahl löschen…** (genau diesen einen Wert) und **Bereich löschen…** (alle Rohwerte im Zeitraum).",
                    "Ersetzen und Löschen ändern das Archiv der Anlage dauerhaft und fragen deshalb vorher nach. Ein Wert ohne Quellzeitstempel lässt sich nicht ersetzen oder löschen.",
                    "Bei einer schreibgeschützten Verbindung sind Einfügen, Ersetzen und Löschen ausgeschaltet; Lesen funktioniert weiter."
                ]
            ),
            HelpSection(
                heading: "Übergabe aus Browser und Datenmonitor",
                bullets: [
                    "**Server-Verlauf lesen…** im Kontextmenü des Knoten-Browsers (auch für mehrere Variablen) und **Verlauf öffnen** im Datenmonitor oder im **Monitor aller Server** öffnen den Verlauf mit **Server-Verlauf** und den eingetragenen Knoten.",
                    "Wurden mehrere Knoten übergeben, wählst du unter **Geöffnete Knoten**, welcher gelesen wird."
                ]
            ),
            HelpSection(
                heading: "Sitzungen",
                bullets: [
                    "**Sitzung aufzeichnen** schaltet die Aufzeichnung an oder aus. Mit **Nur markierte Knoten aufzeichnen** werden nur Datenänderungen von Knoten gespeichert, die mit **Änderungen protokollieren** markiert sind.",
                    "**Notiz…** fügt der laufenden Sitzung eine Notiz mit Zeitstempel hinzu.",
                    "Kontextmenü einer Sitzung: **Umbenennen…** (Name und Notizen), **Als CSV/JSON exportieren…** und **Löschen…** (mit Rückfrage; die laufende Sitzung lässt sich nicht löschen).",
                    "Menü **Sicherung**: **Datenbank sichern…** speichert eine Kopie der gesamten lokalen Datenbank, **Sicherung öffnen…** zeigt eine Sicherung an, **Aus Sicherung wiederherstellen…** ersetzt den lokalen Verlauf nach Rückfrage (der aktuelle Stand wird vorher im Ordner Backups gesichert)."
                ]
            ),
            HelpSection(
                heading: "Datenschutz & Pflege",
                bullets: [
                    "Benutzernamen werden **nur als SHA-256-Hash** gespeichert. Klartext-Zugangsdaten landen ausschließlich im Schlüsselbund.",
                    "Unter **Einstellungen ▸ Verlauf** räumt iOPCPlayer den Verlauf automatisch auf (nach Alter und Größe) und pausiert die Aufzeichnung, wenn der Speicherplatz knapp wird. **Über ▸ Speicher** zeigt die Größe und optimiert die Datenbank.",
                    "Alle Daten bleiben lokal auf deinem Mac."
                ]
            )
        ]
    )

    // 12 – Einstellungen

    private static let settings = HelpTopic(
        title: "Einstellungen",
        icon: "gearshape",
        summary: "Standardwerte für Server, Verbindung, Überwachung und Sicherheit, dazu Benachrichtigungen und Verlauf.",
        sections: [
            HelpSection(
                paragraphs: [
                    "**iOPCPlayer ▸ Einstellungen…** (⌘,) öffnet die App-Einstellungen mit sechs Tabs. Die Werte dienen als Vorgaben für neue Verbindungen, Subscriptions und Monitored Items. Bestehende bleiben unverändert, und der Verbindungsdialog kann sie im Einzelfall übersteuern."
                ]
            ),
            HelpSection(
                heading: "Allgemein",
                bullets: [
                    "**Standard-Server**: die Server-URL, mit der der Verbindungsdialog vorausgefüllt wird.",
                    "**Erscheinungsbild**: System, Hell oder Dunkel.",
                    "**Layout**: Dichte **Standard** oder **Kompakt** für Datenmonitor und Knoten-Browser, optional ohne Sparklines im kompakten Layout.",
                    "**Datenmonitor**: **Zeitstempel im Datenmonitor anzeigen** (Startwert beim Öffnen des Datenmonitors) und **Letzte Änderungen im Speicher** (Länge der Liste der letzten Datenänderungen pro Verbindung).",
                    "**NodeSet-Editor**: **Vor dem Sichern eines NodeSets mit Validierungsfehlern fragen**.",
                    "**Standardwerte wiederherstellen…** setzt Server, Timeouts sowie Subscription- und Monitored-Item-Vorgaben zurück; Erscheinungsbild, Benachrichtigungen und Verlauf bleiben."
                ],
                tip: "Auto-Reconnect ist immer aktiv: Bricht eine Verbindung ab, verbindet die App neu (mit wachsenden Wartezeiten bis 30 s) und legt danach alle Subscriptions, Monitored Items und den Event-Monitor mit denselben Einstellungen wieder an. Werte und Sparklines laufen weiter. Ein Keepalive liest alle 10 s den Serverstatus, hält so ruhende Sessions offen und bemerkt einen stummen Server innerhalb eines Request-Timeouts. Einen Schalter dafür gibt es nicht."
            ),
            HelpSection(
                heading: "Verbindung",
                bullets: [
                    "**Timeouts**: Verbindungs-, Request- und Session-Timeout in Millisekunden für neue Verbindungen. Verbindungs- und Session-Timeout lassen sich im Verbindungsdialog unter **Erweiterte Einstellungen** pro Verbindung anpassen.",
                    "**Trennen**: **Fragen, bevor das Trennen Subscriptions oder eine Aufzeichnung beendet**.",
                    "**Start**: **Beim Start mit dem letzten Server verbinden** öffnet den Verbindungsdialog mit dessen Profil; du bestätigst mit **Verbinden**. **Ohne Bestätigung verbinden, wenn keine Eingabe nötig ist** verbindet dann von selbst, aber nur bei anonymer Anmeldung oder einem Passwort im Schlüsselbund und nur ohne Sicherheit oder mit einem schon vertrauten Server-Zertifikat.",
                    "**Arbeitsbereich**: **Letzten Arbeitsbereich eines Servers automatisch wiederherstellen** und **Letzte Sitzung beim Start wiederherstellen** (beide standardmäßig aus, siehe **Arbeitsbereiche & Monitor aller Server**)."
                ],
                tip: "Anwendungsname und Anwendungs-URI, mit denen sich der Client beim Server ausweist, legt die App selbst fest; sie sind nicht einstellbar."
            ),
            HelpSection(
                heading: "Überwachung",
                bullets: [
                    "**Subscription-Standardwerte**: das Publishing-Intervall für neue Subscriptions, also wie oft der Server Benachrichtigungen liefert.",
                    "**Monitored-Item-Standardwerte**: Sampling-Intervall (wie oft der Server auf Wertänderungen prüft; 0 = so schnell wie möglich) und Queue-Größe für neue Monitored Items.",
                    "**Ereignisse**: **Größe des Ereignisprotokolls** (1.000 bis 50.000 pro Verbindung) und **Dock-Symbol hüpfen lassen bei Ereignissen mit Schweregrad** (Aus, ≥ 500, ≥ 700, ≥ 900; nur wenn iOPCPlayer im Hintergrund ist)."
                ]
            ),
            HelpSection(
                heading: "Benachrichtigungen",
                bullets: [
                    "**Verbindungen**: **Bei Verbindungsverlust benachrichtigen** (optional erst nach einer Verzögerung, damit kurze Abbrüche still bleiben), **Benachrichtigen, wenn sie wiederhergestellt ist** und **Benachrichtigen, wenn ein Server ein Herunterfahren ankündigt**. Absichtliches Trennen meldet nichts.",
                    "**Alarme & Ereignisse**: **Bei neuen Alarmen benachrichtigen** ab einem **Mindest-Schweregrad** (braucht einen laufenden Event-Monitor).",
                    "**Performance-Test**: **Langzeit-Performance-Monitor beendet** meldet das Ende eines Langzeit-Monitors, während iOPCPlayer im Hintergrund ist; ein Klick öffnet das Fenster Performance-Test.",
                    "**Aufmerksamkeit**: **Ton abspielen** und **Kennzeichen am Dock-Symbol anzeigen** (zählt unquittierte Alarme aller Verbindungen oder zeigt „!“, solange eine Verbindung unterbrochen ist)."
                ],
                tip: "Benachrichtigungen entstehen nur auf diesem Mac; nichts wird über das Netzwerk gesendet. Sind sie in den Systemeinstellungen ausgeschaltet, führt **Mitteilungseinstellungen öffnen…** dorthin."
            ),
            HelpSection(
                heading: "Verlauf",
                bullets: [
                    "**Aufzeichnung**: **Neue Verbindungen im lokalen Verlauf aufzeichnen** und **Mac während der Aufzeichnung wach halten**.",
                    "**Lokaler Verlauf**: **Verlauf automatisch aufräumen** (beim Start und stündlich; laufende Sitzungen bleiben), **Sitzungen behalten für** (7 Tage bis 1 Jahr oder unbegrenzt), **Maximale Verlaufsgröße** (darüber werden die ältesten Sitzungen gelöscht) und **Aufzeichnung pausieren unter** einem Rest an freiem Speicherplatz. **Jetzt aufräumen…** räumt sofort auf.",
                    "**Speicher**: Anzahl der Einträge, Größe und Ort der Datenbank, **Optimieren…** und **Datenbank sichern…**."
                ]
            ),
            HelpSection(
                heading: "Sicherheit",
                bullets: [
                    "**Anwendungszertifikat**: wird bei der ersten sicheren Verbindung automatisch erzeugt; keine manuelle Einrichtung nötig. **Zertifikate verwalten…** zeigt, exportiert, erneuert oder importiert es.",
                    "**Server-Vertrauen**: unbekannte Server-Zertifikate fragen vor dem Verbinden nach; vertraute werden per SHA-256-Fingerabdruck gepinnt.",
                    "**Sicherheitsrichtlinie**: **Bevorzugte Richtlinie** (Keine, Basic256Sha256, Aes128-Sha256-RsaOaep, Aes256-Sha256-RsaPss). Nach **Suchen** im Verbindungsdialog ist der Endpunkt mit dieser Richtlinie vorausgewählt."
                ],
                tip: "Vertraute Zertifikate verwaltest du über **Verbindung ▸ Zertifikate…**."
            )
        ]
    )

    // 13 – Tastaturkürzel

    private static let shortcuts = HelpTopic(
        title: "Tastaturkürzel",
        icon: "keyboard",
        summary: "Alle Kürzel im Überblick.",
        sections: [
            HelpSection(
                heading: "Verbindung",
                bullets: [
                    "**⌘K** Verbinden…   ·   **⌥⌘K** Serververbindung hinzufügen…",
                    "**⇧⌘K** Trennen   ·   **⌥⇧⌘K** Serververbindung schließen",
                    "**⌘D** Server suchen   ·   **⌘I** Server-Info   ·   **⌥⌘R** Erneut verbinden bzw. Jetzt erneut versuchen",
                    "**⌥⌘→** / **⌥⌘←** Nächster / Vorheriger Server",
                    "**⌃⌥⌘S** Simulationsserver starten / stoppen",
                    "Ohne Kürzel: **Schreibschutz**, **Zertifikate…**, **Performance-Test…**, **Multi-Server-Stresstest…**, **Abfrage…**"
                ]
            ),
            HelpSection(
                heading: "Ablage",
                bullets: [
                    "**⌘N** Neues NodeSet · **⌘O** NodeSet öffnen… · **⌥⇧⌘I** In Projekt importieren…",
                    "**⌘S** NodeSet sichern · **⇧⌘S** NodeSet sichern unter…",
                    "**⇧⌘E** Als C++-Server-Code exportieren… · **Esc** bricht einen laufenden Export ab",
                    "Ohne Kürzel: **Arbeitsbereich sichern…**, **Arbeitsbereich öffnen…**, **Monitored Items ▸ In Datenmonitor importieren…** / **Aus Datenmonitor exportieren…**"
                ]
            ),
            HelpSection(
                heading: "Darstellung & Navigation",
                bullets: [
                    "**⌘1** Knoten-Browser · **⌘2** Attribute · **⌘3** Subscriptions · **⌘4** Ereignisse",
                    "**⌘5** Datenmonitor · **⌘6** Verlauf · **⌘7** Simulationsserver",
                    "**⌥⌘5** Datenmonitor-Bereich ein/aus · **⌃⌘S** Seitenleiste ein/aus",
                    "**⌘F** Knoten suchen… (im Datenmonitor: dessen Suchfeld)",
                    "Statusleiste: **Darstellung ▸ Statusleiste einblenden/ausblenden** (ohne Kürzel)."
                ]
            ),
            HelpSection(
                heading: "Knoten-Browser & Werte",
                bullets: [
                    "**⌘L** Adressleiste (↑/↓ wählen einen Vorschlag, ↩ öffnet, Esc schließt)",
                    "**⌥⌘F** Baum filtern (↩ listet die Treffer, auch **Ganzen Server durchsuchen**)",
                    "**⌘[** Zurück · **⌘]** Vorwärts · **⌘R** Knoten aktualisieren",
                    "**⌃⌘M** Auswahl zum Datenmonitor hinzufügen · **⌘C** ausgewählte Knoten als Tabelle kopieren",
                    "**⌘↩** Schreiben (Tab Wert) bzw. Methode aufrufen"
                ]
            ),
            HelpSection(
                heading: "Subscriptions & Datenmonitor",
                bullets: [
                    "**⇧⌘N** Neue Subscription… · **⇧⌘P** Publishing pausieren/fortsetzen · **⇧⌘R** Aktuellen Wert aktualisieren",
                    "**⌃⌘1** Tabelle · **⌃⌘2** Karten · **⌃⌘3** Dashboard · **⌃⌘P** Aktualisierung pausieren/fortsetzen",
                    "**⌘C** NodeIds der ausgewählten Elemente kopieren · **⌫** Überwachung der Auswahl stoppen",
                    "**⌥** beim Loslassen von Knoten: Subscription wählen"
                ]
            ),
            HelpSection(
                heading: "Fenster & Hilfe",
                bullets: [
                    "**⌘0** Hauptfenster anzeigen · **⌘,** Einstellungen · **⌘?** iOPCPlayer-Hilfe",
                    "**⇧⌘M** Methoden & Programme · **⇧⌘D** Datenpunkte · **⇧⌘O** Datenmonitor in eigenem Fenster öffnen",
                    "**⌥⇧⌘A** Monitor aller Server · **⌥⌘E** Profi-Editor-Fenster",
                    "**⌥⌘I** Details in den Ereignissen ein/aus",
                    "In **Datenpunkte**: **⌥⌘F** Suche · **⌘R** Neu scannen · **⌘L** Live. In **Methoden & Programme**: **⌘R** Neu laden.",
                    "In **Performance-Test** und **Multi-Server-Stresstest**: **⌘R** Start · **⌘.** Stopp. In den NodeSet-Editoren: **⌥⌘F** Suche im NodeSet · **⌘Z** Widerrufen."
                ]
            )
        ]
    )

    // English topics

    // 1 – Overview

    private static let enOverview = HelpTopic(
        title: "Overview",
        icon: "sparkles",
        summary: "What iOPCPlayer can do and what the typical workflow looks like.",
        sections: [
            HelpSection(
                paragraphs: [
                    "**iOPCPlayer** is a native macOS client and modelling tool for OPC UA. You can connect to real servers, browse the address space, read and write values, call methods, subscribe to data changes and alarms, and model your own NodeSets, host them in a built-in simulation server, and test against them."
                ]
            ),
            HelpSection(
                heading: "Not for safety-critical control",
                paragraphs: [
                    "iOPCPlayer is a tool for testing OPC UA connections, exploring servers and running benchmarks. It is **not certified or approved for industrial use** (for example to IEC 61508 or IEC 62443).",
                    "Do not use it to operate, control or safeguard machines, plants or processes where a failure could harm people, damage equipment or stop production."
                ],
                tip: "On live plants, connect with a **Read only (live plant)** profile: writing, method calls, acknowledging and node management are then blocked."
            ),
            HelpSection(
                heading: "Typical workflow",
                steps: [
                    "**Connect** to a server (or start the built-in simulation server).",
                    "**Browse** the address space and select a node.",
                    "**Read/write** values and **call methods**.",
                    "Create **subscriptions** and watch them live in the **Data Monitor**.",
                    "Receive **events / alarms**.",
                    "Everything is recorded in the **History**."
                ]
            ),
            HelpSection(
                heading: "New in 2.0",
                bullets: [
                    "**Connecting:** profiles under **Recent Servers**, password in the Keychain, **Find Servers…** via LDS, LDS-ME and Bonjour, **reverse connect** and profiles with **Read only (live plant)**.",
                    "**Certificates:** a warning with the old and the new fingerprint when a server certificate changes. Certificates outside their validity period can no longer be trusted.",
                    "**Reconnect:** subscriptions are kept, **Retry Now** (⌥⌘R) skips the wait. The **Communication Log** shows what the OPC UA stack logged.",
                    "**Node browser:** **Search Whole Server**, address bar with `nsu=` and browse paths (⌘L), filterable **References** tab, copy as a table, favorites per server, **Write Value…** and **Show Data Points Below** in the context menu.",
                    "**Writing & methods:** matrix and DateTime editors, Uncertain and GoodX status with the input argument results.",
                    "**Data Monitor:** trends with a time axis and time window, **Monitoring Settings…** per item, **Move to Subscription**, target subscription, ⌘C and CSV export.",
                    "**Events:** any notifier, **Acknowledge Selected…**, adjustable Event Log size, Dock icon for high-severity events.",
                    "**Server history:** aggregated values, **Load More**, chart, CSV/JSON export and deleting single values.",
                    "**Workspaces:** saved automatically per server, can be saved as a `.iopcworkspace` file, item lists as CSV or JSON, **All Servers Monitor** (⌥⇧⌘A).",
                    "**Read-Only Mode** per connection, macOS notifications, cleanup rules for the local history.",
                    "**Simulation server:** encryption, user login, optional access from the local network and server history for historizing variables."
                ]
            ),
            HelpSection(
                heading: "Sidebar sections",
                bullets: [
                    "**Servers**: with two or more connections, the list of all servers, with **Add Server…** below.",
                    "**Browse**: node browser and attributes.",
                    "**Monitor**: subscriptions, events, data monitor.",
                    "**Tools**: NodeSet import, NodeSet editor, Professional Editor, simulation server, history.",
                    "**Server** (at the bottom, while connected): connection and server information.",
                    "**Window** menu: **Methods & Programs** (⇧⌘M), **Data Points** (⇧⌘D), **Data Monitor in Separate Window** (⇧⌘O) and **All Servers Monitor** (⌥⇧⌘A)."
                ],
                tip: "The **Tools** work even without a connection, so you can model and export NodeSets entirely offline. The sidebar sections are not a **workspace**: a workspace saves the subscriptions and monitored items of a server, see **Workspaces & All Servers Monitor**."
            )
        ]
    )

    // 2 – Connecting

    private static let enConnecting = HelpTopic(
        title: "Connect to servers",
        icon: "bolt.horizontal.circle",
        summary: "Enter a server URL or pick a profile, choose an endpoint and authentication, connect (also to several servers at once).",
        sections: [
            HelpSection(
                heading: "Establishing a connection",
                steps: [
                    "Choose **Connection ▸ Connect…** (⌘K), the bolt button in the toolbar, or **Connect…** at the top of the sidebar.",
                    "Enter the **Server URL**, e.g. `opc.tcp://localhost:4840`, or pick a profile under **Recent Servers**: a click loads its settings and discovers the endpoints, a double-click connects right away. The first time, the dialog is pre-filled with the URL from **Settings ▸ General ▸ Default Server**.",
                    "Press **Discover**: the app queries the server's endpoints. Under **Select Endpoint** the endpoint you pick sets the **Security Mode** and **Security Policy**. The endpoint matching **Settings ▸ Security ▸ Preferred Policy** is preselected.",
                    "Choose the **Authentication**: Anonymous, Username/Password or Certificate.",
                    "For a running plant, turn on **Read only (live plant)** (see below).",
                    "If needed, adjust the timeouts (connect, session) under **Advanced Settings**.",
                    "Press **Connect**. If the attempt fails, the dialog names the cause and the service status; **Details** shows the log of the attempt."
                ],
                tip: "The traffic light at the top of the sidebar and in the status bar shows the state: **green** connected, **yellow** connecting or reconnecting, **red** not connected or failed. Right-click it for Connection Settings and Disconnect."
            ),
            HelpSection(
                heading: "Connection profiles (Recent Servers)",
                bullets: [
                    "Every server you connect to appears as a profile under **Recent Servers**, with endpoint, login, user name, timeouts, **Read only** and the reverse connect settings.",
                    "Context menu of a card: **Rename…** (an empty name shows the server's own name again), **Duplicate** (e.g. the same server with another user) and **Remove from Recent Servers**.",
                    "When you type the URL of a server that has a profile, the dialog offers **Use Saved Settings**.",
                    "**Remember password in Keychain:** the password is saved only after the server accepted the login. From then on the password field may stay empty; **Forget** deletes the saved password from the Keychain.",
                    "**File ▸ Open Recent** shows the same profiles. **Clear Recent** empties both lists."
                ]
            ),
            HelpSection(
                heading: "Find servers (LDS, LDS-ME, Bonjour)",
                paragraphs: [
                    "**Find Servers…** (network icon below the URL field) finds servers whose address you don't know. The menu command **Discover Servers** (⌘D) is something else: it opens the connection dialog and discovers the endpoints of the URL entered there."
                ],
                bullets: [
                    "Enter the **Discovery URL** of a discovery server (LDS) or of a server and press **Find Servers**: the list shows every server it knows (FindServers).",
                    "**Find on Network (LDS-ME)** asks a discovery server with the multicast extension for the servers on the network (FindServersOnNetwork).",
                    "**Bonjour** lists servers that announce themselves via mDNS on the local network.",
                    "**Use** takes the URL into the connection dialog. Pure clients can't be connected to."
                ]
            ),
            HelpSection(
                heading: "Reverse connect",
                paragraphs: [
                    "With **Connection Type ▸ Wait for Server (Reverse)** the server opens the connection to your Mac, e.g. when a firewall only allows connections out of the plant network."
                ],
                bullets: [
                    "**Listen on Port** (default 4844): configure the server to connect to `opc.tcp://<this Mac>:4844`.",
                    "**Expected Server URI:** the server's ApplicationUri. Other servers are rejected before any login is sent. Recommended.",
                    "**Wait up to** (seconds, default 60). **Stop Waiting** or **Disconnect** ends the wait.",
                    "**Security:** with Sign or Sign & Encrypt the server certificate must already be trusted (connect directly once, or import it under **Connection ▸ Certificates…**). The channel uses the security policy chosen in Settings."
                ]
            ),
            HelpSection(
                heading: "Read only (live plant)",
                bullets: [
                    "The switch in the connection dialog is saved in the profile and applies from the connect on. It blocks writing values, method calls, alarm acknowledgements, adding or deleting nodes and history updates. Reading, browsing, subscriptions and history reads keep working.",
                    "During a connection, **Connection ▸ Read-Only Mode** switches the mode. A lock in the status bar and the sidebar shows it (details under **Troubleshooting**)."
                ]
            ),
            HelpSection(
                heading: "Security",
                paragraphs: [
                    "For **Sign** or **Sign & Encrypt** the app **automatically** creates its own client instance certificate, no manual setup. On the first connect the **server certificate** is shown in a trust prompt (subject, SHA-256 fingerprint, validity). Verify the fingerprint with the server operator before trusting."
                ],
                bullets: [
                    "**None**: unencrypted, no certificate. Good for local tests and the built-in simulation server.",
                    "**Sign** / **Sign & Encrypt**: encrypted channel; the client certificate is created automatically (open62541 is built with mbedTLS).",
                    "**Trust-on-first-use:** **Trust & Connect** pins the server certificate by **SHA-256**, **Don't Trust** aborts. A secure connection trusts only the server's pinned certificate and imported CA certificates.",
                    "**Changed certificate:** if a known server (same address and port) later presents a different certificate, the red warning **The server certificate has changed** appears with **Previously trusted** and **Presented now** and both SHA-256 fingerprints. **Cancel** is the default (Return and Esc). **Replace Trusted Certificate…** asks a second time (**Replace and Connect**) and removes the old certificate from the trust list. Compare the new fingerprint with the server operator first.",
                    "**Validity:** a certificate outside its validity period (expired or not yet valid) can't be trusted, not even as an exception. Have the operator renew the server certificate, or check the clocks of the server and the Mac.",
                    "**Connection ▸ Certificates…** (also without a connection): the **Client Certificate** tab to view it, **Export…** it (DER or PEM, never the private key) for the server administrator, **Renew…** it and **Import…** your own certificate with its key. The **Trusted Servers** tab to review, **Revoke Trust** and **Import Certificate…**; an imported CA certificate trusts every server certificate it issued.",
                    "A **None** connection with username/password warns that the credentials are sent in **cleartext**."
                ],
                tip: "If the connection fails with **error 0x80120000 (BadCertificateInvalid)**, the server does not trust the app's certificate. Export the client certificate under **Connection ▸ Certificates…** and mark it as trusted on the server (many servers first put unknown client certificates under “Rejected”), then connect again. For local tests Security Mode **None** is enough."
            ),
            HelpSection(
                heading: "Local network",
                paragraphs: [
                    "The first time the app reaches a server or a PubSub multicast group on your local network, macOS asks whether iOPCPlayer may use the **local network**. Without this permission, connections into the LAN fail. Connections to `localhost` (e.g. the built-in simulation server) are not affected."
                ],
                tip: "If you declined, allow access later under **System Settings ▸ Privacy & Security ▸ Local Network** and connect again."
            ),
            HelpSection(
                heading: "Several servers at once",
                paragraphs: [
                    "iOPCPlayer can be connected to several servers in parallel. Each connection has its own address space, subscriptions, events, data types and its own recording in the history. The window always shows one server; the others keep running in the background."
                ],
                bullets: [
                    "**Add Server…** in the sidebar or **Connection ▸ Add Server Connection…** (⌥⌘K) opens the connection dialog for an additional connection. The server shown stays in the window until the new connection is up. Closed without connecting, the entry disappears again.",
                    "If you open the dialog on an existing connection and pick another server, the button reads **Open as Additional Connection**: the running connection stays. **Replace This Connection** ends it and connects here instead.",
                    "If the server is already open in another connection, the dialog offers **Show Connection**.",
                    "The sidebar lists every server with its own traffic light. A click shows that server in the window; **Connection ▸ Servers** and ⌥⌘→ / ⌥⌘← switch as well.",
                    "The window title, the Data Monitor, Methods & Programs and Data Points follow the server shown. Every connection remembers its selection and search.",
                    "Errors of a connection in the background appear as a notice with the server name.",
                    "**Close Server Connection** (⌥⇧⌘K, context menu or **Connection** menu) disconnects a connection and removes it from the list."
                ],
                tip: "Recording in the history can be switched per connection; every connected server writes its own session."
            ),
            HelpSection(
                heading: "Connection drops & reconnect",
                bullets: [
                    "When a connection drops, iOPCPlayer reconnects automatically, waiting 1 s up to 30 s between attempts. A banner shows the attempt, the next try and **values stale since …**; the views stay as they are.",
                    "After the reconnect, subscriptions, monitored items (with sampling, filter and mode) and the event monitor are restored; values and trends carry on.",
                    "**Retry Now** (in the banner or ⌥⌘R) tries at once and keeps the subscriptions. On permanent errors (login, certificate) the automatic reconnect stops, and the banner shows **Automatic reconnect stopped**.",
                    "**Reconnect** (⌥⌘R) on a live connection keeps the subscriptions as well. If you change the login or timeouts in the connection dialog during a reconnect, **Start New Session** begins a new session without the subscriptions.",
                    "**Disconnect** (⇧⌘K) asks first when subscriptions or a recording would end (can be turned off under **Settings ▸ Connection**)."
                ]
            ),
            HelpSection(
                heading: "Communication Log",
                bullets: [
                    "**Communication Log…** in the header of **Server Info** and in the connection dialog under **Advanced Settings** shows what the OPC UA stack logged for this connection (secure channel, session).",
                    "**Show** picks the lowest level (**Errors**, **Warnings**, **Info**, **Debug**); with Debug the stack writes extra lines while the window is open.",
                    "**Pause** stops adding lines, **Copy** copies the lines shown (e.g. for a support request), **Clear** empties the list."
                ]
            ),
            HelpSection(
                heading: "Multi-server stress test",
                paragraphs: [
                    "**Connection ▸ Multi-Server Stress Test…** puts load on several servers at the same time, **3 minutes** by default. The test opens its own additional sessions and doesn't disturb the connections in the main window."
                ],
                bullets: [
                    "**Servers:** every connected server (with its connection settings) plus addresses you add (without security, anonymously).",
                    "**Load:** duration (1 to 10 minutes), parallel clients per server (1 to 4) and requests per session (limited or as fast as possible).",
                    "**Workload:** read values (nodes per request), browse, and a subscription with a chosen number of monitored items and sampling interval. The node list is used for reading and the subscription.",
                    "**Result per server:** requests per second, latency p50/p95/p99/max, errors and error rate, notifications per second, connection drops and a verdict **Passed**, **Degraded** or **Failed**, plus a throughput chart and the most frequent error messages.",
                    "**Export Report** saves the result as JSON or CSV. ⌘R starts, ⌘. stops the test."
                ],
                tip: "Only load servers you are allowed to test, and never a running plant without approval. Each client opens one session for requests and, with Subscription on, a second one, so the measurement isn't skewed by the client's own event loop."
            ),
            HelpSection(
                heading: "More connection commands",
                bullets: [
                    "**Discover Servers** (⌘D): opens the dialog and starts searching for endpoints automatically.",
                    "**Server Info** (⌘I): tabs **Overview** (application name, URIs), **Endpoints**, **Namespaces**, **Capabilities** and **Status & Diagnostics**. **Capabilities** shows the reported profiles, operation limits and features (events, history, auditing, PubSub); anything the server doesn't report is shown as \"not reported\". **Status & Diagnostics** shows the server state, the service level and the diagnostics summary, updated every 5 s.",
                    "**Reconnect** (⌥⌘R, **Retry Now** during a reconnect) and **Disconnect** (⇧⌘K). **Disconnect** also cancels a connection attempt in progress or the wait for a reverse connect.",
                    "**Read-Only Mode** (no shortcut): switches the mode of the connection shown, also before connecting.",
                    "**Performance Test…** opens its own window and measures the connection shown in the main window, with two modes. **Read benchmark** (own session): reads the listed nodes (default `i=2258`, the server time) 10 to 5000 times in a row without a pause and shows p50/p95/max, throughput and a latency chart. **Long-run monitor**: reads the nodes at a fixed interval (0.5 s to 60 s) for 5 minutes to 24 hours or until stopped, counts errors and notifications, records every connection drop, reconnect and restored session and computes the availability. When a long-run monitor ends while iOPCPlayer is in the background, a notification appears; clicking it opens the window. The window explains under **How it measures** what exactly is measured; the result exports as JSON or CSV. ⌘R starts, ⌘. stops.",
                    "**Query…**: finds all instances of a type via the OPC UA Query service: enter the **Type NodeId** (e.g. `i=58` for BaseObjectType), optionally **Include subtypes** and cap **Max results**, then press **Run Query**. Matches are listed as NodeIds. Experimental: many servers reject Query with BadServiceUnsupported.",
                    "**File ▸ Open Recent** lists the server profiles with name and URL plus recently opened NodeSet files. A server entry opens the connection dialog with its profile (the connection starts only when you press **Connect**, the trust prompt is never skipped); if the server is already connected, it is shown. Hold ⌥ or use **Open as Additional Connection** to keep the running connection.",
                    "In an empty window, **Connect to …** opens the connection dialog with the last server's settings. **Settings ▸ Connection ▸ Launch** can offer this at launch."
                ]
            ),
            HelpSection(
                heading: "Server certificates (GDS Push)",
                paragraphs: [
                    "GDS Push (remote management of server certificates / trust lists) is performed through the **standard methods** of the `ServerConfiguration` object, no dedicated panel is required."
                ],
                steps: [
                    "Connect to the server (with admin rights).",
                    "In the node browser, navigate to **Server ▸ ServerConfiguration**.",
                    "Call the method (e.g. **CreateSigningRequest**, **UpdateCertificate**, **GetRejectedList**) via the context menu **Call Method…** and fill in the arguments."
                ],
                tip: "This reuses the existing generic method-call UI for GDS Push without a separate tool."
            )
        ]
    )

    // 3 – Browsing

    private static let enBrowsing = HelpTopic(
        title: "Browse the address space",
        icon: "list.bullet.indent",
        summary: "Navigate the node tree, search, filter, select and copy nodes.",
        sections: [
            HelpSection(
                paragraphs: [
                    "The **node browser** (⌘1) shows the address space as an expandable tree. Nodes are loaded on demand when you expand them."
                ],
                bullets: [
                    "**Expand the disclosure arrow** to load child nodes.",
                    "**Click** a node to show its details on the right. When you open a node by NodeId or search, the tree expands the path to it.",
                    "**⌘-click** / **⇧-click** selects several nodes. Dragging moves all selected nodes, e.g. into the **Data Monitor**.",
                    "The **search field** (⌥⌘F) filters the loaded tree by DisplayName, BrowseName and NodeId. Return or the button next to it lists all results, including those of the server search.",
                    "**Filter menu**: **Show Variables** / **Show Methods**; **Show Server NodeManagement Actions** adds the NodeManagement commands to the context menu.",
                    "**Quick navigation** to Objects, Types, Views and Server.",
                    "In the **Expand/Collapse** menu: **Expand All**, **Collapse All**, **Expand to Level 2** or **Expand to Level 3**.",
                    "**Refresh Tree** reloads and keeps expanded nodes and the selection.",
                    "**⌘C** copies the selected nodes as a table (NodeId, `nsu=` form, name, path, node class), e.g. for a spreadsheet."
                ]
            ),
            HelpSection(
                heading: "Context menu on a node",
                bullets: [
                    "**Copy Node ID**, **Copy Node ID (nsu=)**, **Copy Display Name**, **Copy Browse Path** and **Copy as Table**: with several nodes selected, for all of them.",
                    "**Read Value** and **Write Value…** (for variables). **Write Value…** opens the validated write editor as a dialog.",
                    "**Read Server History…** opens the **History** with the selected variables; **Recorded History of This Node…** shows the values recorded locally.",
                    "**Add to Data Monitor** (⌃⌘M): variables directly, objects and folders with all variables below them; applies to the whole selection. With several subscriptions, **Add to Subscription** picks the target subscription.",
                    "**Show Data Points Below** (for objects) opens the **Data Points** window and scans only this subtree.",
                    "**Use as Event Notifier** (for objects) puts the node into the event monitor and opens **Events**; turn it on there with **Apply Changes**. Disabled when the node's EventNotifier attribute does not allow events.",
                    "**Call Method…** (for methods).",
                    "**Add to Favorites**.",
                    "**Expand All**, **Collapse All** and **Refresh** for the subtree.",
                    "**Server NodeManagement**: create or delete nodes directly on the server (see below, only when turned on in the filter menu)."
                ],
                tip: "On a read-only connection, writing, method calls and node management are disabled in the menu. The back/forward arrows (⌘[ / ⌘]) in the address bar follow your navigation history, see **Address bar**."
            ),
            HelpSection(
                heading: "Create and delete nodes on the server",
                paragraphs: [
                    "The **Server NodeManagement** submenu in the context menu changes the address space of the connected server through the NodeManagement services (AddNodes/DeleteNodes). The server must support these services and grant the session the required rights."
                ],
                bullets: [
                    "**Add Object Here…** / **Add Variable Here…**: creates an object or a variable below the selected node: BrowseName, namespace, optionally a display name and a requested NodeId, for variables also the data type (e.g. Double, Int32, String).",
                    "**Delete Node on Server…**: permanently removes the node from the server after a **confirmation**."
                ],
                tip: "These commands change the real server. Try them against the built-in simulation server first."
            ),
            HelpSection(
                heading: "Search the whole server",
                paragraphs: [
                    "**Edit ▸ Find Node…** (⌘F) requires a connection and searches the loaded tree by DisplayName, BrowseName or NodeId (at least 2 characters). Narrow the scope to **All**, **Objects**, **Variables**, **Methods** or **Types**. A result (double-click or the arrow on the right) jumps straight to the node in the browser.",
                    "When the search only covers part of the server, **Search Whole Server** also scans the address space below Objects (in the search dialog and in the node browser's result list). The progress is shown above the results; **Cancel** stops the search and keeps the results so far."
                ],
                tip: "When the server's model changes, the search reports its index as outdated. While the Data Monitor is active, ⌘F puts the cursor into its search field instead."
            )
        ]
    )

    // 3b – Address bar

    private static let enAddressBar = HelpTopic(
        title: "Address bar",
        icon: "link",
        summary: "Go to a node by NodeId or browse path, use history, favorites and quick navigation.",
        sections: [
            HelpSection(
                paragraphs: [
                    "The **address bar** above the node browser shows the NodeId of the selected node and its path as a breadcrumb. Click a path element to jump to that node; its context menu copies the NodeId, the `nsu=` form or the browse path."
                ]
            ),
            HelpSection(
                heading: "Enter a NodeId or path",
                steps: [
                    "Click the NodeId on the left of the address bar or press ⌘L.",
                    "Enter a NodeId, e.g. `ns=2;s=MyNode`, `i=85` or `nsu=urn:example;i=5`, or a browse path such as `/Objects/2:Line1`. While you type, the bar suggests matching recently visited and already loaded nodes; Up and Down pick a suggestion.",
                    "Confirm with Return or the arrow. Esc or **Cancel** closes the input field."
                ],
                bullets: [
                    "Format: `ns=<n>;i=<number>`, `ns=<n>;s=<text>`, `ns=<n>;g=<GUID>` or `ns=<n>;b=<Base64>` (numeric, string, GUID, ByteString). Instead of `ns=<n>` you can write `nsu=<namespace URI>`, independent of the server's namespace index.",
                    "Without `ns=`, namespace 0 applies: `i=85` means `ns=0;i=85` (the Objects folder).",
                    "Browse paths start with `/`; each BrowseName is preceded by its namespace index (`2:Line1`). The server resolves the path (TranslateBrowsePaths).",
                    "Nodes that are not loaded yet are fetched from the server and selected in the browser.",
                    "Invalid input and unknown namespace URIs are reported directly below the address bar."
                ]
            ),
            HelpSection(
                heading: "Navigation & menus",
                bullets: [
                    "**Go Back** (⌘[) and **Go Forward** (⌘]) follow your navigation history.",
                    "**Browse History**: menu next to the arrows with the recently visited nodes to jump to directly.",
                    "**Favorites** are kept per server. The favorite button adds or removes the current node; the Favorites menu opens saved nodes, lists the favorites of other servers under **Other Servers** and offers **Export Favorites…** and **Import Favorites…**. **Clear All Favorites…** empties the list after a confirmation. Favorites from version 1.x belong to no server and are listed on every server until you remove them.",
                    "**Quick Navigation**: jumps to Objects, Types, Views or Server.",
                    "**Refresh Node** (⌘R): reloads the selected node.",
                    "**Recent Nodes**: menu next to Browse History with the recently visited nodes, independent of back and forward."
                ]
            )
        ]
    )

    // 4 – Reading/Writing

    private static let enReadingWriting = HelpTopic(
        title: "Read & write values",
        icon: "number",
        summary: "View the current value, data type, status and timestamp, and change writable variables.",
        sections: [
            HelpSection(
                heading: "Reading",
                steps: [
                    "Select a variable in the node browser.",
                    "Open the **Value** tab in the detail pane.",
                    "The current value, data type, status (Good/Bad) and server timestamp are shown.",
                    "Use the **Refresh** button (or ⇧⌘R) to read again."
                ],
                tip: "During a reconnect the tab shows **Stale (reconnecting)** and the value read last."
            ),
            HelpSection(
                heading: "Writing",
                paragraphs: [
                    "If the variable is writable (AccessLevel includes Write), an input field appears below the value. The right editor is derived from the server data type.",
                    "**Structures**, **enumerations** and **arrays** get a form pre-filled with the current value: one field per structure field, a picker for enumerations, and elements can be added and removed. **Reset to Current Value** discards the changes."
                ],
                steps: [
                    "Enter the new value (the type is validated).",
                    "Press **Write** (or ⌘↩). Invalid input (marked red) blocks writing. If a structure's current value can't be decoded, the form starts with default values and asks before writing."
                ]
            ),
            HelpSection(
                heading: "Matrices, arrays and timestamps",
                bullets: [
                    "**Matrix:** values with ValueRank ≥ 2 are edited as a matrix, two-dimensional ones as a grid of rows and columns. The number of elements stays fixed.",
                    "**Array:** values separated by `;` or new lines. If the input has a different length than the current array, **Write with New Length…** asks first.",
                    "**DateTime:** date and time from the picker, the seconds with milliseconds in the field next to it. The menu next to it offers **Now**, **No Time (null)**, `MaxDateTime` and **Copy as ISO 8601**.",
                    "**Write Value…** in the context menu of the node browser, the Data Monitor and the **All Servers Monitor** opens the same validated editor as a dialog."
                ],
                tip: "On a read-only connection, writing is turned off. If the AccessLevel allows writing but not for the logged-in user, the tab points to the UserAccessLevel."
            ),
            HelpSection(
                heading: "Attributes & references",
                bullets: [
                    "**Attributes** tab: NodeId, BrowseName, NodeClass, DataType, AccessLevel, WriteMask, Historizing and more.",
                    "**References** tab: forward and inverse references, filtered by **Reference Type**, **Direction** and **Filter targets**. Long lists load more with **Show … More**. Jump to the target via **Go**; the context menu offers **Show in Tree**, **Copy Node ID** (also `nsu=`) and **Copy Reference Type**.",
                    "**Info** tab: TypeDefinition, parent node, server information."
                ]
            )
        ]
    )

    // 5 – Methods

    private static let enCallingMethods = HelpTopic(
        title: "Call methods & programs",
        icon: "function",
        summary: "Call method nodes with input arguments and read output arguments.",
        sections: [
            HelpSection(
                steps: [
                    "Select a **method** node (or context menu **Call Method…**).",
                    "In the **Method** tab fill in the **Input Arguments**. Each argument has an editor that matches its data type, including the server's own **structures** (e.g. a 6-DoF type as a form with all fields), enumerations, arrays, matrices and DateTime.",
                    "Press **Call Method** (or ⌘↩). While a field holds an invalid value (marked red), calling stays disabled.",
                    "The **Output Arguments** and the status are shown."
                ]
            ),
            HelpSection(
                heading: "Status and argument results",
                bullets: [
                    "If the server returns a qualified status (**Uncertain**, or **Good** with a sub-code), the output shows a notice with the explained status. The call history then shows a warning icon.",
                    "If the server reports a result for individual input arguments, it is listed under **Input Argument Results** with the argument name and status.",
                    "On a read-only connection, method calls are blocked; the input fields stay editable. ConditionRefresh, ConditionRefresh2 and GetMonitoredItems stay allowed because they change nothing."
                ]
            ),
            HelpSection(
                paragraphs: [
                    "The method's parent object is determined automatically (required for the Call service). Every call, success or failure, is logged in **History ▸ Method Calls** with input/output arguments."
                ],
                tip: "Methods of the built-in simulation server are registered with their modelled signature and return successfully. Ideal for testing the call flow end to end."
            ),
            HelpSection(
                heading: "Methods & Programs window (⇧⌘M)",
                paragraphs: [
                    "**Window ▸ Methods & Programs** scans the address space automatically and lists all **programs** and **methods**, grouped by their object. Search and the All / Programs / Methods filter narrow the list. **Reload** (⌘R) scans again."
                ],
                bullets: [
                    "**Programs** (ProgramStateMachineType, objects in a “Programs” folder, or with CurrentState and Start/Halt/Reset) show their **current state** and **last transition** live, and all methods as actions.",
                    "Methods without parameters run directly; **Halt** and **Reset** ask first. Methods with parameters open the form via **Enter Inputs**.",
                    "The **Call History** lists every call with inputs and outputs; **Repeat Call** runs it again after a confirmation.",
                    "**Show in Browser** jumps to the node in the main window.",
                    "When the address space changes on the server, the window shows a notice with **Rescan**."
                ],
                tip: "Methods that can't run right now (Executable/UserExecutable = false) are disabled with an explanation. If the server rejects a call, the message shows the OPC UA status name with code and a plain-language reason (e.g. `BadInvalidState (0x80AF0000)`: the program is in a state in which this isn't allowed) and, for input errors, the argument concerned."
            )
        ]
    )

    // 5b – Custom data types & data points

    private static let enCustomTypes = HelpTopic(
        title: "Custom data types & data points",
        icon: "square.stack.3d.up",
        summary: "Read and write the server's structures and enumerations, and see all data points at a glance.",
        sections: [
            HelpSection(
                heading: "Custom data types",
                paragraphs: [
                    "Servers often define their own **structures** (e.g. a position with six axes), **unions** and **enumerations**. iOPCPlayer reads their definition from the server automatically (DataTypeDefinition attribute, or the data type dictionary on older servers) and shows values with all fields: in the detail pane, the Data Monitor, method results and events.",
                    "When writing and calling methods these types appear as a form. Custom simple types (e.g. an alias of Double) are written with their base type."
                ]
            ),
            HelpSection(
                heading: "Data Points window (⇧⌘D)",
                bullets: [
                    "**Data Points**: all variables below Objects as a table or **grouped by object**, with data type, value, status, source time and access. Search, and filter by data type, **Writable**, **Logged** and **Custom Types**.",
                    "**Live** (⌘L) reads the visible data points periodically (1, 2 or 5 s); **Read Values** reads once. ⌥⌘F puts the cursor into the search, **Rescan** (⌘R) scans again.",
                    "**Show Data Points Below** in the node browser's context menu scans only the subtree below an object.",
                    "When the address space changes on the server, the window shows a notice with **Rescan**.",
                    "Context menu: **Add to Data Monitor**, **Log Changes**, **Write…**, **Copy NodeIds**, **Show in Browser**. Rows can be dragged into the Data Monitor. On a read-only connection **Write…** is disabled.",
                    "**Change Log**: the marked nodes and their recent value changes, with the **Record Session** and **Record only marked nodes** switches.",
                    "**Server Types**: **Identify Server Types** reads every structure and enumeration of the server and shows its fields or values."
                ],
                tip: "“Log Changes” monitors the data point and stores every change in the recorded session (see **History & logging**)."
            )
        ]
    )

    // 6 – Subscriptions

    private static let enSubscriptions = HelpTopic(
        title: "Subscriptions",
        icon: "bell.badge",
        summary: "Subscribe to data changes, with publishing interval, lifetime, keep-alive and filters.",
        sections: [
            HelpSection(
                heading: "Creating a subscription",
                paragraphs: [
                    "All parameters are passed through to the server (OPC UA Part 4 §5.13.2). The created subscription shows interval, keep-alive, lifetime and priority in the list; when the server changed a value, the requested one is shown in parentheses."
                ],
                steps: [
                    "Open **Monitor ▸ Subscriptions** (⌘3).",
                    "Press **New Subscription** (⇧⌘N).",
                    "Set **Publishing Interval** (pre-filled with the default from Settings), **Lifetime Count**, **Max KeepAlive Count**, **Max Notifications / Publish** and **Priority**.",
                    "Enable/disable **Publishing Enabled**.",
                    "Press **Create**."
                ]
            ),
            HelpSection(
                heading: "Managing subscriptions",
                bullets: [
                    "**Edit Subscription…** changes the interval, lifetime, keep-alive and priority of an existing subscription; **Granted by the Server** shows what the server accepted.",
                    "**Add New Items Here** makes the subscription the **Target for new items**: **Add to Data Monitor**, drag and drop and imported item lists go there. iOPCPlayer remembers the choice per server.",
                    "**Delete Subscription…** removes it with its monitored items on the server after a confirmation.",
                    "If the server drops a subscription, iOPCPlayer re-creates it automatically (**Waiting to Be Re-created**, with **Retry Now**)."
                ]
            ),
            HelpSection(
                heading: "Monitored items",
                bullets: [
                    "Add a variable from the browser via context menu **Add to Data Monitor** (⌃⌘M), or drag it into the Data Monitor.",
                    "New items take the **Sampling Interval** and **Queue Size** from Settings.",
                    "**Item Settings…**, or **Monitoring Settings…** in the Data Monitor: sampling interval, queue size, **Discard Oldest**, **Monitoring Mode** (Disabled/Sampling/Reporting) and the **DataChange Filter** with trigger (Status / Status + Value / Status + Value + Timestamp) and deadband (Absolute/Percent). The values the server granted are shown below.",
                    "**Move to Subscription** re-creates the selected items in another subscription with the same settings, then removes them here.",
                    "**Stop Monitoring** removes the item. Select several items (⌘-click, ⇧-click for a range, also on the cards) and remove them together with **Stop Monitoring N Items** in the context menu or ⌫; the list under **Subscriptions** works the same way."
                ],
                tip: "Use ⇧⌘P to pause/resume publishing of all subscriptions."
            )
        ]
    )

    // 7 – Data Monitor

    private static let enDataMonitor = HelpTopic(
        title: "Data Monitor",
        icon: "chart.line.uptrend.xyaxis",
        summary: "Live values of all monitored items with sparklines, trends and statistics.",
        sections: [
            HelpSection(
                paragraphs: [
                    "The **Data Monitor** (⌘5) shows all monitored items from all subscriptions live. Each data change is added to the time series exactly once."
                ],
                bullets: [
                    "**Cards** (⌃⌘2): a tile per item with a large value, trend arrow, sparkline and min/max/avg.",
                    "**Table** (⌃⌘1): compact table with status, value, trend and timestamp.",
                    "**Dashboard** (⌃⌘3): a trend chart for the selected item plus the item list.",
                    "**Search** filters by name/NodeId; ⌘F puts the cursor into it while the Data Monitor is active.",
                    "**Pause updates** (⌃⌘P) freezes the value display **and** the sparklines; **Resume updates** shows live values again.",
                    "Show/hide **timestamps** (default under **Settings ▸ General**).",
                    "Structures show their fields; the list button next to them opens all fields as a tree."
                ],
                tip: "Numeric and boolean values are extracted from the typed value, so the simulation server's sine/counter/toggle signals appear immediately as clean curves."
            ),
            HelpSection(
                heading: "Trends",
                bullets: [
                    "The dashboard shows the trend of the selected item with a time axis. Select several items to share one chart (up to 8 curves); **Normalize** scales each curve to 0–100 % of its range.",
                    "**Time Window** 1 min, 5 min, 15 min or 1 h; **Zoom In** and **Zoom Out** switch the window. The last hour is kept.",
                    "The trend's export menu offers **Export Trend as CSV…**, **Export Chart as PNG…** and **Copy Trend Data**.",
                    "Min, max and avg on the cards cover the time since the item was added or since **Reset Trends and Statistics…**."
                ]
            ),
            HelpSection(
                heading: "Item actions",
                bullets: [
                    "Context menu of an item: **Show in Node Browser**, **Show Attributes**, **Open History** (opens the server history with this node), **Write Value…**, **Monitoring Settings…**, **Copy Node ID**, **Copy Value**.",
                    "For Boolean values, **Toggle to True…** or **Toggle to False…** flips the value after a confirmation.",
                    "For several selected items: **Open History for N Items**, **Copy N Node IDs**, **Copy N Items as Text**, **Export as CSV…**, **Move N Items to Subscription** and **Stop Monitoring N Items**.",
                    "**⌘C** copies the NodeIds of the selection, one per line; spreadsheets get rows with all columns.",
                    "The **Export, copy and reset** menu in the toolbar: **Copy Items as Text**, **Export Items as CSV…**, **Reset Trends and Statistics…** and **Stop Monitoring All Items…**.",
                    "On a read-only connection, writing and toggling are disabled."
                ]
            ),
            HelpSection(
                heading: "Adding by drag and drop",
                bullets: [
                    "Drag nodes from the **node browser** (also several at once) or rows from the **Data Points** window into the Data Monitor.",
                    "An object or folder adds **all data points below it**. From 100 data points the app asks first; the progress can be cancelled.",
                    "New items go to the **Target Subscription**. With several subscriptions, the **Target** button in the toolbar picks it (**Add New Items To**); the choice applies per server.",
                    "Hold ⌥ when you drop to choose the subscription in **Add to Which Subscription?**.",
                    "Nodes that are already monitored are skipped; a message summarises the result."
                ]
            ),
            HelpSection(
                heading: "During a reconnect",
                bullets: [
                    "The values stay and turn grey; they are the last ones received.",
                    "After the reconnect, iOPCPlayer re-creates the items with their settings (**Restoring monitored items…**). Items that could not be created yet are retried automatically."
                ]
            ),
            HelpSection(
                heading: "Separate window, compact & sorting",
                bullets: [
                    "**Data Monitor Panel** (⌥⌘5 or the chart button in the toolbar) shows the Data Monitor on the right or, with the switch button in the panel, across the top above the content, with cards, table and dashboard. Values stay visible while you browse. Nodes can be dragged straight into the panel.",
                    "**Open in Separate Window** (⇧⌘O) moves the Data Monitor into its own window; **Move Back to Main Window** or closing the window brings it back. Item lists (CSV, JSON, `.iopcworkspace`) can be dropped onto this window too.",
                    "**Layout and Sort Order**: density **Standard** or **Compact** (more items per screen, optionally without sparklines) and sorting.",
                    "View mode, sorting, search and selection are kept when you switch tabs."
                ]
            )
        ]
    )

    // 8 – Events & Alarms

    private static let enEventsAlarms = HelpTopic(
        title: "Events & alarms",
        icon: "exclamationmark.triangle",
        summary: "Server events and alarms with all fields, current alarm states and filters.",
        sections: [
            HelpSection(
                heading: "Set up the event monitor",
                paragraphs: [
                    "The status button in the toolbar (“Not Monitoring” or “Monitoring …”) opens the **Event Monitor Settings**: **notifier**, event type (standard types or the server's own **Server Types**), the returned **Fields** and a server-side **Severity** filter.",
                    "The type filter (OfType) and the severity filter run on the server, which only sends matching events. When you pick a server type, its own fields are requested automatically."
                ],
                steps: [
                    "Open **Monitor ▸ Events** (⌘4).",
                    "Press the status button and choose notifier, type and fields.",
                    "Press **Start Event Monitoring** or **Apply Changes**: the running monitor is replaced, so events don't arrive twice."
                ]
            ),
            HelpSection(
                heading: "Notifier",
                bullets: [
                    "The default is the Server object (`i=2253`), which reports all events of the server; the **Server** button sets it again.",
                    "For a part of the plant (e.g. an area), type the NodeId of an object with the EventNotifier attribute, select it in the node browser and press **Use Selected**, or drop a node onto the event monitor button.",
                    "Faster: **Use as Event Notifier** in the node browser's context menu, then **Apply Changes**."
                ]
            ),
            HelpSection(
                heading: "Viewing events",
                bullets: [
                    "**Event Log**: every notification as a table with time, severity, source, message, event type, condition and state. Events without a Time field show **(no time)** and sort last by time.",
                    "**Alarms**: the current state of each condition. **Refresh Conditions** asks the server for the current states (ConditionRefresh); **Show Cleared** includes inactive, acknowledged alarms.",
                    "State badges: **Active/Inactive**, **Acknowledged/Unacknowledged**, **Confirmed**, **Shelved**, **Suppressed**. The **State Filter** shows e.g. only active or unacknowledged alarms. The sidebar counts the unacknowledged alarms.",
                    "The **details** (⌥⌘I) show **all fields** of the selected event, structures as a tree, plus the condition history; **Copy as Text** and **Copy as JSON**.",
                    "For alarms: **Acknowledge**, **Confirm**, **Add Comment**, **Enable/Disable** and shelving, in the context menu and in the details. Disabling and shelving suppress alarms on the plant, so they ask for confirmation first.",
                    "Select several alarms and press **Acknowledge Selected…** to acknowledge them together, with an optional comment and progress.",
                    "Received events are logged in the **History**."
                ],
                tip: "Enable **Generate events and alarms** in the simulation server to periodically produce test events with varying severity and changing alarm states."
            ),
            HelpSection(
                heading: "More actions",
                bullets: [
                    "The **More Actions** menu in the toolbar offers **Export Shown Events as CSV…**, **Export Shown Events as JSON…**, **Acknowledge All Shown Alarms…**, the **Event Log Size** (1,000 to 50,000 events per connection, default 5,000; older ones are dropped first) and **Bounce Dock Icon for New Events** (from severity 500, 700 or 900, only while iOPCPlayer is in the background).",
                    "Both settings are also under **Settings ▸ Monitoring ▸ Events**.",
                    "On a read-only connection, acknowledging, confirming and the other alarm actions are disabled; receiving events and **Refresh Conditions** keep working."
                ]
            )
        ]
    )

    // 8b – Workspaces & All Servers Monitor

    private static let enWorkspaces = HelpTopic(
        title: "Workspaces & All Servers Monitor",
        icon: "rectangle.stack",
        summary: "Save and restore the monitored items per server, share them as a file and see all servers in one table.",
        sections: [
            HelpSection(
                paragraphs: [
                    "A **workspace** records what you monitor on a server: subscriptions, monitored items with their settings (sampling, queue, filter, mode), the event monitor and the logged nodes. It has nothing to do with the sidebar sections (Browse, Monitor, Tools)."
                ]
            ),
            HelpSection(
                heading: "Automatic per server",
                bullets: [
                    "iOPCPlayer saves the workspace of every server (per endpoint URL) on this Mac: shortly after each change, on disconnect and on quit. Passwords stay in the Keychain.",
                    "The next time you connect to that server, a banner asks **Restore last workspace (N items)?**. **Restore** re-creates the subscriptions, items and event monitor.",
                    "With **Not Now** you keep working without the saved items; your next changes replace the saved workspace.",
                    "With **Settings ▸ Connection ▸ Restore a server's last workspace automatically** this happens without asking.",
                    "An empty list after a disconnect or reconnect never overwrites the saved workspace. A reconnect keeps the subscriptions anyway, so no banner appears then."
                ]
            ),
            HelpSection(
                heading: "Last session at launch",
                bullets: [
                    "With **Settings ▸ Connection ▸ Restore the last session at launch** (off by default), a banner **Restore the last session?** offers the servers that were open at quit.",
                    "**Connect** connects these servers and restores their items. Servers that need a login or a certificate decision open the connection dialog one after the other. **Dismiss** drops the offer.",
                    "If you connect one of these servers by hand while the banner is shown, its items are restored as well.",
                    "When the banner already offers the last server, **Connect to the last server at launch** does not open a second dialog."
                ]
            ),
            HelpSection(
                heading: "Workspace files",
                bullets: [
                    "**File ▸ Save Workspace…** saves every open server with a session into a `.iopcworkspace` file: the profile without the password (URL, security, login, user, read only, name, reverse connect), subscriptions, items, the event monitor and logged nodes.",
                    "**File ▸ Open Workspace…** or a double-click on the file in the Finder opens it. Per server: if it is already connected, the items are added (duplicates are skipped). Without security, with an anonymous login and without reverse connect, iOPCPlayer connects directly. Otherwise the connection dialog opens, one server after the other; the trust prompt and login work as usual, and missing profiles are created without a password.",
                    "A server that can't be reached doesn't hold up the others.",
                    "NodeIds are saved with their namespace URI (`nsu=`) and mapped again on the server. Items with a namespace the server doesn't know are reported and not created. Files of a newer version are refused with a message."
                ]
            ),
            HelpSection(
                heading: "Item lists (CSV, JSON)",
                bullets: [
                    "**File ▸ Monitored Items ▸ Import into Data Monitor…** reads a list into the target subscription of the connection shown. **Export from Data Monitor…** saves its items as CSV or JSON, depending on the file extension.",
                    "CSV columns: `NodeId`, `DisplayName`, `SamplingInterval`, `QueueSize`, `DiscardOldest`, `Trigger`, `DeadbandType`, `DeadbandValue`, `MonitoringMode`. The header row is optional (without it, NodeId and name apply). Separator comma, semicolon or tab, a decimal comma is allowed, lines starting with `#` are comments.",
                    "JSON: an array of objects with the same fields (`nodeId`, `displayName`, …) or simply an array of NodeIds.",
                    "NodeIds in `nsu=` or `ns=` form; at most 10,000 items per file. On export, cells a spreadsheet would run as a formula get an apostrophe.",
                    "CSV, JSON and `.iopcworkspace` files can also be dropped onto the Data Monitor window (⇧⌘O)."
                ]
            ),
            HelpSection(
                heading: "All Servers Monitor (⌥⇧⌘A)",
                bullets: [
                    "**Window ▸ All Servers Monitor** shows the items from the Data Monitors of all connections in one table: server, name, value, status, source and server time, NodeId. The field at the top filters by server, name or NodeId.",
                    "During a reconnect or after a disconnect, the row shows a clock icon (**Connection interrupted: last known value**) and the last value in grey.",
                    "Context menu: **Show in Data Monitor**, **Open History**, **Write Value…** (disabled on read-only connections), **Compare on Other Servers…**, **Copy NodeId** and **Stop Monitoring** (also with ⌫). Every action runs on the item's own connection.",
                    "**Trend:** select items of different servers. Up to 8 curves appear in one chart, each shifted by its server's clock offset to the Mac's time; **Time Window** and **Normalize** work as in the Data Monitor.",
                    "**Compare on Other Servers…** (with two or more connected servers) looks for the node with the same browse path on the other connections, or else the same NodeId (marked **same NodeId**). The values are shown side by side and read once a second; **Monitor on Other Servers** adds the nodes found to the Data Monitors of their servers."
                ],
                tip: "This lets you compare identical plants with the same model (e.g. several lines) directly, even when the servers use different namespace indexes."
            )
        ]
    )

    // 9 – Modelling

    private static let enModeling = HelpTopic(
        title: "Create & edit NodeSets",
        icon: "cube.transparent",
        summary: "Build your own information models: types, objects, variables, methods, references.",
        sections: [
            HelpSection(
                heading: "Editors",
                bullets: [
                    "**NodeSet Editor**: lightweight editor to create/edit individual nodes. **Create with Wizard** guides you through creating a node in four steps (node type, identity, properties, review) and reports input errors before the node is created.",
                    "**Professional Editor**: full modelling with types, events, state machines and programs; also as a separate window (⌥⌘E).",
                    "**NodeSet Import**: load and inspect existing NodeSet2.xml files in the import tab; **Open in Professional Editor** hands the imported NodeSet to the Professional Editor for editing. **File ▸ Open NodeSet…** (⌘O), by contrast, opens a file directly in the Professional Editor."
                ]
            ),
            HelpSection(
                heading: "Modelling a node",
                bullets: [
                    "Choose the **NodeClass** (Object, Variable, Method, ObjectType, VariableType, ReferenceType, DataType, View).",
                    "Set BrowseName, DisplayName, description, DataType, value, AccessLevel, ValueRank, WriteMask.",
                    "Add **references** (HasComponent, HasProperty, HasTypeDefinition, Organizes …) with direction and target.",
                    "**Modeling Rule** for instance declarations (Mandatory/Optional …).",
                    "For **methods**: define input and output arguments.",
                    "For **DataTypes**: structure fields / enum values."
                ]
            ),
            HelpSection(
                heading: "Saving & exporting",
                bullets: [
                    "**Save NodeSet** (⌘S) saves to the open file, **Save NodeSet As…** (⇧⌘S) as a new NodeSet2.xml. While the classic NodeSet Editor is in front, both apply to its NodeSet, otherwise to the project in the Professional Editor.",
                    "**Open NodeSet…** (⌘O) replaces the open project (asks when there are unsaved changes). **Import into Project…** (⌥⇧⌘I) merges a file into the open project; nodes whose NodeId already exists are skipped.",
                    "If the NodeSet has validation errors, iOPCPlayer asks before saving (**Save Anyway**). **Don't ask again** turns the question off; turn it on again under **Settings ▸ General ▸ NodeSet Editor**.",
                    "**Export as C++ Server Code…** (⇧⌘E): generated open62541 code. Esc or **Cancel** stops a running export; nothing is written then.",
                    "Changes in the editors can be taken back with **Edit ▸ Undo** (⌘Z). If iOPCPlayer ends before saving, the Professional Editor offers **Restore Unsaved Project?** the next time it opens."
                ],
                tip: "The active model from both editors is immediately available to load in the simulation server."
            )
        ]
    )

    // 9b – NodeSet manipulation

    private static let enNodeSetManipulation = HelpTopic(
        title: "NodeSet manipulation",
        icon: "square.stack.3d.up.badge.a",
        summary: "Concrete recipes: build types, instances, variables, methods, DataTypes and references.",
        sections: [
            HelpSection(
                heading: "Create a new NodeSet",
                steps: [
                    "Open the **Professional Editor** (⌥⌘E) or the **NodeSet Editor** under Tools.",
                    "Set the project header: **Namespace URI** (e.g. `http://example.com/UA/`), **Version** and **publication date**.",
                    "Optionally maintain **aliases** (e.g. `Double → i=11`) and **NamespaceUris**. They make references more readable and the export more compact."
                ],
                tip: "Assign NodeIds in **your** namespace (ns≥1). Namespace 0 is reserved for the standard. Every NodeId must be unique."
            ),
            HelpSection(
                heading: "ObjectType with components (modelling)",
                steps: [
                    "Create a node of NodeClass **ObjectType**, set BrowseName/DisplayName, optionally **Is Abstract**.",
                    "Derive it from the appropriate base type via **HasSubtype** (default: BaseObjectType).",
                    "Add components: reference **HasComponent** (objects/variables/methods) or **HasProperty** (properties).",
                    "Choose the **Modeling Rule** for each instance declaration (Mandatory, Optional, MandatoryPlaceholder …). The export automatically emits the correct HasModellingRule reference (i=78/i=80/…)."
                ]
            ),
            HelpSection(
                heading: "VariableType",
                bullets: [
                    "NodeClass **VariableType**, derive from BaseDataVariableType (or your own) via **HasSubtype**.",
                    "Set **Data Type**, **Value Rank** and optionally a default **Value**.",
                    "Referenced via **HasTypeDefinition** when instantiating."
                ]
            ),
            HelpSection(
                heading: "Create an instance from a type",
                steps: [
                    "Create a node of NodeClass **Object** (or **Variable**).",
                    "Set **Parent Node ID** to the parent node.",
                    "Choose the placement reference (HasComponent / HasProperty / Organizes …). The inverse reference to the parent determines the actual reference type.",
                    "Point **HasTypeDefinition** at the ObjectType/VariableType."
                ],
                tip: "The simulation server takes the TypeDefinition and placement reference type 1:1 from the model. The instance appears in the browser with its real type."
            ),
            HelpSection(
                heading: "Variable with value, type and array",
                bullets: [
                    "**Data Type** as an alias (`Double`) or NodeId (`i=11`).",
                    "**Value** as text, converted type-correctly when loading into the sim server.",
                    "Set **Access Level** (Read/Write …) and **Write Mask**.",
                    "**Value Rank**: −1 scalar, 1 one-dimensional array, ≥2 matrix; provide **Array Dimensions**."
                ]
            ),
            HelpSection(
                heading: "Method with arguments",
                steps: [
                    "Create a NodeClass **Method**, attach it under an object/ObjectType via **HasComponent**.",
                    "Define **Input Arguments**: name, DataType, ValueRank, description.",
                    "Define **Output Arguments** the same way.",
                    "In the sim server the method is registered with the full signature. The Call service validates argument count/types."
                ]
            ),
            HelpSection(
                heading: "ReferenceType & DataType",
                bullets: [
                    "**ReferenceType**: NodeClass ReferenceType, set **Symmetric**/**Inverse Name**, derive from References/HierarchicalReferences.",
                    "**DataType (structure)**: create structure fields with name, DataType, ValueRank, Optional/Union.",
                    "**DataType (enumeration)**: create enum values with name and numeric value."
                ]
            ),
            HelpSection(
                heading: "Managing references",
                bullets: [
                    "Any references per node: reference type (HasComponent, HasProperty, HasTypeDefinition, Organizes, HasNotifier, GeneratesEvent …), **Forward** (off for an inverse reference) and **Target NodeId**.",
                    "The target is resolved live and shown with a readable name.",
                    "When loading into the sim server the complete reference graph is replicated (duplicates are ignored)."
                ]
            ),
            HelpSection(
                heading: "Import, check, export",
                steps: [
                    "Load an existing **NodeSet2.xml** via **File ▸ Open NodeSet…** (⌘O) (it opens in the **Professional Editor**) or import it in the **NodeSet Import** tab and hand it over with **Open in Professional Editor**, then keep editing it.",
                    "Watch for NodeId uniqueness and existing reference targets.",
                    "**Save NodeSet As…** (⇧⌘S) as NodeSet2.xml (UA Part 6 §F).",
                    "**Export as C++ Server Code…** (⇧⌘E) for open62541.",
                    "**Load into the sim server → start → connect** and test the model end to end."
                ],
                tip: "Loading order is automatic: types first (DataType → ReferenceType → ObjectType → VariableType), then instances. So HasTypeDefinition targets exist in time."
            )
        ]
    )

    // 10 – Simulation server

    private static let enSimulationServer = HelpTopic(
        title: "Simulation server",
        icon: "server.rack",
        summary: "Host and test your modelled NodeSet in a real, built-in OPC UA server.",
        sections: [
            HelpSection(
                paragraphs: [
                    "The **simulation server** loads your model into a locally running OPC UA server (open62541), so you can test the complete flow without an external server: model → load → start → connect → browse/read/subscribe."
                ],
                steps: [
                    "Open **Tools ▸ Simulation Server** (⌘7).",
                    "**Load Model into Server** (loads the active NodeSet incl. TypeDefinitions, references and method signatures), or **Load from File…**. A running load can be stopped with **Cancel Load**.",
                    "Choose a port (default 4840) and press **Start Server**. If the port is taken, **Use Next Free Port** helps.",
                    "**Connect Client to this Server** opens the connection dialog, prepared for the server's endpoint; press **Connect** there. An existing connection to another server stays open.",
                    "Browse, read, subscribe, just like a real server."
                ],
                tip: "**Connection ▸ Start Simulation Server** (⌃⌥⌘S) starts the server from any tab and loads the editor model if the server holds none yet. While it runs, the same command stops it (**Stop Simulation Server**)."
            ),
            HelpSection(
                heading: "Quick start via demo",
                bullets: [
                    "**Try Demo Now**: loads the built-in sample model and starts the server in one click; then choose **Connect Client to this Server** and press **Connect** in the connection dialog.",
                    "**Load Demo Model**: only loads the sample model into the server without starting it."
                ]
            ),
            HelpSection(
                heading: "Simulation",
                bullets: [
                    "**Animate variable values**: drives scalar numeric and boolean variables (numbers swing around their initial value, integers count up, booleans toggle, enumerations cycle through their values) so subscriptions show real live data. Variables a client wrote keep their value.",
                    "**Generate events and alarms**: fires an event every 3 seconds with varying severity (source and type can be chosen) and switches modelled alarm conditions between active and inactive, so acknowledge and confirm can be tested.",
                    "**Publish via PubSub (UADP)**: publishes the loaded numeric/boolean variables as a UADP DataSet over UDP multicast (interval and multicast URL configurable); can only be enabled after the server has started.",
                    "**Subscribe via PubSub**: receives a UADP DataSet from this app's own publisher or an external one (Sub URL) and mirrors each field into the browsable “PubSubSubscribed” folder.",
                    "**Server history:** variables with **Historizing** set in the model keep their values in memory (up to 1000 values per variable, at most 500 variables). They can be read in **Server History**, also with HistoryUpdate.",
                    "**Server Log** shows the server's messages; **Copy Log** copies them."
                ],
                tip: "If the server does not bind (status shows an error instead of “Running”), the port is usually in use; a different port helps. For PubSub multicast, macOS asks for access to the **local network** the first time; without this permission no packets are sent or received."
            ),
            HelpSection(
                heading: "Security & network",
                bullets: [
                    "**Encrypt connections** offers Basic256Sha256, Aes128-Sha256-RsaOaep and Aes256-Sha256-RsaPss (Sign and Sign & Encrypt) with a self-signed server certificate, to test certificate trust and secure connections. Optionally also an unencrypted endpoint; without **Accept every client certificate** the server trusts only this app's own client certificate.",
                    "**Require user login** refuses anonymous sessions; the client logs in with the **User** entered. The password is kept in the Keychain.",
                    "**Allow connections from the local network:** by default the server only listens on this Mac. Network access requires encryption and a user login, because the model is writable.",
                    "These settings apply the next time the server starts."
                ]
            ),
            HelpSection(
                heading: "Reverse connect",
                bullets: [
                    "The **Reverse Connect** card lets the running server dial a client that waits for it, e.g. the connection dialog in **Reverse Connect** mode on port 4844. Enter the **Client URL** with its port (default opc.tcp://localhost:4844) and press **Add**.",
                    "The server dials every listed client until you remove it or stop the server. It dials other computers only when **Allow connections from the local network** was on at start."
                ]
            )
        ]
    )

    // 11 – History

    private static let enHistory = HelpTopic(
        title: "History & logging",
        icon: "clock.arrow.circlepath",
        summary: "Local log of data changes, events, connections and method calls, plus the server history.",
        sections: [
            HelpSection(
                paragraphs: [
                    "The **History** (⌘6) stores app activity in a local SQLite database (timestamps to the millisecond) and can additionally query the **server history** (HistoryRead). The **Source** picks **Local DB**, **Sessions** or **Server History**."
                ],
                bullets: [
                    "**Local DB** with tabs: **Events**, **Data Changes**, **Connections**, **Method Calls**.",
                    "**Sessions**: every connection is recorded as a session: data changes, events, writes, method calls and connection/subscription messages in one timeline with filters by kind and search.",
                    "The **search** field filters the current table.",
                    "The **recording switch** turns logging on/off."
                ]
            ),
            HelpSection(
                heading: "Server history",
                bullets: [
                    "Enter the **NodeId** (or drop a node onto the field, or use **Use Selected**), choose the **Time Range** (last 15 minutes to last 7 days or a custom range, optionally **Until now**) and press **Read History**.",
                    "Mode **Raw Values**: the node's stored values (if the server supports Historizing).",
                    "Mode **Aggregated**: the server computes one value per **interval** (HistoryReadProcessed). **Aggregate**: Average, Minimum, Maximum, Interpolative, Time Average, Total, Range, Count, Start, End or Delta. **Interval**: 1 second to 1 day, **Automatic** (about 300 values for the range) or the whole range.",
                    "Mode **Events**: historical events of a node (e.g. the Server object `i=2253`) in the time range, with time, message and severity.",
                    "When the server has more values, **Load More** reads the next ones after the last timestamp shown. A running read can be cancelled; the values received so far are kept.",
                    "**Display** switches between **Table** and **Chart** (with minimum, maximum and average; needs at least two numeric or Boolean values with a Good or Uncertain status).",
                    "**Export** ▸ **Export CSV…** / **Export JSON…** saves the entries shown with source and server timestamps and status."
                ]
            ),
            HelpSection(
                heading: "Changing the server history (HistoryUpdate)",
                bullets: [
                    "In Raw Values mode: **Insert Value…** (a value with data type and source time), **Replace Selected…** (the value at the timestamp of the selected row), **Delete Selected…** (exactly that one value) and **Delete Range…** (all raw values in the time range).",
                    "Replacing and deleting change the plant's archive permanently and therefore ask first. A value without a source timestamp can't be replaced or deleted.",
                    "On a read-only connection, inserting, replacing and deleting are turned off; reading keeps working."
                ]
            ),
            HelpSection(
                heading: "Hand-over from the browser and the Data Monitor",
                bullets: [
                    "**Read Server History…** in the node browser's context menu (also for several variables) and **Open History** in the Data Monitor or the **All Servers Monitor** open the History with **Server History** and the nodes filled in.",
                    "When several nodes were handed over, pick the one to read under **Opened Nodes**."
                ]
            ),
            HelpSection(
                heading: "Sessions",
                bullets: [
                    "**Record Session** turns recording on or off. With **Record only marked nodes**, only data changes of nodes marked with **Log Changes** are stored.",
                    "**Note…** adds a timestamped note to the session being recorded.",
                    "Context menu of a session: **Rename…** (name and notes), **Export as CSV/JSON…** and **Delete…** (asks first; the session being recorded can't be deleted).",
                    "**Backup** menu: **Back Up Database…** saves a copy of the whole local database, **Open Backup…** shows a backup, **Restore from Backup…** replaces the local history after a confirmation (the current state is saved to the Backups folder first)."
                ]
            ),
            HelpSection(
                heading: "Privacy & maintenance",
                bullets: [
                    "User names are stored **only as a SHA-256 hash**; plaintext credentials live exclusively in the Keychain.",
                    "Under **Settings ▸ History** iOPCPlayer cleans up the history automatically (by age and size) and pauses recording when disk space runs low. **About ▸ Storage** shows the size and optimises the database.",
                    "All data stays local on your Mac."
                ]
            )
        ]
    )

    // 12 – Settings

    private static let enSettings = HelpTopic(
        title: "Settings",
        icon: "gearshape",
        summary: "Defaults for server, connection, monitoring and security, plus notifications and history.",
        sections: [
            HelpSection(
                paragraphs: [
                    "**iOPCPlayer ▸ Settings…** (⌘,) opens the app settings with six tabs. The values act as defaults for new connections, subscriptions and monitored items; existing ones stay unchanged, and the connection dialog can override them case by case."
                ]
            ),
            HelpSection(
                heading: "General",
                bullets: [
                    "**Default Server**: the server URL the connection dialog is pre-filled with.",
                    "**Appearance**: System, Light or Dark.",
                    "**Layout**: density **Standard** or **Compact** for the Data Monitor and node browser, optionally without sparklines in the compact layout.",
                    "**Data Monitor**: **Show timestamps in the Data Monitor** (initial setting when the Data Monitor opens) and **Recent changes kept in memory** (length of the list of recent data changes per connection).",
                    "**NodeSet Editor**: **Ask before saving a NodeSet with validation errors**.",
                    "**Restore Defaults…** resets the server, timeouts and the subscription and item defaults; appearance, notifications and history settings stay."
                ],
                tip: "Auto-reconnect is always on: if a connection drops, the app reconnects (with growing waits up to 30 s) and then re-creates every subscription, monitored item and the event monitor with the same settings, so values and sparklines carry on. A keepalive reads the server status every 10 s, which keeps idle sessions open and notices a silent server within one request timeout. There is no switch for it."
            ),
            HelpSection(
                heading: "Connection",
                bullets: [
                    "**Timeouts**: connect, request and session timeout in milliseconds for new connections. Connect and session timeout can be adjusted per connection under **Advanced Settings** in the connection dialog.",
                    "**Disconnecting**: **Ask before disconnecting ends subscriptions or a recording**.",
                    "**Launch**: **Connect to the last server at launch** opens the connection dialog with its profile; you confirm with **Connect**. **Connect without confirmation when no input is needed** then connects by itself, but only for anonymous logins or a password remembered in the Keychain, and only without security or with a server certificate you trusted before.",
                    "**Workspace**: **Restore a server's last workspace automatically** and **Restore the last session at launch** (both off by default, see **Workspaces & All Servers Monitor**)."
                ],
                tip: "The application name and application URI the client identifies itself with are set by the app; they are not configurable."
            ),
            HelpSection(
                heading: "Monitoring",
                bullets: [
                    "**Subscription Defaults**: the publishing interval for new subscriptions, i.e. how often the server delivers notifications.",
                    "**Monitored Item Defaults**: sampling interval (how often the server checks for value changes; 0 = as fast as possible) and queue size for new monitored items.",
                    "**Events**: **Event Log Size** (1,000 to 50,000 per connection) and **Bounce the Dock icon for events with severity** (Off, ≥ 500, ≥ 700, ≥ 900; only while iOPCPlayer is in the background)."
                ]
            ),
            HelpSection(
                heading: "Notifications",
                bullets: [
                    "**Connections**: **Notify when a connection is lost** (optionally only after a delay, so short drops stay silent), **Notify when it is restored** and **Notify when a server announces a shutdown**. Disconnecting on purpose never notifies.",
                    "**Alarms & Events**: **Notify about new alarms** from a **Minimum severity** (requires a running event monitor).",
                    "**Performance Test**: **Long-run performance monitor ended** notifies when a long-run monitor ends while iOPCPlayer is in the background; clicking the notification opens the Performance Test window.",
                    "**Attention**: **Play a sound** and **Show a badge on the Dock icon** (counts the unacknowledged alarms of all connections, or shows “!” while a connection is down)."
                ],
                tip: "Notifications are created on this Mac only; nothing is sent over the network. If they are turned off in System Settings, **Open Notification Settings…** takes you there."
            ),
            HelpSection(
                heading: "History",
                bullets: [
                    "**Recording**: **Record new connections to the local history** and **Keep the Mac awake while recording**.",
                    "**Local History**: **Clean up the history automatically** (at launch and every hour; sessions being recorded are kept), **Keep sessions for** (7 days to 1 year or forever), **Maximum history size** (above it the oldest sessions are deleted) and **Pause recording below** a given amount of free disk space. **Clean Up Now…** cleans up at once.",
                    "**Storage**: entry counts, size and location of the database, **Optimize…** and **Back Up Database…**."
                ]
            ),
            HelpSection(
                heading: "Security",
                bullets: [
                    "**Application Certificate**: created automatically on the first secure connection; no manual setup required. **Manage Certificates…** views, exports, renews or imports it.",
                    "**Server Trust**: unknown server certificates prompt before connecting; trusted ones are pinned by their SHA-256 fingerprint.",
                    "**Security Policy**: **Preferred Policy** (None, Basic256Sha256, Aes128-Sha256-RsaOaep, Aes256-Sha256-RsaPss). After **Discover** in the connection dialog, the endpoint with this policy is preselected."
                ],
                tip: "Manage trusted certificates via **Connection ▸ Certificates…**."
            )
        ]
    )

    // 13 – Keyboard shortcuts

    private static let enShortcuts = HelpTopic(
        title: "Keyboard shortcuts",
        icon: "keyboard",
        summary: "All shortcuts at a glance.",
        sections: [
            HelpSection(
                heading: "Connection",
                bullets: [
                    "**⌘K** Connect…   ·   **⌥⌘K** Add Server Connection…",
                    "**⇧⌘K** Disconnect   ·   **⌥⇧⌘K** Close Server Connection",
                    "**⌘D** Discover Servers   ·   **⌘I** Server Info   ·   **⌥⌘R** Reconnect or Retry Now",
                    "**⌥⌘→** / **⌥⌘←** Next / Previous Server",
                    "**⌃⌥⌘S** Start / Stop Simulation Server",
                    "No shortcut: **Read-Only Mode**, **Certificates…**, **Performance Test…**, **Multi-Server Stress Test…**, **Query…**"
                ]
            ),
            HelpSection(
                heading: "File",
                bullets: [
                    "**⌘N** New NodeSet · **⌘O** Open NodeSet… · **⌥⇧⌘I** Import into Project…",
                    "**⌘S** Save NodeSet · **⇧⌘S** Save NodeSet As…",
                    "**⇧⌘E** Export as C++ Server Code… · **Esc** cancels a running export",
                    "No shortcut: **Save Workspace…**, **Open Workspace…**, **Monitored Items ▸ Import into Data Monitor…** / **Export from Data Monitor…**"
                ]
            ),
            HelpSection(
                heading: "View & navigation",
                bullets: [
                    "**⌘1** Node browser · **⌘2** Attributes · **⌘3** Subscriptions · **⌘4** Events",
                    "**⌘5** Data Monitor · **⌘6** History · **⌘7** Simulation Server",
                    "**⌥⌘5** Show/hide Data Monitor panel · **⌃⌘S** Show/hide sidebar",
                    "**⌘F** Find Node… (in the Data Monitor: its search field)",
                    "Status bar: **View ▸ Show/Hide Status Bar** (no shortcut)."
                ]
            ),
            HelpSection(
                heading: "Node browser & values",
                bullets: [
                    "**⌘L** Address bar (Up/Down pick a suggestion, Return opens it, Esc closes)",
                    "**⌥⌘F** Filter the tree (Return lists the results, also **Search Whole Server**)",
                    "**⌘[** Go back · **⌘]** Go forward · **⌘R** Refresh node",
                    "**⌃⌘M** Add the selection to the Data Monitor · **⌘C** Copy the selected nodes as a table",
                    "**⌘↩** Write (Value tab) or Call Method"
                ]
            ),
            HelpSection(
                heading: "Subscriptions & Data Monitor",
                bullets: [
                    "**⇧⌘N** New Subscription… · **⇧⌘P** Pause/resume publishing · **⇧⌘R** Refresh Current Value",
                    "**⌃⌘1** Table · **⌃⌘2** Cards · **⌃⌘3** Dashboard · **⌃⌘P** Pause/resume updates",
                    "**⌘C** Copy the NodeIds of the selected items · **⌫** Stop monitoring the selection",
                    "**⌥** while dropping nodes: choose the subscription"
                ]
            ),
            HelpSection(
                heading: "Window & help",
                bullets: [
                    "**⌘0** Show Main Window · **⌘,** Settings · **⌘?** iOPCPlayer Help",
                    "**⇧⌘M** Methods & Programs · **⇧⌘D** Data Points · **⇧⌘O** Data Monitor in Separate Window",
                    "**⌥⇧⌘A** All Servers Monitor · **⌥⌘E** Professional Editor window",
                    "**⌥⌘I** Show/hide details in Events",
                    "In **Data Points**: **⌥⌘F** search · **⌘R** Rescan · **⌘L** Live. In **Methods & Programs**: **⌘R** Reload.",
                    "In **Performance Test** and **Multi-Server Stress Test**: **⌘R** start · **⌘.** stop. In the NodeSet editors: **⌥⌘F** find in NodeSet · **⌘Z** Undo."
                ]
            )
        ]
    )
}
