//
//  OPCUABinaryCodec.swift
//  OPC_player
//
//  OPC UA binary encoding (Part 6) for structure bodies
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

enum OPCUABinaryError: Error, LocalizedError {
    case truncated
    case invalid(String)
    case unresolvedType(String)

    var errorDescription: String? {
        switch self {
        case .truncated: return String(localized: "The structure body is shorter than its definition.")
        case .invalid(let reason): return reason
        case .unresolvedType(let id): return String(localized: "Unknown data type \(id).")
        }
    }
}

/// 100 ns ticks between 1601-01-01 and 1970-01-01.
nonisolated private let uaEpochOffsetTicks: Int64 = 116_444_736_000_000_000

/// DateTime limits of Part 6 5.2.2.5: ticks <= 0 mean MinDateTime, Int64.max
/// (and anything from 9999-12-31 23:59:59 on) means MaxDateTime. Clamping
/// both ways keeps a MaxDateTime field byte-identical on write-back.
nonisolated enum OPCUADateTime {
    /// 1601-01-01 00:00:00 UTC.
    static let minDate = Date(timeIntervalSince1970: -11_644_473_600)
    /// 9999-12-31 23:59:59 UTC.
    static let maxDate = Date(timeIntervalSince1970: 253_402_300_799)
    static let maxTicks: Int64 = 253_402_300_799 * 10_000_000 + uaEpochOffsetTicks

    static func date(fromTicks ticks: Int64) -> Date {
        if ticks <= 0 { return minDate }
        if ticks >= maxTicks { return maxDate }
        // ticks > 0, so the subtraction can't overflow.
        return Date(timeIntervalSince1970: Double(ticks - uaEpochOffsetTicks) / 10_000_000)
    }

    static func ticks(for date: Date) -> Int64 {
        let seconds = date.timeIntervalSince1970
        guard !seconds.isNaN else { return 0 }
        if date >= maxDate { return .max }
        let relative = (seconds * 10_000_000).rounded()
        if relative <= -Double(uaEpochOffsetTicks) { return 0 }
        // Range-checked above: relative is within (-offset, maxTicks - offset).
        return Int64(relative) + uaEpochOffsetTicks
    }

    static func isMax(_ date: Date) -> Bool { date >= maxDate }
    static func isMin(_ date: Date) -> Bool { date <= minDate }
}

/// "svr=1;nsu=urn:x;ns=2;i=5" split into its ExpandedNodeId parts
/// (same order as open62541 and the reader).
struct ExpandedNodeIdText: Equatable {
    var serverIndex: UInt32 = 0
    var namespaceUri: String?
    var nodeId: OPCUANodeId

    static func parse(_ text: String) -> ExpandedNodeIdText? {
        var rest = Substring(text.trimmingCharacters(in: .whitespaces))
        var server: UInt32 = 0
        var uri: String?
        if rest.hasPrefix("svr=") {
            guard let semi = rest.firstIndex(of: ";"),
                  let value = UInt32(rest[rest.index(rest.startIndex, offsetBy: 4)..<semi]) else { return nil }
            server = value
            rest = rest[rest.index(after: semi)...]
        }
        if rest.hasPrefix("nsu=") {
            guard let semi = rest.firstIndex(of: ";") else { return nil }
            uri = String(rest[rest.index(rest.startIndex, offsetBy: 4)..<semi])
            rest = rest[rest.index(after: semi)...]
        }
        guard let id = OPCUANodeId.parse(String(rest)) else { return nil }
        return ExpandedNodeIdText(serverIndex: server, namespaceUri: uri, nodeId: id)
    }
}

// Reader

struct OPCUABinaryReader {
    private let bytes: [UInt8]
    private(set) var offset = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    var isAtEnd: Bool { offset >= bytes.count }
    var remaining: Int { bytes.count - offset }

    /// Element count of an array; more elements than bytes left means corrupt data.
    mutating func readArrayCount() throws -> Int {
        let count = Int(try readInt32())
        guard count <= remaining else { throw OPCUABinaryError.truncated }
        return max(count, 0)
    }

    mutating func readBytes(_ count: Int) throws -> [UInt8] {
        guard count >= 0, offset + count <= bytes.count else { throw OPCUABinaryError.truncated }
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }

    private mutating func readLE<T: FixedWidthInteger>(_: T.Type) throws -> T {
        let size = MemoryLayout<T>.size
        guard offset + size <= bytes.count else { throw OPCUABinaryError.truncated }
        var value: T = 0
        for i in 0..<size {
            value |= T(truncatingIfNeeded: bytes[offset + i]) << (8 * i)
        }
        offset += size
        return value
    }

