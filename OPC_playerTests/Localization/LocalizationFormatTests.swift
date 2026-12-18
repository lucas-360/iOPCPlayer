//
//  LocalizationFormatTests.swift
//  OPC_playerTests
//
//  The localized format strings of the built app, English and German. A
//  placeholder that reads an argument with another type than the code
//  passes (an integer read as an object, a mix of numbered and unnumbered
//  placeholders) crashes the formatter, so every entry is checked against
//  the argument types of its key and then formatted with sample values.
//  Every catalog key also needs a German text, so the German interface
//  never falls back to English.
//  Author: Lucas Abdulwahed
//

import XCTest

/// How the formatter reads one argument from the variadic list.
private enum ArgumentKind: Equatable, CustomStringConvertible {
    case int32, int64, uint32, uint64, double, object
    case unsupported(String)

    init(length: Substring, conversion: Substring) {
        let long = ["l", "ll", "q", "z", "t", "j"].contains(length)
        switch conversion {
        case "d", "i": self = long ? .int64 : .int32
        case "u", "x", "X", "o": self = long ? .uint64 : .uint32
        case "f", "e", "E", "g", "G": self = .double
        case "@": self = .object
        default: self = .unsupported(String(length + conversion))
        }
    }

    /// Value types of plural variables, e.g. "lld".
    init?(valueType: String) {
        guard let match = valueType.wholeMatch(of: /(hh|h|ll|l|q|z|t|j)?([@diuxXofeEgGcs])/) else { return nil }
        self.init(length: match.output.1 ?? "", conversion: match.output.2)
    }

    var description: String {
        switch self {
        case .int32: "int32"
        case .int64: "int64"
        case .uint32: "uint32"
        case .uint64: "uint64"
        case .double: "double"
        case .object: "object"
        case .unsupported(let text): "unsupported(\(text))"
        }
    }

    func sample(integer: Int) -> CVarArg? {
        switch self {
        case .int32: Int32(integer)
        case .int64: integer
        case .uint32: UInt32(integer)
        case .uint64: UInt(integer)
        case .double: Double(integer) + 0.5
        case .object: "x" as NSString
        case .unsupported: nil
        }
    }
}

/// One placeholder of a format string: a value (`%lld`, `%2$@`) or a
/// plural variable of a .stringsdict entry (`%#@name@`, `%1$#@name@`).
private struct Placeholder {
    var range: Range<String.Index>
    var position: Int?
    var variable: String?
    var kind: ArgumentKind?
}

