//
//  OPCUAValueParser.swift
//  OPC_player
//
//  Strict parsing of user input into typed values: range-checked integers
//  (decimal, 0x/0b/0o and IEC 16#/2#/8#), decimals with "." or ",", ISO 8601
//  dates and element-wise arrays. Invalid input is an error, never 0 or "now".
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

enum ValueInputError: LocalizedError, Equatable {
    case empty(type: String)
    case notANumber(String, type: String)
    case outOfRange(String, type: String, min: String, max: String)
    case notFinite(String, type: String)
    case invalidBoolean(String)
    case invalidDate(String)
    case invalidFormat(String, type: String)
    case emptyElement(index: Int)
    /// ExpandedNodeId with URI or server index where only a NodeId can be sent.
    case unsupportedExpandedNodeId(String)
    indirect case element(index: Int, ValueInputError)
    /// Text input for an existing array with another number of elements.
    case elementCount(got: Int, expected: Int)

    var errorDescription: String? {
        switch self {
        case .empty(let type):
            return String(localized: "Enter a value for \(type).")
        case .notANumber(let raw, let type):
            return String(localized: "\"\(raw)\" is not a valid \(type).")
        case .outOfRange(let raw, let type, let min, let max):
            return String(localized: "\"\(raw)\" is outside the \(type) range (\(min) to \(max)).")
        case .notFinite(let raw, let type):
            return String(localized: "\"\(raw)\" is too large for \(type).")
        case .invalidBoolean(let raw):
            return String(localized: "\"\(raw)\" is not a Boolean; use true, false, 1 or 0.")
        case .invalidDate(let raw):
            return String(localized: "\"\(raw)\" is not a date; use ISO 8601, e.g. 2026-10-12T08:30:00Z.")
        case .invalidFormat(let raw, let type):
            return String(localized: "\"\(raw)\" is not a valid \(type).")
        case .emptyElement(let index):
            return String(localized: "Element \(index) is empty.")
        case .unsupportedExpandedNodeId(let raw):
            return String(localized: "\"\(raw)\" has a namespace URI or server index, which can't be written to a variable yet; use ns=<index> instead.")
        case .element(let index, let error):
            return String(localized: "Element \(index): \(error.localizedDescription)")
        case .elementCount(let got, let expected):
            return String(localized: "The input has \(got) elements, but the array has \(expected). Enter all \(expected) elements, separated by \";\" or one per line.")
        }
    }
}

enum OPCUAValueParser {

    /// Parses text for builtin type 1...21 (others are kept as text).
    static func parse(_ raw: String, builtinType: UInt8) throws(ValueInputError) -> VariantValue {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = typeName(builtinType)
        switch builtinType {
        case 1:
            switch t.lowercased() {
            case "true", "1": return .boolean(true)
            case "false", "0": return .boolean(false)
            default: throw t.isEmpty ? .empty(type: name) : .invalidBoolean(raw)
            }
        case 2: return .sbyte(try integer(t, as: Int8.self, name: name))
        case 3: return .byte(try integer(t, as: UInt8.self, name: name))
        case 4: return .int16(try integer(t, as: Int16.self, name: name))
        case 5: return .uint16(try integer(t, as: UInt16.self, name: name))
        case 6: return .int32(try integer(t, as: Int32.self, name: name))
        case 7: return .uint32(try integer(t, as: UInt32.self, name: name))
        case 8: return .int64(try integer(t, as: Int64.self, name: name))
        case 9: return .uint64(try integer(t, as: UInt64.self, name: name))
        case 10:
            let d = try decimal(t, name: name)
            let f = Float(d)
            // Float("1e40") would silently become infinity.
            guard f.isFinite || !d.isFinite else { throw .notFinite(raw, type: name) }
            return .float(f)
        case 11: return .double(try decimal(t, name: name))
        case 12, 16: return .string(raw)
        case 13:
            guard let date = date(t) else { throw t.isEmpty ? .empty(type: name) : .invalidDate(raw) }
            return .dateTime(date)
        case 14:
            let guid = OPCUANodeId.canonicalGuid(t)
            guard UUID(uuidString: guid) != nil else { throw .invalidFormat(raw, type: name) }
            return .guid(guid)
        case 15:
            guard let data = byteString(t) else { throw .invalidFormat(raw, type: name) }
            return .byteString(data)
        case 17:
            guard OPCUANodeId.parse(t) != nil else { throw .invalidFormat(raw, type: name) }
            return .nodeId(t)
        case 18:
            guard ExpandedNodeIdText.parse(t) != nil else { throw .invalidFormat(raw, type: name) }
            return .nodeId(t)
        case 19:
            // StatusCodes are written in hex; "0x" is optional.
            let hex = t.lowercased().hasPrefix("0x") ? String(t.dropFirst(2)) : t
            guard let code = UInt32(hex, radix: 16) else { throw .invalidFormat(raw, type: name) }
            return .statusCode(code)
        case 20: return .qualifiedName(raw)
        case 21: return .localizedText(raw)
        default: return .string(raw)
        }
    }