    mutating func readUInt8() throws -> UInt8 { try readLE(UInt8.self) }
    mutating func readInt8() throws -> Int8 { Int8(bitPattern: try readUInt8()) }
    mutating func readUInt16() throws -> UInt16 { try readLE(UInt16.self) }
    mutating func readInt16() throws -> Int16 { Int16(bitPattern: try readUInt16()) }
    mutating func readUInt32() throws -> UInt32 { try readLE(UInt32.self) }
    mutating func readInt32() throws -> Int32 { Int32(bitPattern: try readUInt32()) }
    mutating func readUInt64() throws -> UInt64 { try readLE(UInt64.self) }
    mutating func readInt64() throws -> Int64 { Int64(bitPattern: try readUInt64()) }
    mutating func readFloat() throws -> Float { Float(bitPattern: try readUInt32()) }
    mutating func readDouble() throws -> Double { Double(bitPattern: try readUInt64()) }

    /// Length-prefixed bytes; nil for the null encoding (-1).
    mutating func readByteString() throws -> Data? {
        let length = try readInt32()
        guard length >= 0 else { return nil }
        return Data(try readBytes(Int(length)))
    }

    mutating func readString() throws -> String? {
        guard let data = try readByteString() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    mutating func readDateTime() throws -> Date {
        OPCUADateTime.date(fromTicks: try readInt64())
    }

    mutating func readGuid() throws -> String {
        let d1 = try readUInt32(), d2 = try readUInt16(), d3 = try readUInt16()
        let d4 = try readBytes(8)
        let tail = d4.map { String(format: "%02X", $0) }
        return String(format: "%08X-%04X-%04X-", d1, d2, d3)
            + tail[0..<2].joined() + "-" + tail[2..<8].joined()
    }

    /// NodeId, or ExpandedNodeId when `expanded` (namespace URI / server index flags).
    mutating func readNodeId(expanded: Bool = false) throws -> String {
        let encoding = try readUInt8()
        var id: OPCUANodeId
        switch encoding & 0x3F {
        case 0x00:
            id = OPCUANodeId(numericId: UInt32(try readUInt8()))
        case 0x01:
            let ns = UInt16(try readUInt8())
            id = OPCUANodeId(namespaceIndex: ns, numericId: UInt32(try readUInt16()))
        case 0x02:
            let ns = try readUInt16()
            id = OPCUANodeId(namespaceIndex: ns, numericId: try readUInt32())
        case 0x03:
            let ns = try readUInt16()
            id = OPCUANodeId(namespaceIndex: ns, stringId: try readString() ?? "")
        case 0x04:
            let ns = try readUInt16()
            id = OPCUANodeId(namespaceIndex: ns, identifierType: .guid, identifier: try readGuid())
        case 0x05:
            let ns = try readUInt16()
            let data = try readByteString() ?? Data()
            id = OPCUANodeId(namespaceIndex: ns, identifierType: .byteString,
                             identifier: data.base64EncodedString())
        default:
            throw OPCUABinaryError.invalid("NodeId encoding \(encoding)")
        }
        var text = id.toString()
        if expanded {
            if encoding & 0x80 != 0, let uri = try readString() { text = "nsu=\(uri);" + text }
            if encoding & 0x40 != 0 { text = "svr=\(try readUInt32());" + text }
        }
        return text
    }

    mutating func readQualifiedName() throws -> String {
        let ns = try readUInt16()
        let name = try readString() ?? ""
        return ns == 0 ? name : "\(ns):\(name)"
    }

    mutating func readLocalizedText() throws -> String {
        let mask = try readUInt8()
        if mask & 0x01 != 0 { _ = try readString() }
        return mask & 0x02 != 0 ? (try readString() ?? "") : ""
    }

    mutating func readExtensionObject() throws -> VariantValue {
        let typeId = try readNodeId()
        let encoding = try readUInt8()
        switch encoding {
        case 0x00:
            return .extensionObject(ExtensionObjectValue(encodingId: typeId, body: Data()))
        case 0x01, 0x02:
            let body = try readByteString() ?? Data()
            return .extensionObject(ExtensionObjectValue(encodingId: typeId, body: body, isXML: encoding == 0x02))
        default:
            throw OPCUABinaryError.invalid("ExtensionObject encoding \(encoding)")
        }
    }

    mutating func readVariant() throws -> VariantValue {
        let mask = try readUInt8()
        let type = mask & 0x3F
        if mask & 0x80 != 0 {
            let count = try readArrayCount()
            var items: [VariantValue] = []
            items.reserveCapacity(count)
            for _ in 0..<count { items.append(try readBuiltin(type)) }
            if mask & 0x40 != 0 {
                let dims = try readArrayCount()
                for _ in 0..<dims { _ = try readInt32() }
            }
            return .array(items)
        }
        return type == 0 ? .null : try readBuiltin(type)
    }

    mutating func readDataValue() throws -> VariantValue {
        let mask = try readUInt8()
        var value: VariantValue = .null
        if mask & 0x01 != 0 { value = try readVariant() }
        if mask & 0x02 != 0 { _ = try readUInt32() }
        if mask & 0x04 != 0 { _ = try readInt64() }
        if mask & 0x10 != 0 { _ = try readUInt16() }
        if mask & 0x08 != 0 { _ = try readInt64() }
        if mask & 0x20 != 0 { _ = try readUInt16() }
        return value
    }

    mutating func skipDiagnosticInfo(depth: Int = 0) throws {
        guard depth < 16 else { throw OPCUABinaryError.invalid("DiagnosticInfo nesting") }
        let mask = try readUInt8()
        if mask & 0x01 != 0 { _ = try readInt32() }
        if mask & 0x02 != 0 { _ = try readInt32() }
        if mask & 0x08 != 0 { _ = try readInt32() }
        if mask & 0x04 != 0 { _ = try readInt32() }
        if mask & 0x10 != 0 { _ = try readString() }
        if mask & 0x20 != 0 { _ = try readUInt32() }
        if mask & 0x40 != 0 { try skipDiagnosticInfo(depth: depth + 1) }
    }

    /// Builtin type 1...25.
    mutating func readBuiltin(_ type: UInt8) throws -> VariantValue {
        switch type {
        case 1: return .boolean(try readUInt8() != 0)
        case 2: return .sbyte(try readInt8())
        case 3: return .byte(try readUInt8())
        case 4: return .int16(try readInt16())
        case 5: return .uint16(try readUInt16())
        case 6: return .int32(try readInt32())
        case 7: return .uint32(try readUInt32())
        case 8: return .int64(try readInt64())
        case 9: return .uint64(try readUInt64())
        case 10: return .float(try readFloat())
        case 11: return .double(try readDouble())
        case 12, 16: return try readString().map { .string($0) } ?? .null
        case 13: return .dateTime(try readDateTime())
        case 14: return .guid(try readGuid())
        case 15: return try readByteString().map { .byteString($0) } ?? .null
        case 17: return .nodeId(try readNodeId())
        case 18: return .nodeId(try readNodeId(expanded: true))
        case 19: return .statusCode(try readUInt32())
        case 20: return .qualifiedName(try readQualifiedName())
        case 21: return .localizedText(try readLocalizedText())
        case 22: return try readExtensionObject()
        case 23: return try readDataValue()
        case 24: return try readVariant()
        case 25:
            try skipDiagnosticInfo()
            return .null
        default:
            throw OPCUABinaryError.invalid("Builtin type \(type)")
        }
    }
}

// Writer

struct OPCUABinaryWriter {
    private(set) var data = Data()