private enum FormatParser {
    /// Flags other than a leading zero are left out on purpose: texts such as
    /// "0–100 % of" contain a percent sign followed by a space and a letter,
    /// which is plain text and never formatted.
    nonisolated(unsafe) static let pattern =
        /%(?:(\d+)\$)?(?:#@(\w+)@|0?\d*(?:\.\d+)?(hh|h|ll|l|q|z|t|j)?([@diuxXofeEgGcs%]))/

    static func placeholders(in format: String) -> [Placeholder] {
        format.matches(of: pattern).compactMap { match in
            let (_, position, variable, length, conversion) = match.output
            if variable == nil, conversion == "%" { return nil }
            return Placeholder(range: match.range,
                               position: position.flatMap { Int($0) },
                               variable: variable.map(String.init),
                               kind: conversion.map { ArgumentKind(length: length ?? "", conversion: $0) })
        }
    }

    /// Argument kinds by 1-based position, or why the format is unsafe.
    static func argumentKinds(of format: String) -> Result<[Int: ArgumentKind], FormatProblem> {
        let found = placeholders(in: format)
        if let variable = found.first(where: { $0.variable != nil })?.variable {
            return .failure(FormatProblem("unresolved plural variable \(variable) in “\(format)”"))
        }
        let numbered = found.filter { $0.position != nil }.count
        guard numbered == 0 || numbered == found.count else {
            return .failure(FormatProblem("mixes numbered and unnumbered placeholders: “\(format)”"))
        }
        var kinds: [Int: ArgumentKind] = [:]
        for (index, placeholder) in found.enumerated() {
            let position = placeholder.position ?? index + 1
            guard let kind = placeholder.kind else { continue }
            if let earlier = kinds[position], earlier != kind {
                return .failure(FormatProblem("argument \(position) read as \(earlier) and \(kind): “\(format)”"))
            }
            kinds[position] = kind
        }
        return .success(kinds)
    }

    /// The formats a .stringsdict entry produces: the top-level format with
    /// each plural variable replaced by each of its cases (the others at
    /// "other"). Also checks that every variable selects its plural form
    /// from an argument of its declared value type.
    static func expandedFormats(of entry: [String: Any], keyKinds: [ArgumentKind]) -> Result<[String], FormatProblem> {
        guard let top = entry["NSStringLocalizedFormatKey"] as? String else {
            return .failure(FormatProblem("no NSStringLocalizedFormatKey"))
        }
        var formats = [top]
        for _ in 0..<3 {
            var next: [String] = []
            var expandedAny = false
            for format in formats {
                let found = placeholders(in: format)
                let variables = found.filter { $0.variable != nil }
                guard !variables.isEmpty else { next.append(format); continue }
                expandedAny = true
                let numbered = found.filter { $0.position != nil }.count
                guard numbered == 0 || numbered == found.count else {
                    return .failure(FormatProblem("mixes numbered and unnumbered placeholders: “\(format)”"))
                }
                var cases: [String: [String: String]] = [:]
                for placeholder in variables {
                    guard let name = placeholder.variable,
                          let rule = entry[name] as? [String: Any],
                          let valueType = rule["NSStringFormatValueTypeKey"] as? String,
                          let kind = ArgumentKind(valueType: valueType) else {
                        return .failure(FormatProblem("plural variable without value type in “\(format)”"))
                    }
                    let index = found.firstIndex { $0.range == placeholder.range } ?? 0
                    let position = placeholder.position ?? index + 1
                    guard position <= keyKinds.count, keyKinds[position - 1] == kind else {
                        return .failure(FormatProblem("plural variable \(name) selects on argument \(position) as \(kind), "
                                                      + "the code passes \(keyKinds.count >= position ? keyKinds[position - 1].description : "nothing")"))
                    }
                    cases[name] = rule.compactMapValues { $0 as? String }
                        .filter { $0.key != "NSStringFormatSpecTypeKey" && $0.key != "NSStringFormatValueTypeKey" }
                }
                for (name, forms) in cases {
                    for form in forms.values {
                        var text = format
                        for placeholder in variables.reversed() {
                            guard let variable = placeholder.variable else { continue }
                            let replacement = variable == name ? form : (cases[variable]?["other"] ?? "")
                            text.replaceSubrange(placeholder.range, with: replacement)
                        }
                        next.append(text)
                    }
                }
            }
            formats = next
            if !expandedAny { break }
        }
        return .success(formats)
    }
}

private struct FormatProblem: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

/// The compiled tables of one language in the app bundle.
private struct LanguageTables {
    let language: String
    let bundle: Bundle
    let strings: [String: String]
    let pluralEntries: [String: [String: Any]]

    init(language: String) throws {
        let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"),
                                 "\(language).lproj is missing in the app bundle")
        self.language = language
        bundle = try XCTUnwrap(Bundle(path: path))
        let folder = URL(fileURLWithPath: path)
        strings = NSDictionary(contentsOf: folder.appending(path: "Localizable.strings")) as? [String: String] ?? [:]
        pluralEntries = NSDictionary(contentsOf: folder.appending(path: "Localizable.stringsdict")) as? [String: [String: Any]] ?? [:]
    }

    var keys: Set<String> { Set(strings.keys).union(pluralEntries.keys) }

    /// Problems of one key, empty when every form reads the arguments the
    /// code passes with the types it passes them.
    func problems(of key: String, keyKinds: [ArgumentKind]) -> [String] {
        let formats: [String]
        if let entry = pluralEntries[key] {
            switch FormatParser.expandedFormats(of: entry, keyKinds: keyKinds) {
            case .success(let expanded): formats = expanded
            case .failure(let problem): return [problem.description]
            }
        } else {
            formats = [strings[key] ?? key]
        }
        return formats.compactMap { format in
            switch FormatParser.argumentKinds(of: format) {
            case .failure(let problem):
                return problem.description
            case .success(let kinds):
                for (position, kind) in kinds where position > keyKinds.count || keyKinds[position - 1] != kind {
                    let passed = position <= keyKinds.count ? keyKinds[position - 1].description : "nothing"
                    return "argument \(position) read as \(kind), the code passes \(passed): “\(format)”"
                }
                return nil
            }
        }
    }
}

