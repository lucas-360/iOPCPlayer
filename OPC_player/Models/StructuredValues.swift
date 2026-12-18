//
//  StructuredValues.swift
//  OPC_player
//
//  Structures, unions and enumerations defined by the server
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

// Wire form

/// Structured value as received: encoding NodeId plus the binary body.
struct ExtensionObjectValue: Sendable, Hashable, CustomStringConvertible {
    let encodingId: String
    let body: Data
    var isXML: Bool = false

    init(encodingId: String, body: Data, isXML: Bool = false) {
        self.encodingId = encodingId
        self.body = body
        self.isXML = isXML
    }

    init(from objc: OPCExtensionObject) {
        self.encodingId = OPCUANodeId(from: objc.typeId).toString()
        self.body = objc.body
        self.isXML = objc.isXml
    }

    func toObjC() -> OPCExtensionObject {
        // Strict parse: an unparsable id must not silently become a lenient
        // guess; the null NodeId makes the server reject the value instead.
        let typeId = OPCUANodeId.parse(encodingId)?.toObjC() ?? (try? OPCNodeId.parse(encodingId)) ?? OPCNodeId()
        return OPCExtensionObject(typeId: typeId, body: body, isXml: isXML)
    }

    var description: String {
        String(localized: "Structure (\(body.count) bytes, \(encodingId))")
    }
}

// Decoded values

struct StructureFieldValue: Sendable, Identifiable {
    let name: String
    var value: VariantValue
    /// Matrix shape (ValueRank > 1) as read from the wire, so a write keeps it.
    var arrayDimensions: [Int32]? = nil
    var id: String { name }
}

/// Decoded structure or union. A union carries only its selected field.
struct StructureValue: Sendable, CustomStringConvertible {
    let dataTypeId: String
    let typeName: String
    var fields: [StructureFieldValue]

    subscript(field name: String) -> VariantValue? {
        fields.first { $0.name == name }?.value
    }

    func fieldValue(named name: String) -> StructureFieldValue? {
        fields.first { $0.name == name }
    }

    var description: String {
        "{" + fields.map { "\($0.name): \($0.value.description)" }.joined(separator: ", ") + "}"
    }
}

struct EnumerationValue: Sendable, Hashable, CustomStringConvertible {
    let value: Int32
    let name: String?

    var description: String {
        guard let name, !name.isEmpty else { return String(value) }
        return "\(name) (\(value))"
    }
}

extension VariantValue {
    var isStructured: Bool {
        switch self {
        case .structure, .extensionObject: return true
        default: return false
        }
    }

    /// Decoded structure, resolving the raw wire form when the type is known.
    var structureValue: StructureValue? {
        switch self {
        case .structure(let s): return s
        case .extensionObject(let eo): return CustomTypeRegistry.shared.decode(eo)
        default: return nil
        }
    }

    /// Raw form resolved to `.structure` when possible (for display trees).
    var resolved: VariantValue {
        switch self {
        case .extensionObject(let eo):
            return CustomTypeRegistry.shared.decode(eo).map { .structure($0) } ?? self
        case .array(let items) where items.contains(where: \.isStructured):
            return .array(items.map(\.resolved))
        default:
            return self
        }
    }

    /// Builtin type a value would be sent as inside a Variant.
    var inferredBuiltinType: OPCUABuiltinType {
        switch self {
        case .null: return .variant
        case .boolean: return .boolean
        case .sbyte: return .sbyte
        case .byte: return .byte
        case .int16: return .int16
        case .uint16: return .uint16
        case .int32, .enumeration: return .int32
        case .uint32: return .uint32
        case .int64: return .int64
        case .uint64: return .uint64
        case .float: return .float
        case .double: return .double
        case .string, .opaque: return .string
        case .dateTime: return .dateTime
        case .guid: return .guid
        case .byteString: return .byteString
        case .nodeId: return .nodeId
        case .statusCode: return .statusCode
        case .qualifiedName: return .qualifiedName
        case .localizedText: return .localizedText
        case .extensionObject, .structure: return .extensionObject
        case .array(let items): return items.first?.inferredBuiltinType ?? .variant
        }
    }

    /// Builtin type id a value is written as inside a Variant. Unlike
    /// `inferredBuiltinType` it knows ExpandedNodeId (18): NodeId text with
    /// a namespace URI or server index can't be sent as a plain NodeId.
    var variantTypeCode: UInt8 {
        switch self {
        case .nodeId(let text) where Self.isExpandedNodeIdText(text):
            return 18
        case .array(let items):
            if items.contains(where: { $0.variantTypeCode == 18 }) { return 18 }
            return items.first?.variantTypeCode ?? 24
        default:
            return UInt8(inferredBuiltinType.rawValue)
        }
    }

    static func isExpandedNodeIdText(_ text: String) -> Bool {
        guard let expanded = ExpandedNodeIdText.parse(text) else { return false }
        return expanded.serverIndex != 0 || !(expanded.namespaceUri ?? "").isEmpty
    }