    mutating func writeBytes<S: Sequence>(_ bytes: S) where S.Element == UInt8 { data.append(contentsOf: bytes) }

    private mutating func writeLE<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    mutating func writeUInt8(_ v: UInt8) { data.append(v) }
    mutating func writeInt8(_ v: Int8) { writeLE(v) }
    mutating func writeUInt16(_ v: UInt16) { writeLE(v) }
    mutating func writeInt16(_ v: Int16) { writeLE(v) }
    mutating func writeUInt32(_ v: UInt32) { writeLE(v) }
    mutating func writeInt32(_ v: Int32) { writeLE(v) }
    mutating func writeUInt64(_ v: UInt64) { writeLE(v) }
    mutating func writeInt64(_ v: Int64) { writeLE(v) }
    mutating func writeFloat(_ v: Float) { writeLE(v.bitPattern) }
    mutating func writeDouble(_ v: Double) { writeLE(v.bitPattern) }

    mutating func writeByteString(_ value: Data?) {
        guard let value else { writeInt32(-1); return }
        writeInt32(Int32(value.count))
        data.append(value)
    }

    mutating func writeString(_ value: String?) {
        writeByteString(value.map { Data($0.utf8) })
    }

    mutating func writeDateTime(_ date: Date) {
        writeInt64(OPCUADateTime.ticks(for: date))
    }