final class LocalizationFormatTests: XCTestCase {

    private static let languages = ["en", "de"]

    private func tables() throws -> [LanguageTables] {
        try Self.languages.map { try LanguageTables(language: $0) }
    }

    /// Argument kinds the code passes, in order. Keys come from Swift string
    /// interpolation or NSLocalizedString and number their placeholders only
    /// when written by hand.
    private func keyKinds(of key: String) -> [ArgumentKind]? {
        guard case .success(let kinds) = FormatParser.argumentKinds(of: key), !kinds.isEmpty,
              let last = kinds.keys.max() else { return nil }
        return (1...last).map { kinds[$0] ?? .unsupported("gap") }
    }

    func testEveryLanguageHasCompiledTables() throws {
        for table in try tables() {
            XCTAssertFalse(table.keys.isEmpty, "\(table.language): no localized strings found")
        }
    }

    func testPlaceholdersMatchTheArgumentsOfTheKey() throws {
        let all = try tables()
        let keys = all.reduce(into: Set<String>()) { $0.formUnion($1.keys) }
        var problems: [String] = []
        for table in all {
            for key in keys.sorted() {
                guard let kinds = keyKinds(of: key) else { continue }
                problems += table.problems(of: key, keyKinds: kinds).map { "\(table.language) “\(key)”: \($0)" }
            }
        }
        XCTAssertTrue(problems.isEmpty, "\(problems.count) unsafe format strings:\n" + problems.joined(separator: "\n"))
    }

    /// Formats every key with arguments through the bundle and Foundation's
    /// formatter, with integers 1 and 3 so both singular and plural forms run.
    /// Entries the check above rejects are left out here: formatting them
    /// would crash the test host instead of reporting them.
    func testEveryFormatFormatsWithSampleArguments() throws {
        let all = try tables()
        let keys = all.reduce(into: Set<String>()) { $0.formUnion($1.keys) }
        var formatted = 0
        var problems: [String] = []
        for table in all {
            let locale = Locale(identifier: table.language)
            for key in keys.sorted() {
                guard let kinds = keyKinds(of: key), table.problems(of: key, keyKinds: kinds).isEmpty else { continue }
                let format = table.bundle.localizedString(forKey: key, value: nil, table: "Localizable")
                for integer in [1, 3] {
                    let arguments = kinds.compactMap { $0.sample(integer: integer) }
                    guard arguments.count == kinds.count else { continue }
                    let text = String(format: format, locale: locale, arguments: arguments)
                    formatted += 1
                    if text.contains("%#@") || text.contains(/%(\d+\$)?(ll|l)?[diu@]/) {
                        problems.append("\(table.language) “\(key)” left a placeholder: “\(text)”")
                    }
                }
            }
        }
        XCTAssertGreaterThan(formatted, 500, "Too few format strings were found to format")
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }

    // Completeness

    /// German texts that equal the English text on purpose: OPC UA names and
    /// security policy names. The MIT license text keeps its original wording
    /// and is matched by its first words.
    private static let germanSameAsEnglish: Set<String> = [
        "Aes128-Sha256-RsaOaep", "Aes256-Sha256-RsaPss",
        "High High Limit", "Low Low Limit", "Max KeepAlive Count", "Packaging Machine Language"
    ]