    /// True when the value itself (or an array element) is still a raw
    /// ExtensionObject, i.e. a form can't start from it.
    var containsUndecoded: Bool {
        switch self {
        case .extensionObject: return true
        case .array(let items): return items.contains { $0.containsUndecoded }
        default: return false
        }
    }

    /// True when any part, including fields of decoded structures, is still
    /// raw. Editors keep such parts unchanged; forms use this for a hint.
    var containsUndecodedParts: Bool {
        switch self {
        case .extensionObject: return true
        case .array(let items): return items.contains { $0.containsUndecodedParts }
        case .structure(let s): return s.fields.contains { $0.value.containsUndecodedParts }
        default: return false
        }
    }

    /// Numeric value for charts and statistics; nil for non-numeric values.
    var numericValue: Double? {
        switch self {
        case .boolean(let v): return v ? 1 : 0
        case .sbyte(let v): return Double(v)
        case .byte(let v): return Double(v)
        case .int16(let v): return Double(v)
        case .uint16(let v): return Double(v)
        case .int32(let v): return Double(v)
        case .uint32(let v): return Double(v)
        case .int64(let v): return Double(v)
        case .uint64(let v): return Double(v)
        case .float(let v): return Double(v)
        case .double(let v): return v
        case .enumeration(let v): return Double(v.value)
        default: return nil
        }
    }
}

// Type definitions

/// Server-provided definition of a structured or enumerated DataType.
struct CustomDataTypeDefinition: Sendable, Identifiable {
    enum Kind: Int32, Sendable {
        case structure = 0
        case structureWithOptionalFields = 1
        case union = 2
        case structureWithSubtypedValues = 3
        case unionWithSubtypedValues = 4
        case enumeration = -1
    }

    struct Field: Sendable, Identifiable {
        let name: String
        let dataTypeId: String
        /// -1 scalar, 0 scalar or array, >= 1 array dimensions.
        let valueRank: Int32
        let arrayDimensions: [UInt32]
        let maxStringLength: UInt32
        let isOptional: Bool
        let description: String
        /// Union selector from a 1.03 dictionary (SwitchValue); nil = index + 1.
        var switchValue: UInt32? = nil
        /// Bit in the optional-field mask from a 1.03 dictionary; nil = order.
        var optionalBit: Int? = nil
        var id: String { name }

        var isArray: Bool { valueRank >= 1 || valueRank == 0 }

        /// ValueRanks a definition may declare (-3...-1 scalar variants, 0
        /// and up array dimensions). The server sends the number; a larger
        /// rank than any real matrix has must not size an allocation.
        nonisolated static let valueRankRange: ClosedRange<Int32> = -3...32
        /// Dimension count of a matrix field, never above the supported range.
        nonisolated var matrixRank: Int { Int(min(valueRank, Self.valueRankRange.upperBound)) }
    }

    struct EnumField: Sendable, Identifiable {
        let value: Int64
        let name: String
        let displayName: String
        let description: String
        var id: Int64 { value }
    }

    let dataTypeId: String
    let name: String
    let kind: Kind
    let encodingId: String?
    let baseDataTypeId: String?
    let fields: [Field]
    let enumFields: [EnumField]
    /// Wire width of an enumeration inside a structure body (1.03 LengthInBits).
    var enumBits: Int = 32
    /// OptionSet (UInteger subtype): builtin base type 3/5/7/9; `enumFields`
    /// then hold bit positions, and values travel as that unsigned type.
    var optionSetBase: UInt8? = nil
    /// Width of the optional-field mask (1.03 dictionaries may use 8 or 16).
    var optionalMaskBits: Int = 32

    var id: String { dataTypeId }
    var isEnumeration: Bool { kind == .enumeration }
    var isOptionSet: Bool { optionSetBase != nil }
    var isUnion: Bool { kind == .union || kind == .unionWithSubtypedValues }

    func enumName(for value: Int32) -> String? {
        enumFields.first { $0.value == Int64(value) }.map { $0.displayName.isEmpty ? $0.name : $0.displayName }
    }

    /// Name of an OptionSet bit, or nil when the definition doesn't name it.
    func bitName(_ bit: Int) -> String? {
        enumFields.first { $0.value == Int64(bit) }.map { $0.displayName.isEmpty ? $0.name : $0.displayName }
    }

    /// "CurrentRead | CurrentWrite (0x3)"; unnamed set bits as "Bit n".
    func optionSetDescription(_ raw: UInt64) -> String {
        guard raw != 0 else { return "0x0" }
        let names = (0..<64).filter { raw & (UInt64(1) << UInt64($0)) != 0 }
            .map { bitName($0) ?? "Bit \($0)" }
        return names.joined(separator: " | ") + " (0x" + String(raw, radix: 16, uppercase: true) + ")"
    }
}

/// How a DataType is laid out on the wire.
enum ResolvedDataType: Sendable {
    /// Builtin type id 1...25 (22 = ExtensionObject, 24 = Variant).
    case builtin(UInt8)
    case enumeration(String)
    case structure(String)
}