    mutating func writeGuid(_ text: String) throws {
        guard let uuid = UUID(uuidString: OPCUANodeId.canonicalGuid(text)) else {
            throw OPCUABinaryError.invalid(String(localized: "Invalid GUID \(text)"))
        }
        let b = uuid.uuid
        // data1..data3 little-endian, data4 as is.
        writeUInt32(UInt32(b.0) << 24 | UInt32(b.1) << 16 | UInt32(b.2) << 8 | UInt32(b.3))
        writeUInt16(UInt16(b.4) << 8 | UInt16(b.5))
        writeUInt16(UInt16(b.6) << 8 | UInt16(b.7))
        writeBytes([b.8, b.9, b.10, b.11, b.12, b.13, b.14, b.15])
    }

    mutating func writeNodeId(_ text: String) throws {
        guard let id = OPCUANodeId.parse(text) else {
            throw OPCUABinaryError.invalid(String(localized: "Invalid NodeId \(text)"))
        }
        try writeNodeId(id)
    }

    /// `flags` are the ExpandedNodeId bits (0x80 namespace URI, 0x40 server index).
    mutating func writeNodeId(_ id: OPCUANodeId, flags: UInt8 = 0) throws {
        switch id.identifierType {
        case .numeric:
            let value = UInt32(id.identifier) ?? 0
            if id.namespaceIndex == 0 && value <= 0xFF {
                writeUInt8(0x00 | flags); writeUInt8(UInt8(value))
            } else if id.namespaceIndex <= 0xFF && value <= 0xFFFF {
                writeUInt8(0x01 | flags); writeUInt8(UInt8(id.namespaceIndex)); writeUInt16(UInt16(value))
            } else {
                writeUInt8(0x02 | flags); writeUInt16(id.namespaceIndex); writeUInt32(value)
            }
        case .string:
            writeUInt8(0x03 | flags); writeUInt16(id.namespaceIndex); writeString(id.identifier)
        case .guid:
            writeUInt8(0x04 | flags); writeUInt16(id.namespaceIndex); try writeGuid(id.identifier)
        case .byteString:
            writeUInt8(0x05 | flags); writeUInt16(id.namespaceIndex)
            writeByteString(Data(base64Encoded: id.identifier) ?? Data())
        }
    }

    mutating func writeExpandedNodeId(_ text: String) throws {
        guard let expanded = ExpandedNodeIdText.parse(text) else {
            throw OPCUABinaryError.invalid(String(localized: "Invalid NodeId \(text)"))
        }
        let uri = expanded.namespaceUri.flatMap { $0.isEmpty ? nil : $0 }
        var flags: UInt8 = 0
        if uri != nil { flags |= 0x80 }
        if expanded.serverIndex != 0 { flags |= 0x40 }
        try writeNodeId(expanded.nodeId, flags: flags)
        if let uri { writeString(uri) }
        if expanded.serverIndex != 0 { writeUInt32(expanded.serverIndex) }
    }

    mutating func writeQualifiedName(_ text: String) {
        if let colon = text.firstIndex(of: ":"), let ns = UInt16(text[..<colon]) {
            writeUInt16(ns); writeString(String(text[text.index(after: colon)...]))
        } else {
            writeUInt16(0); writeString(text)
        }
    }

    mutating func writeLocalizedText(_ text: String) {
        writeUInt8(0x02); writeString(text)
    }

    mutating func writeExtensionObject(_ eo: ExtensionObjectValue) throws {
        try writeNodeId(eo.encodingId)
        if eo.body.isEmpty {
            writeUInt8(0x00)
        } else {
            writeUInt8(eo.isXML ? 0x02 : 0x01)
            writeByteString(eo.body)
        }
    }