    /// Splits a list on ";" or new lines when present (so "1,5" stays a
    /// decimal), otherwise on ",". NodeIds contain ";" themselves
    /// ("ns=2;i=5"), so their lists split on new lines or ",".
    /// Empty input is an empty array.
    static func splitList(_ raw: String, builtinType: UInt8 = 0) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let separators: CharacterSet
        if builtinType == 17 || builtinType == 18 {
            separators = trimmed.contains("\n") ? CharacterSet(charactersIn: "\n\r") : CharacterSet(charactersIn: ",")
        } else {
            separators = trimmed.contains(";") || trimmed.contains("\n")
                ? CharacterSet(charactersIn: ";\n\r") : CharacterSet(charactersIn: ",")
        }
        return trimmed.components(separatedBy: separators).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Every element parsed and checked; the first bad one is reported by index.
    static func parseArray(_ raw: String, builtinType: UInt8) throws(ValueInputError) -> [VariantValue] {
        var values: [VariantValue] = []
        let parts = splitList(raw, builtinType: builtinType)
        values.reserveCapacity(parts.count)
        for (index, part) in parts.enumerated() {
            if part.isEmpty && builtinType != 12 && builtinType != 16 { throw .emptyElement(index: index) }
            do {
                values.append(try parse(part, builtinType: builtinType))
            } catch {
                throw .element(index: index, error)
            }
        }
        return values
    }

    // Numbers

    /// Integer with optional sign, "_" separators and radix prefixes. Hex/
    /// binary input wider than the signed range is taken as a bit pattern
    /// (0xFFFF for Int16 is -1), as PLC tools do.
    static func integer<T: FixedWidthInteger>(_ raw: String, as type: T.Type,
                                               name: String) throws(ValueInputError) -> T {
        var text = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "")
        guard !text.isEmpty else { throw .empty(type: name) }
        var negative = false
        if text.hasPrefix("-") {
            negative = true
            text.removeFirst()
        } else if text.hasPrefix("+") {
            text.removeFirst()
        }
        var radix = 10
        let lower = text.lowercased()
        for (prefix, r) in [("0x", 16), ("16#", 16), ("0b", 2), ("2#", 2), ("0o", 8), ("8#", 8)] where lower.hasPrefix(prefix) {
            radix = r
            text = String(text.dropFirst(prefix.count))
            break
        }
        let range = "\(T.min)", upper = "\(T.max)"
        let validDigits = !text.isEmpty && text.allSatisfy { $0.isASCII && $0.isHexDigit && Int(String($0), radix: radix) != nil }
        guard validDigits else { throw .notANumber(raw, type: name) }
        guard let magnitude = UInt64(text, radix: radix) else {
            throw .outOfRange(raw, type: name, min: range, max: upper)
        }
        if negative {
            guard T.isSigned else {
                if magnitude == 0 { return 0 }
                throw .outOfRange(raw, type: name, min: range, max: upper)
            }
            let limit = UInt64(T.min.magnitude)
            guard magnitude <= limit else { throw .outOfRange(raw, type: name, min: range, max: upper) }
            return magnitude == limit ? T.min : 0 - T(magnitude)
        }
        if magnitude <= UInt64(T.max) { return T(magnitude) }
        if radix != 10, T.isSigned, magnitude <= UInt64(T.Magnitude.max) {
            return T(truncatingIfNeeded: magnitude)
        }
        throw .outOfRange(raw, type: name, min: range, max: upper)
    }

    /// Decimal with "." or "," as separator (locale independent), optional
    /// exponent; "1.234,5" is rejected instead of guessing grouping.
    static func decimal(_ raw: String, name: String) throws(ValueInputError) -> Double {
        var t = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "")
        guard !t.isEmpty else { throw .empty(type: name) }
        switch t.lowercased() {
        case "nan": return .nan
        case "inf", "+inf", "infinity", "+infinity": return .infinity
        case "-inf", "-infinity": return -.infinity
        default: break
        }
        let commas = t.filter { $0 == "," }.count
        if commas > 0 {
            guard commas == 1, !t.contains(".") else { throw .notANumber(raw, type: name) }
            t = t.replacingOccurrences(of: ",", with: ".")
        }
        guard t.range(of: #"^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$"#, options: .regularExpression) != nil,
              let value = Double(t) else {
            throw .notANumber(raw, type: name)
        }
        guard value.isFinite else { throw .notFinite(raw, type: name) }
        return value
    }

    // Other types

    /// ISO 8601 with or without fractional seconds and time zone (local time
    /// then), or MinDateTime/MaxDateTime.
    static func date(_ raw: String) -> Date? {
        let t = raw.trimmingCharacters(in: .whitespaces)
        switch t.lowercased() {
        case "maxdatetime": return OPCUADateTime.maxDate
        case "mindatetime": return OPCUADateTime.minDate
        default: break
        }
        if let d = try? Date(t, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return d }
        if let d = try? Date(t, strategy: Date.ISO8601FormatStyle()) { return d }
        let local = ISO8601DateFormatter()
        local.timeZone = .current
        for options: ISO8601DateFormatter.Options in [
            [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate],
            [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate, .withFractionalSeconds],
            [.withFullDate, .withDashSeparatorInDate],
        ] {
            local.formatOptions = options
            if let d = local.date(from: t.replacingOccurrences(of: " ", with: "T")) { return d }
        }
        return nil
    }

    /// Base64, or hex with a "0x" prefix.
    static func byteString(_ text: String) -> Data? {
        if text.lowercased().hasPrefix("0x") {
            let hex = text.dropFirst(2).filter { !$0.isWhitespace }
            guard hex.count % 2 == 0 else { return nil }
            var data = Data(capacity: hex.count / 2)
            var index = hex.startIndex
            while index < hex.endIndex {
                let next = hex.index(index, offsetBy: 2)
                guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
                data.append(byte)
                index = next
            }
            return data
        }
        return Data(base64Encoded: text)
    }

    static func typeName(_ builtinType: UInt8) -> String {
        OPCUABuiltinType(rawValue: Int(builtinType))?.displayName ?? "Value"
    }
}