    /// The string catalog next to the sources. Skips when the test host may
    /// not read the source folder.
    private func catalogStrings(named name: String) throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "OPC_player/\(name)")
        try XCTSkipUnless(FileManager.default.isReadableFile(atPath: url.path), "\(name) is not readable at \(url.path)")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return try XCTUnwrap(root?["strings"] as? [String: Any], "\(name) has no strings")
    }

    /// Every text of one localization, including plural and device variants.
    private static func stringUnits(in object: Any?) -> [[String: Any]] {
        guard let dictionary = object as? [String: Any] else { return [] }
        var units: [[String: Any]] = []
        if let unit = dictionary["stringUnit"] as? [String: Any] { units.append(unit) }
        for (name, value) in dictionary where name != "stringUnit" {
            units += stringUnits(in: value)
        }
        return units
    }

    /// A key without a German text falls back to English in the German
    /// interface, so every key of both catalogs needs a translated German text.
    func testEveryCatalogKeyHasAGermanText() throws {
        var problems: [String] = []
        for name in ["Localizable.xcstrings", "InfoPlist.xcstrings"] {
            for (key, value) in try catalogStrings(named: name) {
                guard let entry = value as? [String: Any], entry["shouldTranslate"] as? Bool != false else { continue }
                let units = Self.stringUnits(in: (entry["localizations"] as? [String: Any])?["de"])
                if units.isEmpty {
                    problems.append("\(name) “\(key)”: no German text")
                }
                for unit in units {
                    let state = unit["state"] as? String ?? "none"
                    let text = unit["value"] as? String ?? ""
                    if state != "translated" { problems.append("\(name) “\(key)”: German state \(state)") }
                    if text.isEmpty && !key.isEmpty { problems.append("\(name) “\(key)”: empty German text") }
                }
            }
        }
        XCTAssertTrue(problems.isEmpty, "\(problems.count) missing German texts:\n" + problems.sorted().joined(separator: "\n"))
    }

    /// Every catalog key reaches the compiled German tables of the app,
    /// including the keys that only Objective-C++ code looks up.
    func testEveryCatalogKeyIsInTheCompiledGermanTables() throws {
        let compiled = try LanguageTables(language: "de").keys
        let missing = try catalogStrings(named: "Localizable.xcstrings").keys.filter { !compiled.contains($0) }
        XCTAssertTrue(missing.isEmpty, "Not in de.lproj:\n" + missing.sorted().joined(separator: "\n"))
    }

    /// The error texts of the Objective-C++ bridge are looked up by key at run
    /// time and never reach the catalog through extraction, so removing them
    /// from the catalog would show English errors in the German interface.
    /// The keys come from the source itself, not from the catalog.
    func testBridgeErrorTextsHaveGermanTexts() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "OPC_player/Core/Bridge/OPCUABridge.mm")
        try XCTSkipUnless(FileManager.default.isReadableFile(atPath: url.path), "OPCUABridge.mm is not readable at \(url.path)")
        let source = try String(contentsOf: url, encoding: .utf8)
        let keys = Set(source.matches(of: /NSLocalizedString\(@"((?:[^"\\]|\\.)*)"/).map { match in
            String(match.1)
                .replacing("\\\"", with: "\"")
                .replacing("\\n", with: "\n")
                .replacing("\\\\", with: "\\")
        })
        XCTAssertFalse(keys.isEmpty, "no NSLocalizedString keys found in OPCUABridge.mm")

        let english = try LanguageTables(language: "en")
        let german = try LanguageTables(language: "de")
        var problems: [String] = []
        for key in keys.sorted() {
            // Count texts live in the stringsdict; their format line decides
            // whether the German text differs from the English one.
            if let entry = german.pluralEntries[key] {
                let format = entry["NSStringLocalizedFormatKey"] as? String
                if format == nil || format == english.pluralEntries[key]?["NSStringLocalizedFormatKey"] as? String {
                    problems.append("German count text equals the English text: \(key)")
                }
                continue
            }
            guard let text = german.strings[key] else {
                problems.append("missing in de.lproj: \(key)")
                continue
            }
            if text == (english.strings[key] ?? key) {
                problems.append("German text equals the English text: \(key)")
            }
        }
        XCTAssertTrue(problems.isEmpty, "\(keys.count) bridge keys checked:\n" + problems.joined(separator: "\n"))
    }

    /// A German text that is the English text with several words shows
    /// English prose in the German interface.
    func testGermanTextsAreNotTheEnglishText() throws {
        let english = try LanguageTables(language: "en")
        let german = try LanguageTables(language: "de")
        var untranslated: [String] = []
        for (key, text) in german.strings where text == (english.strings[key] ?? key) {
            guard !Self.germanSameAsEnglish.contains(text), !text.hasPrefix("Copyright © "), !text.contains("://") else { continue }
            let words = text.replacing(FormatParser.pattern, with: " ").matches(of: /[A-Za-z]{2,}/).count
            if words >= 3 { untranslated.append(key) }
        }
        XCTAssertTrue(untranslated.isEmpty, "English text in de.lproj:\n" + untranslated.sorted().joined(separator: "\n"))
    }

    /// A saved server or password is "gespeichert" in the security texts:
    /// "gesichert" next to a security mode reads as "secured", and one view
    /// must not mix both words.
    func testSecurityTextsUseSavedNotSecured() throws {
        let german = try LanguageTables(language: "de")
        let keys = [
            "Weaker security than saved",
            "This server was saved with the security mode %@, but it now offers only weaker security for this login. "
                + "If nobody changed the server's configuration, another device may be answering in its place.",
            "This server was saved with the security mode %@, but the selected endpoint uses %@. "
                + "If nobody changed the server's configuration, another device may be answering in its place.",
            "The password saved in the Keychain is used.",
            "Use Saved Settings",
            "Saved password",
            "Delete the saved password from the Keychain",
            "Also delete the saved password?",
            "Remember password in Keychain"
        ]
        for key in keys {
            let text = try XCTUnwrap(german.strings[key], "missing: \(key)").lowercased()
            XCTAssertTrue(text.contains("speicher"), text)
            XCTAssertFalse(text.contains("gesichert") || text.contains("sichern"), text)
        }
    }

    /// Plural forms survive the lookup: Foundation picks the singular for 1.
    func testCountTextsUseThePluralForm() throws {
        let english = try LanguageTables(language: "en")
        let german = try LanguageTables(language: "de")
        func text(_ table: LanguageTables, _ key: String, _ count: Int) -> String {
            let format = table.bundle.localizedString(forKey: key, value: nil, table: "Localizable")
            return String(format: format, locale: Locale(identifier: table.language), count)
        }
        XCTAssertEqual(text(english, "%lld results", 1), "1 result")
        XCTAssertEqual(text(english, "%lld results", 3), "3 results")
        XCTAssertEqual(text(german, "%lld results", 1), "1 Ergebnis")
        XCTAssertEqual(text(german, "%lld results", 3), "3 Ergebnisse")
        XCTAssertEqual(text(english, "%lld root nodes", 1), "1 root node")
        XCTAssertEqual(text(german, "%lld states", 1), "1 Zustand")
    }

    /// The messages of saving a workspace, cleaning up the history, merging
    /// NodeSets, moving monitored items, re-creating subscriptions and saving
    /// to iCloud, through the same API the app uses.
    func testMessagesWithSeveralArgumentsFormatThroughStringLocalized() throws {
        let name = "a.xml"
        let subscription: UInt32 = 7
        let replacement: UInt32 = 9
        for table in try tables() {
            let bundle = table.bundle
            let locale = Locale(identifier: table.language)
            for n in [1, 3] {
                let texts = [
                    String(localized: "\(n) servers, \(n) items in \(name)", bundle: bundle, locale: locale),
                    String(localized: "\(n) sessions and \(n) entries deleted, \(name) freed.", bundle: bundle, locale: locale),
                    String(localized: "\(n) nodes added, \(n) skipped (NodeId exists) from \(name). Save As to keep the merged model.",
                           bundle: bundle, locale: locale),
                    String(localized: "\(n) nodes added, \(n) skipped because their NodeId already exists (e.g. \(name)).",
                           bundle: bundle, locale: locale),
                    String(localized: "Moved \(n) of \(n) items to Subscription \(name)", bundle: bundle, locale: locale),
                    String(localized: "Subscription \(subscription) re-created as \(replacement): \(n) monitored items",
                           bundle: bundle, locale: locale),
                    String(localized: "Subscription \(subscription) re-created: \(n) monitored items", bundle: bundle, locale: locale),
                    String(localized: "\(n) problems were found in \(name). First: \(name)", bundle: bundle, locale: locale)
                ]
                for text in texts {
                    XCTAssertTrue(text.contains(name) || text.contains("\(subscription)"), "\(table.language): \(text)")
                    XCTAssertTrue(text.contains("\(n)"), "\(table.language): \(text)")
                }
            }
        }
        let german = try LanguageTables(language: "de")
        let deLocale = Locale(identifier: "de")
        XCTAssertEqual(String(localized: "\(1) problems were found in \(name). First: \("x")", bundle: german.bundle, locale: deLocale),
                       "In a.xml wurde 1 Problem gefunden. Erstes: x")
        XCTAssertEqual(String(localized: "\(3) servers, \(1) items in \(name)", bundle: german.bundle, locale: deLocale),
                       "3 Server, 1 Element in a.xml")
        let english = try LanguageTables(language: "en")
        XCTAssertEqual(String(localized: "\(1) servers, \(3) items in \(name)", bundle: english.bundle, locale: Locale(identifier: "en")),
                       "1 server, 3 items in a.xml")
    }
}