    /// Builtin type 1...24 (ExtensionObject values must be encoded by the caller).
    mutating func writeBuiltin(_ type: UInt8, _ value: VariantValue) throws {
        switch type {
        case 1: writeUInt8(value.coercedBool ? 1 : 0)
        case 2: writeInt8(Int8(clamping: try value.coercedInteger()))
        case 3: writeUInt8(UInt8(clamping: try value.coercedInteger()))
        case 4: writeInt16(Int16(clamping: try value.coercedInteger()))
        case 5: writeUInt16(UInt16(clamping: try value.coercedInteger()))
        case 6: writeInt32(Int32(clamping: try value.coercedInteger()))
        case 7: writeUInt32(UInt32(clamping: try value.coercedInteger()))
        case 8: writeInt64(Int64(clamping: try value.coercedInteger()))
        case 9: writeUInt64(try value.coercedUnsigned())
        case 10: writeFloat(Float(try value.coercedDouble()))
        case 11: writeDouble(try value.coercedDouble())
        case 12, 16: writeString(value.isNull ? nil : value.plainText)
        case 13:
            if case .dateTime(let d) = value { writeDateTime(d) } else { writeInt64(0) }
        case 14: try writeGuid(value.plainText)
        case 15:
            if case .byteString(let d) = value { writeByteString(d) } else { writeByteString(value.isNull ? nil : Data(value.plainText.utf8)) }
        case 17: try writeNodeId(value.isNull ? "i=0" : value.plainText)
        case 18: try writeExpandedNodeId(value.isNull ? "i=0" : value.plainText)
        case 19:
            if case .statusCode(let c) = value { writeUInt32(c) } else { writeUInt32(UInt32(clamping: try value.coercedInteger())) }
        case 20: writeQualifiedName(value.plainText)
        case 21: writeLocalizedText(value.plainText)
        case 22:
            // Only a real null becomes the null ExtensionObject; anything else
            // (e.g. a decoded structure) must be encoded by the caller first.
            switch value {
            case .extensionObject(let eo): try writeExtensionObject(eo)
            case .null: try writeNodeId("i=0"); writeUInt8(0x00)
            default:
                throw OPCUABinaryError.invalid(String(localized: "Encode nested structures before wrapping them in a Variant."))
            }
        case 23:
            writeUInt8(0x01); try writeVariant(value)
        case 24: try writeVariant(value)
        default:
            throw OPCUABinaryError.invalid("Builtin type \(type)")
        }
    }

    mutating func writeVariant(_ value: VariantValue) throws {
        switch value {
        case .null:
            writeUInt8(0)
        case .array(let items):
            let type = value.variantTypeCode
            writeUInt8(0x80 | type)
            writeInt32(Int32(items.count))
            for item in items { try writeBuiltin(type, item) }
        case .structure:
            throw OPCUABinaryError.invalid(String(localized: "Encode nested structures before wrapping them in a Variant."))
        default:
            let type = value.variantTypeCode
            writeUInt8(type)
            try writeBuiltin(type, value)
        }
    }
}

// Coercion for form input

extension VariantValue {
    /// Plain text without the "(null)" marker, for string-typed fields.
    var plainText: String {
        switch self {
        case .null: return ""
        case .string(let s), .localizedText(let s), .qualifiedName(let s),
             .nodeId(let s), .guid(let s), .opaque(let s): return s
        default: return description
        }
    }

    var coercedBool: Bool {
        switch self {
        case .boolean(let b): return b
        case .string(let s): return ["true", "1", "yes"].contains(s.lowercased())
        default: return (numericValue ?? 0) != 0
        }
    }

    func coercedDouble() throws -> Double {
        if let n = numericValue { return n }
        if case .null = self { return 0 }
        let text = plainText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        if text.isEmpty { return 0 }
        guard let d = Double(text) else {
            throw OPCUABinaryError.invalid(String(localized: "\"\(plainText)\" is not a number."))
        }
        return d
    }

    func coercedInteger() throws -> Int64 {
        switch self {
        case .uint64(let v): return Int64(clamping: v)
        case .int64(let v): return v
        default:
            if let n = numericValue {
                guard n.isFinite else {
                    throw OPCUABinaryError.invalid(String(localized: "\"\(description)\" is not an integer."))
                }
                // Double(Int64.max) is 2^63, so compare against the power of two.
                if n >= 0x1p63 { return .max }
                if n < -0x1p63 { return .min }
                return Int64(n.rounded())
            }
            if case .null = self { return 0 }
            let text = plainText.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { return 0 }
            guard let i = Int64(text) else {
                throw OPCUABinaryError.invalid(String(localized: "\"\(plainText)\" is not an integer."))
            }
            return i
        }
    }

    func coercedUnsigned() throws -> UInt64 {
        if case .uint64(let v) = self { return v }
        if case .string(let s) = self, let v = UInt64(s.trimmingCharacters(in: .whitespaces)) { return v }
        // Only floating-point values go through Double; integers above 2^53
        // would lose precision there (Int64.max would become 2^63).
        let floating: Double? = switch self {
        case .float(let f): Double(f)
        case .double(let d): d
        default: nil
        }
        if let n = floating, n.isFinite {
            if n <= 0 { return 0 }
            if n >= 0x1p64 { return .max }
            return UInt64(n.rounded())
        }
        return UInt64(clamping: try coercedInteger())
    }
}

// Structures

/// Encodes/decodes structure bodies with server-provided definitions.
struct StructureCodec {
    let definition: (String) -> CustomDataTypeDefinition?
    let layout: (String) -> ResolvedDataType?
    /// Embedded ExtensionObjects go back through the owning registry.
    var decodeNested: (ExtensionObjectValue) -> StructureValue? = { _ in nil }
    var encodeNested: (StructureValue) throws -> ExtensionObjectValue = {
        throw OPCUABinaryError.unresolvedType($0.dataTypeId)
    }

    /// Inline nesting limit; guards against self-referencing definitions.
    static let maxDepth = 32

    /// Decodes a complete body. Bytes left over mean the definition doesn't
    /// match the data (wrong layout, changed type), so the result would be
    /// garbage that a write-back could store on the device.
    func decode(_ def: CustomDataTypeDefinition, body: Data) throws -> StructureValue {
        var reader = OPCUABinaryReader(body)
        let value = try decodeStructure(def, from: &reader)
        guard reader.remaining == 0 else {
            throw OPCUABinaryError.invalid(String(localized: "\(reader.remaining) bytes left over after \(def.name); the type definition doesn't match the value."))
        }
        return value
    }

    func decodeStructure(_ def: CustomDataTypeDefinition, from reader: inout OPCUABinaryReader,
                         depth: Int = 0) throws -> StructureValue {
        guard depth < Self.maxDepth else { throw OPCUABinaryError.invalid("Structure nesting too deep") }
        var fields: [StructureFieldValue] = []
        func append(_ field: CustomDataTypeDefinition.Field, from reader: inout OPCUABinaryReader) throws {
            let (value, dims) = try decodeField(field, in: def, from: &reader, depth: depth)
            fields.append(StructureFieldValue(name: field.name, value: value, arrayDimensions: dims))
        }
        switch def.kind {
        case .structure, .structureWithSubtypedValues:
            for field in def.fields { try append(field, from: &reader) }
        case .structureWithOptionalFields:
            let mask = try Self.readMask(bits: def.optionalMaskBits, from: &reader)
            var order = 0
            for field in def.fields {
                if field.isOptional {
                    let bit = field.optionalBit ?? order
                    order += 1
                    guard bit < 32, mask & (UInt32(1) << UInt32(bit)) != 0 else { continue }
                }
                try append(field, from: &reader)
            }
        case .union, .unionWithSubtypedValues:
            let selector = try reader.readUInt32()
            guard selector != 0 else { break }
            guard let index = Self.unionIndex(for: selector, in: def) else {
                throw OPCUABinaryError.invalid(String(localized: "Union selector \(selector) doesn't match any field of \(def.name)."))
            }
            try append(def.fields[index], from: &reader)
        case .enumeration:
            throw OPCUABinaryError.invalid("Enumeration is not a structure")
        }
        return StructureValue(dataTypeId: def.dataTypeId, typeName: def.name, fields: fields)
    }

    /// Field index for a union selector: explicit SwitchValues (1.03
    /// dictionaries) or the 1-based field position (DataTypeDefinition).
    static func unionIndex(for selector: UInt32, in def: CustomDataTypeDefinition) -> Int? {
        if def.fields.contains(where: { $0.switchValue != nil }) {
            return def.fields.firstIndex { $0.switchValue == selector }
        }
        return Int(selector) <= def.fields.count ? Int(selector) - 1 : nil
    }

    static func unionSelector(for index: Int, in def: CustomDataTypeDefinition) -> UInt32 {
        def.fields[index].switchValue ?? UInt32(index + 1)
    }

    private static func maskBytes(_ bits: Int) -> Int { min(max((bits + 7) / 8, 1), 4) }

    private static func readMask(bits: Int, from reader: inout OPCUABinaryReader) throws -> UInt32 {
        var mask: UInt32 = 0
        for i in 0..<maskBytes(bits) { mask |= UInt32(try reader.readUInt8()) << UInt32(8 * i) }
        return mask
    }

    private static func writeMask(_ mask: UInt32, bits: Int, into writer: inout OPCUABinaryWriter) {
        for i in 0..<maskBytes(bits) { writer.writeUInt8(UInt8(truncatingIfNeeded: mask >> UInt32(8 * i))) }
    }

    private func decodeField(_ field: CustomDataTypeDefinition.Field, in def: CustomDataTypeDefinition,
                             from reader: inout OPCUABinaryReader, depth: Int) throws -> (VariantValue, [Int32]?) {
        let subtyped = field.isOptional && (def.kind == .structureWithSubtypedValues || def.kind == .unionWithSubtypedValues)
        guard field.valueRank >= 1 else {
            return (try decodeScalar(field.dataTypeId, subtyped: subtyped, from: &reader, depth: depth), nil)
        }
        var count: Int
        var dimensions: [Int32]?
        if field.valueRank > 1 {
            // Matrix: dimensions first, then all elements. The shape is kept
            // so a write-back sends the same dimensions.
            let dims = try reader.readArrayCount()
            count = dims == 0 ? 0 : 1
            var shape: [Int32] = []
            for _ in 0..<dims {
                let length = try reader.readInt32()
                let (product, overflow) = count.multipliedReportingOverflow(by: max(Int(length), 0))
                guard !overflow, product <= reader.remaining else { throw OPCUABinaryError.truncated }
                count = product
                shape.append(max(length, 0))
            }
            dimensions = shape
        } else {
            count = try reader.readArrayCount()
        }
        guard count > 0 else { return (.array([]), dimensions) }
        var items: [VariantValue] = []
        items.reserveCapacity(count)
        for _ in 0..<count {
            items.append(try decodeScalar(field.dataTypeId, subtyped: subtyped, from: &reader, depth: depth))
        }
        return (.array(items), dimensions)
    }

    func decodeScalar(_ dataTypeId: String, subtyped: Bool = false, from reader: inout OPCUABinaryReader,
                      depth: Int = 0) throws -> VariantValue {
        guard let layout = layout(dataTypeId) else { throw OPCUABinaryError.unresolvedType(dataTypeId) }
        switch layout {
        case .builtin(let type):
            let value = try reader.readBuiltin(subtyped && type != 22 ? 24 : type)
            return resolveNested(value)
        case .enumeration(let id):
            let def = definition(id)
            let raw: Int32
            switch def?.enumBits ?? 32 {
            case 8: raw = Int32(try reader.readUInt8())
            case 16: raw = Int32(try reader.readUInt16())
            default: raw = try reader.readInt32()
            }
            return .enumeration(EnumerationValue(value: raw, name: def?.enumName(for: raw)))
        case .structure(let id):
            if subtyped { return resolveNested(try reader.readExtensionObject()) }
            guard let nested = definition(id) else { throw OPCUABinaryError.unresolvedType(id) }
            return .structure(try decodeStructure(nested, from: &reader, depth: depth + 1))
        }
    }

    /// Decodes an embedded ExtensionObject when its type is known; arrays
    /// inside a Variant field are resolved element by element.
    private func resolveNested(_ value: VariantValue) -> VariantValue {
        switch value {
        case .extensionObject(let eo):
            return decodeNested(eo).map { .structure($0) } ?? value
        case .array(let items) where items.contains(where: \.isStructured):
            return .array(items.map(resolveNested))
        default:
            return value
        }
    }

    // Encoding

    func encode(_ value: StructureValue, as def: CustomDataTypeDefinition) throws -> Data {
        var writer = OPCUABinaryWriter()
        try encodeStructure(value, as: def, into: &writer)
        return writer.data
    }

    func encodeStructure(_ value: StructureValue, as def: CustomDataTypeDefinition,
                         into writer: inout OPCUABinaryWriter, depth: Int = 0) throws {
        guard depth < Self.maxDepth else { throw OPCUABinaryError.invalid("Structure nesting too deep") }
        switch def.kind {
        case .structure, .structureWithSubtypedValues:
            for field in def.fields {
                try encodeField(field, value: value.fieldValue(named: field.name), in: def, into: &writer, depth: depth)
            }
        case .structureWithOptionalFields:
            var mask: UInt32 = 0
            var bits: [Int] = []
            for field in def.fields where field.isOptional {
                let bit = field.optionalBit ?? bits.count
                bits.append(bit)
                // Two fields may share one switch bit (1.03), hence OR.
                if bit < 32, let v = value[field: field.name], !v.isNull { mask |= UInt32(1) << UInt32(bit) }
            }
            Self.writeMask(mask, bits: def.optionalMaskBits, into: &writer)
            var order = 0
            for field in def.fields {
                let present = value.fieldValue(named: field.name)
                if field.isOptional {
                    let bit = bits[order]
                    order += 1
                    // The decoder reads every field whose bit is set, so a null
                    // field sharing a set bit is written with its default value;
                    // skipping it would shift the rest of the body.
                    guard bit < 32, mask & (UInt32(1) << UInt32(bit)) != 0 else { continue }
                }
                try encodeField(field, value: present, in: def, into: &writer, depth: depth)
            }
        case .union, .unionWithSubtypedValues:
            guard let selected = value.fields.first,
                  let index = def.fields.firstIndex(where: { $0.name == selected.name }) else {
                writer.writeUInt32(0)
                return
            }
            writer.writeUInt32(Self.unionSelector(for: index, in: def))
            try encodeField(def.fields[index], value: selected, in: def, into: &writer, depth: depth)
        case .enumeration:
            throw OPCUABinaryError.invalid("Enumeration is not a structure")
        }
    }

    private func encodeField(_ field: CustomDataTypeDefinition.Field, value fieldValue: StructureFieldValue?,
                             in def: CustomDataTypeDefinition, into writer: inout OPCUABinaryWriter,
                             depth: Int) throws {
        let value = fieldValue?.value ?? .null
        let subtyped = field.isOptional && (def.kind == .structureWithSubtypedValues || def.kind == .unionWithSubtypedValues)
        guard field.valueRank >= 1 else {
            try encodeScalar(field.dataTypeId, value: value, subtyped: subtyped, into: &writer, depth: depth)
            return
        }
        let items: [VariantValue]
        switch value {
        case .array(let a): items = a
        case .null: items = []
        default: items = [value]
        }
        guard let count = Int32(exactly: items.count) else {
            throw OPCUABinaryError.invalid(String(localized: "Too many elements in \(field.name)."))
        }
        if field.valueRank > 1 {
            let dims = try Self.matrixDimensions(for: field, carried: fieldValue?.arrayDimensions, count: items.count)
            writer.writeInt32(Int32(dims.count))
            for d in dims { writer.writeInt32(d) }
        } else {
            writer.writeInt32(count)
        }
        for item in items {
            try encodeScalar(field.dataTypeId, value: item, subtyped: subtyped, into: &writer, depth: depth)
        }
    }

    /// Shape for a matrix field: the dimensions read with the value, else the
    /// definition's fixed ArrayDimensions; never a guessed 1-D shape.
    static func matrixDimensions(for field: CustomDataTypeDefinition.Field, carried: [Int32]?,
                                 count: Int) throws -> [Int32] {
        func product(_ dims: [Int32]) -> Int? {
            dims.reduce(Optional(1)) { acc, d in
                guard let acc, d >= 0 else { return nil }
                let (p, o) = acc.multipliedReportingOverflow(by: Int(d))
                return o ? nil : p
            }
        }
        if let carried, !carried.isEmpty, product(carried) == count { return carried }
        let declared = field.arrayDimensions.compactMap { Int32(exactly: $0) }
        if declared.count == field.matrixRank, declared.allSatisfy({ $0 > 0 }), product(declared) == count {
            return declared
        }
        if count == 0 { return Array(repeating: 0, count: max(field.matrixRank, 1)) }
        throw OPCUABinaryError.invalid(String(localized: "Matrix field \(field.name): the dimensions are unknown or don't match \(count) elements."))
    }

    func encodeScalar(_ dataTypeId: String, value: VariantValue, subtyped: Bool = false,
                      into writer: inout OPCUABinaryWriter, depth: Int = 0) throws {
        guard let layout = layout(dataTypeId) else { throw OPCUABinaryError.unresolvedType(dataTypeId) }
        switch layout {
        case .builtin(let type):
            // Structures inside ExtensionObject (22) or Variant (24/subtyped)
            // fields are encoded to their wire form first.
            try writer.writeBuiltin(subtyped && type != 22 ? 24 : type, try wireForm(value))
        case .enumeration(let id):
            let raw: Int32
            if case .enumeration(let e) = value { raw = e.value } else { raw = Int32(clamping: try value.coercedInteger()) }
            switch definition(id)?.enumBits ?? 32 {
            case 8: writer.writeUInt8(UInt8(clamping: raw))
            case 16: writer.writeUInt16(UInt16(clamping: raw))
            default: writer.writeInt32(raw)
            }
        case .structure(let id):
            guard let nested = definition(id) else { throw OPCUABinaryError.unresolvedType(id) }
            let structure: StructureValue
            switch value {
            case .structure(let s): structure = s
            case .extensionObject(let eo):
                // Kept unchanged when it can't be decoded (subtyped fields).
                if subtyped { try writer.writeExtensionObject(eo); return }
                guard let s = decodeNested(eo) else {
                    // A binary body of this very type is its inline encoding.
                    guard !eo.isXML, eo.encodingId == nested.encodingId else { throw OPCUABinaryError.unresolvedType(id) }
                    writer.writeBytes(eo.body)
                    return
                }
                structure = s
            default:
                structure = StructureValue(dataTypeId: id, typeName: nested.name, fields: [])
            }
            if subtyped {
                try writer.writeExtensionObject(try encodeNested(structure))
            } else {
                try encodeStructure(structure, as: nested, into: &writer, depth: depth + 1)
            }
        }
    }

    /// Decoded structures (also inside arrays) as ExtensionObjects.
    private func wireForm(_ value: VariantValue) throws -> VariantValue {
        switch value {
        case .structure(let s): return .extensionObject(try encodeNested(s))
        case .array(let items) where items.contains(where: \.isStructured): return .array(try items.map(wireForm))
        default: return value
        }
    }
}
