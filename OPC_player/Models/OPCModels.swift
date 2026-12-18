//
//  OPCModels.swift
//  OPC_player
//
//  Swift models wrapping OPC UA types for use in SwiftUI
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Combine
import SwiftUI
import UniformTypeIdentifiers

// Custom UTType for OPC UA Node Drag & Drop

nonisolated let opcuaNodeUTType = UTType(exportedAs: "com.opcplayer.opcua-node")

extension UTType {
    static var opcuaNode: UTType { opcuaNodeUTType }
}

// Draggable Node Info (for drag-drop transfers)

// nonisolated: the drag & drop machinery may encode/decode this off the main
// actor; a MainActor-isolated Codable/Transferable conformance (inferred under
// MainActor default isolation) would trap in the runtime isolation check.
nonisolated struct DraggableNodeInfo: Codable, Transferable, Sendable {
    let nodeId: OPCUANodeId
    let displayName: String
    let nodeClass: UInt32  // Store as UInt32 to match OPCUANodeClass.rawValue
    /// All nodes of a multi-selection dragged together (nil for one node).
    var group: [DraggableNodeInfo]? = nil

    /// The dragged nodes: the whole group, or this node alone.
    var expanded: [DraggableNodeInfo] { group ?? [self] }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: opcuaNodeUTType)
        // Also support plain text for interoperability
        CodableRepresentation(contentType: .json)
    }

    init(nodeId: OPCUANodeId, displayName: String, nodeClass: OPCUANodeClass) {
        self.nodeId = nodeId
        self.displayName = displayName
        self.nodeClass = nodeClass.rawValue
    }

    var opcuaNodeClass: OPCUANodeClass {
        OPCUANodeClass(rawValue: nodeClass) ?? .unspecified
    }
}

// Node ID

// nonisolated: a pure value type that crosses actors (drag & drop payloads,
// detached bridge calls); keeps Codable/Hashable conformances non-isolated.
nonisolated struct OPCUANodeId: Identifiable, Hashable, Codable, Sendable {
    let namespaceIndex: UInt16
    let identifierType: IdentifierType
    let identifier: String

    var id: String { toString() }

    enum IdentifierType: Int, Codable, Sendable {
        case numeric = 0
        case string = 1
        case guid = 2
        case byteString = 3
    }

    private enum CodingKeys: String, CodingKey {
        case namespaceIndex, identifierType, identifier
    }

    init(namespaceIndex: UInt16 = 0, numericId: UInt32) {
        self.namespaceIndex = namespaceIndex
        self.identifierType = .numeric
        self.identifier = String(numericId)
    }

    init(namespaceIndex: UInt16 = 0, stringId: String) {
        self.namespaceIndex = namespaceIndex
        self.identifierType = .string
        self.identifier = stringId
    }

    /// Designated init for identifier types (Guid / ByteString) that have no
    /// dedicated convenience initializer above. Canonicalizes the identifier
    /// so every creation path yields the same Equatable/Hashable value.
    init(namespaceIndex: UInt16, identifierType: IdentifierType, identifier: String) {
        self.namespaceIndex = namespaceIndex
        self.identifierType = identifierType
        self.identifier = Self.canonicalIdentifier(identifier, type: identifierType)
    }

    /// Decodes persisted NodeIds (favorites, drag payloads) and canonicalizes
    /// legacy GUID spellings (lowercase, braced). Encoding stays synthesized.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            namespaceIndex: try container.decode(UInt16.self, forKey: .namespaceIndex),
            identifierType: try container.decode(IdentifierType.self, forKey: .identifierType),
            identifier: try container.decode(String.self, forKey: .identifier)
        )
    }

    init(from objc: OPCNodeId) {
        let type = IdentifierType(rawValue: Int(objc.type.rawValue)) ?? .numeric
        let raw: String
        if let num = objc.identifier as? NSNumber {
            raw = String(num.uint32Value)
        } else if let str = objc.identifier as? String {
            raw = str
        } else if let data = objc.identifier as? Data {
            // ByteString: the bridge hands us NSData. Store the canonical Base64
            // form so toObjC() round-trips it via the b=… string initializer.
            raw = data.base64EncodedString()
        } else {
            raw = "0"
        }
        self.init(namespaceIndex: objc.namespaceIndex, identifierType: type, identifier: raw)
    }

    /// Canonical identifier text per type: Guid via `canonicalGuid`, ByteString
    /// re-encoded as standard Base64, numeric without leading zeros. Invalid
    /// input is kept verbatim (lenient for persisted legacy data).
    static func canonicalIdentifier(_ raw: String, type: IdentifierType) -> String {
        switch type {
        case .numeric:
            return UInt32(raw).map { String($0) } ?? raw
        case .string:
            return raw
        case .guid:
            return canonicalGuid(raw)
        case .byteString:
            return Data(base64Encoded: raw)?.base64EncodedString() ?? raw
        }
    }

    nonisolated func toObjC() -> OPCNodeId {
        switch identifierType {
        case .numeric:
            return OPCNodeId(namespace: namespaceIndex, numericId: UInt32(identifier) ?? 0)
        case .string:
            return OPCNodeId(namespace: namespaceIndex, stringId: identifier)
        case .guid:
            // Canonical identifiers are valid GUIDs; legacy junk becomes the null NodeId.
            return OPCNodeId(namespace: namespaceIndex, guidString: identifier) ?? OPCNodeId()
        case .byteString:
            return OPCNodeId(namespace: namespaceIndex, byteString: Data(base64Encoded: identifier) ?? Data())
        }
    }

    nonisolated func toString() -> String {
        var result = ""
        if namespaceIndex > 0 {
            result += "ns=\(namespaceIndex);"
        }
        switch identifierType {
        case .numeric: result += "i=\(identifier)"
        case .string: result += "s=\(identifier)"
        case .guid: result += "g=\(identifier)"
        case .byteString: result += "b=\(identifier)"
        }
        return result
    }

    nonisolated var isNull: Bool {
        identifierType == .numeric && namespaceIndex == 0 && identifier == "0"
    }

    /// Parse the OPC UA NodeId text forms `ns=N;{i,s,g,b}=…` and (with a
    /// resolver) `nsu=<uri>;…`; `svr=0;` is accepted, other servers are not.
    /// Surrounding whitespace is ignored. Returns nil for invalid input,
    /// including malformed Guid (g=) and non-Base64 ByteString (b=) ids, and
    /// for a namespace URI the resolver does not know.
    static func parse(_ raw: String, resolveNamespace: ((String) -> UInt16?)? = nil) -> OPCUANodeId? {
        var ns: UInt16 = 0
        var rest = Substring(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        if rest.hasPrefix("svr=") {
            guard let semi = rest.firstIndex(of: ";"), rest[rest.index(rest.startIndex, offsetBy: 4)..<semi] == "0" else {
                return nil
            }
            rest = rest[rest.index(after: semi)...]
        }
        if rest.hasPrefix("nsu=") {
            // Part 6: ';' and '%' inside the URI are percent-escaped.
            guard let semi = rest.firstIndex(of: ";"),
                  let uri = String(rest[rest.index(rest.startIndex, offsetBy: 4)..<semi]).removingPercentEncoding,
                  let index = resolveNamespace?(uri) else { return nil }
            ns = index
            rest = rest[rest.index(after: semi)...]
        } else if rest.hasPrefix("ns=") {
            guard let semi = rest.firstIndex(of: ";") else { return nil }
            let nsString = rest[rest.index(rest.startIndex, offsetBy: 3)..<semi]
            guard let parsed = UInt16(nsString) else { return nil }
            ns = parsed
            rest = rest[rest.index(after: semi)...]
        }
        guard let eq = rest.firstIndex(of: "=") else { return nil }
        let prefix = rest[..<eq]
        let value = String(rest[rest.index(after: eq)...])
        switch prefix {
        case "i":
            guard let id = UInt32(value) else { return nil }
            return OPCUANodeId(namespaceIndex: ns, numericId: id)
        case "s":
            return OPCUANodeId(namespaceIndex: ns, stringId: value)
        case "g":
            let guid = canonicalGuid(value)
            guard UUID(uuidString: guid) != nil else { return nil }
            return OPCUANodeId(namespaceIndex: ns, identifierType: .guid, identifier: guid)
        case "b":
            // Keep the ByteString identifier Base64-encoded here; the ObjC bridge
            // decodes it in initWithString: when toObjC() round-trips the b=… form.
            guard Data(base64Encoded: value) != nil else { return nil }
            return OPCUANodeId(namespaceIndex: ns, identifierType: .byteString, identifier: value)
        default:
            return nil
        }
    }

    /// Resolves `nsu=` against a namespace array (index = position).
    static func parse(_ raw: String, namespaces: [String]) -> OPCUANodeId? {
        parse(raw, resolveNamespace: { uri in namespaces.firstIndex(of: uri).flatMap { UInt16(exactly: $0) } })
    }

    /// `nsu=<uri>;…` when the namespace is known (ns > 0), else `toString()`.
    /// Survives a server that reorders its namespace table.
    func expandedString(namespaces: [String]) -> String {
        guard namespaceIndex > 0, Int(namespaceIndex) < namespaces.count else { return toString() }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: ";%")
        let uri = namespaces[Int(namespaceIndex)]
        let escaped = uri.addingPercentEncoding(withAllowedCharacters: allowed) ?? uri
        let short = toString()
        let identifierPart = short.firstIndex(of: ";").map { String(short[short.index(after: $0)...]) } ?? short
        return "nsu=\(escaped);\(identifierPart)"
    }

    /// Same identifier in another namespace.
    func withNamespaceIndex(_ index: UInt16) -> OPCUANodeId {
        OPCUANodeId(namespaceIndex: index, identifierType: identifierType, identifier: identifier)
    }

    /// Canonicalize a Guid identifier: strip surrounding braces and uppercase,
    /// so a server-provided Guid and a user-typed one compare equal. The ObjC
    /// bridge's `Guid::fromString` accepts braced and unbraced forms, so this
    /// unbraced canonical form round-trips losslessly through toObjC().
    nonisolated static func canonicalGuid(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("{") && s.hasSuffix("}") && s.count >= 2 {
            s = String(s.dropFirst().dropLast())
        }
        return s.uppercased()
    }

    // Standard OPC UA Node IDs
    static let root = OPCUANodeId(numericId: 84)
    static let objects = OPCUANodeId(numericId: 85)
    static let types = OPCUANodeId(numericId: 86)
    static let views = OPCUANodeId(numericId: 87)
    static let server = OPCUANodeId(numericId: 2253)
    /// HierarchicalReferences (i=33), the tree's reference type.
    static let hierarchicalReferences = OPCUANodeId(numericId: 33)
}

// Node Class

enum OPCUANodeClass: UInt32, CaseIterable, Identifiable {
    case unspecified = 0
    case object = 1
    case variable = 2
    case method = 4
    case objectType = 8
    case variableType = 16
    case referenceType = 32
    case dataType = 64
    case view = 128

    nonisolated var id: UInt32 { rawValue }

    /// Localized, user-facing NodeClass name.
    nonisolated var displayName: String {
        switch self {
        case .unspecified: return String(localized: "Unspecified")
        case .object: return String(localized: "Object")
        case .variable: return String(localized: "Variable")
        case .method: return String(localized: "Method")
        case .objectType: return String(localized: "Object Type")
        case .variableType: return String(localized: "Variable Type")
        case .referenceType: return String(localized: "Reference Type")
        case .dataType: return String(localized: "Data Type")
        case .view: return String(localized: "View")
        }
    }

    nonisolated var iconName: String {
        switch self {
        case .unspecified: return "questionmark.circle"
        case .object: return "cube"
        case .variable: return "number"
        case .method: return "function"
        case .objectType: return "cube.transparent"
        case .variableType: return "number.square"
        case .referenceType: return "arrow.triangle.branch"
        case .dataType: return "doc.text"
        case .view: return "eye"
        }
    }

    /// Returns the color used to represent this node class in the UI
    nonisolated var iconColor: Color {
        switch self {
        case .object: return .blue
        case .variable: return .green
        case .method: return .orange
        case .objectType, .variableType: return .purple
        case .dataType: return .cyan
        case .referenceType: return .pink
        case .view: return .indigo
        default: return .gray
        }
    }
}

// Data Types

enum OPCUABuiltinType: Int, CaseIterable, Identifiable {
    case boolean = 1
    case sbyte = 2
    case byte = 3
    case int16 = 4
    case uint16 = 5
    case int32 = 6
    case uint32 = 7
    case int64 = 8
    case uint64 = 9
    case float = 10
    case double = 11
    case string = 12
    case dateTime = 13
    case guid = 14
    case byteString = 15
    case nodeId = 17
    /// NodeId with namespace URI and/or server index ("nsu=…;s=Tag"); the
    /// value travels as `.nodeId` text.
    case expandedNodeId = 18
    case statusCode = 19
    case qualifiedName = 20
    case localizedText = 21
    case extensionObject = 22
    case variant = 24

    nonisolated var id: Int { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .boolean: return "Boolean"
        case .sbyte: return "SByte"
        case .byte: return "Byte"
        case .int16: return "Int16"
        case .uint16: return "UInt16"
        case .int32: return "Int32"
        case .uint32: return "UInt32"
        case .int64: return "Int64"
        case .uint64: return "UInt64"
        case .float: return "Float"
        case .double: return "Double"
        case .string: return "String"
        case .dateTime: return "DateTime"
        case .guid: return "Guid"
        case .byteString: return "ByteString"
        case .nodeId: return "NodeId"
        case .expandedNodeId: return "ExpandedNodeId"
        case .statusCode: return "StatusCode"
        case .qualifiedName: return "QualifiedName"
        case .localizedText: return "LocalizedText"
        case .extensionObject: return "ExtensionObject"
        case .variant: return "Variant"
        }
    }
}

// Date formats

/// DateTime text with second and millisecond precision: values change
/// within a minute, and recorded or exported text must keep that.
nonisolated enum OPCDateFormat {
    /// Localized date and time with seconds and milliseconds.
    static let display = Date.FormatStyle()
        .year().month(.twoDigits).day(.twoDigits)
        .hour().minute().second().secondFraction(.fractional(3))
    /// Locale-neutral ISO 8601 with fractional seconds, for persistence and export.
    static let persist = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
}

// Variant Value

/// Type-safe representation of an OPC UA Variant value
enum VariantValue: CustomStringConvertible, Sendable {
    case null
    case boolean(Bool)
    case sbyte(Int8)
    case byte(UInt8)
    case int16(Int16)
    case uint16(UInt16)
    case int32(Int32)
    case uint32(UInt32)
    case int64(Int64)
    case uint64(UInt64)
    case float(Float)
    case double(Double)
    case string(String)
    case dateTime(Date)
    case guid(String)
    case byteString(Data)
    case nodeId(String)
    case statusCode(UInt32)
    case qualifiedName(String)
    case localizedText(String)
    case array([VariantValue])
    /// Structured value whose type is not resolved yet (raw wire form).
    case extensionObject(ExtensionObjectValue)
    /// Decoded structure or union.
    case structure(StructureValue)
    /// Enumeration value with its server-provided name.
    case enumeration(EnumerationValue)
    /// Fallback for types not yet modeled
    case opaque(String)

    var description: String {
        switch self {
        case .null: return "(null)"
        case .boolean(let v): return String(describing: v)
        case .sbyte(let v): return String(v)
        case .byte(let v): return String(v)
        case .int16(let v): return String(v)
        case .uint16(let v): return String(v)
        case .int32(let v): return String(v)
        case .uint32(let v): return String(v)
        case .int64(let v): return String(v)
        case .uint64(let v): return String(v)
        case .float(let v): return String(v)
        case .double(let v): return String(v)
        case .string(let v): return v
        case .dateTime(let v):
            // 0 ticks means "no time" on the wire; the end of time is a marker too.
            if OPCUADateTime.isMin(v) { return "(null)" }
            if OPCUADateTime.isMax(v) { return "MaxDateTime" }
            return v.formatted(OPCDateFormat.display)
        case .guid(let v): return v
        case .byteString(let v): return "\(v.count) bytes"
        case .nodeId(let v): return v
        case .statusCode(let v): return String(format: "0x%08X", v)
        case .qualifiedName(let v): return v
        case .localizedText(let v): return v
        case .array(let v): return "[\(v.map(\.description).joined(separator: ", "))]"
        case .extensionObject(let v):
            if let decoded = CustomTypeRegistry.shared.decode(v) { return decoded.description }
            return v.description
        case .structure(let v): return v.description
        case .enumeration(let v): return v.description
        case .opaque(let v): return v
        }
    }

    /// Text for the history database and exports: like `description`, but
    /// DateTime values (also inside arrays) as locale-neutral ISO 8601, so
    /// recorded text does not depend on the display language. `describe`
    /// renders everything else (e.g. a type registry for structures).
    func persistDescription(describe: (VariantValue) -> String = { $0.description }) -> String {
        switch self {
        case .dateTime(let v):
            return v.formatted(OPCDateFormat.persist)
        case .array(let items) where items.contains(where: \.containsDateTime):
            return "[\(items.map { $0.persistDescription(describe: describe) }.joined(separator: ", "))]"
        default:
            return describe(self)
        }
    }

    private var containsDateTime: Bool {
        switch self {
        case .dateTime: return true
        case .array(let items): return items.contains(where: \.containsDateTime)
        default: return false
        }
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }
}

struct OPCUAVariant: CustomStringConvertible {
    let typedValue: VariantValue
    let builtinType: OPCUABuiltinType
    let isArray: Bool
    /// Matrix shape (ValueRank >= 2, row-major); empty for scalars and 1-D arrays.
    let arrayDimensions: [UInt32]
    /// Locale of a scalar LocalizedText ("" = none), kept so writing the text
    /// back does not drop it.
    var locale: String = ""

    /// Legacy accessor for backward compatibility. Prefer `typedValue` for type-safe access.
    var value: Any? {
        switch typedValue {
        case .null: return nil
        case .boolean(let v): return v
        case .sbyte(let v): return v
        case .byte(let v): return v
        case .int16(let v): return v
        case .uint16(let v): return v
        case .int32(let v): return v
        case .uint32(let v): return v
        case .int64(let v): return v
        case .uint64(let v): return v
        case .float(let v): return v
        case .double(let v): return v
        case .string(let v): return v
        case .dateTime(let v): return v
        case .guid(let v): return v
        case .byteString(let v): return v
        case .nodeId(let v): return v
        case .statusCode(let v): return v
        case .qualifiedName(let v): return v
        case .localizedText(let v): return v
        case .array(let v): return v
        case .extensionObject(let v): return v
        case .structure(let v): return v
        case .enumeration(let v): return v.value
        case .opaque(let v): return v
        }
    }

    init(value: Any?, type: OPCUABuiltinType, isArray: Bool = false, arrayDimensions: [UInt32] = []) {
        self.builtinType = type
        self.isArray = isArray
        self.arrayDimensions = arrayDimensions
        self.typedValue = Self.toTypedValue(value, type: type)
    }

    init(typedValue: VariantValue, type: OPCUABuiltinType, isArray: Bool = false, arrayDimensions: [UInt32] = []) {
        self.typedValue = typedValue
        self.builtinType = type
        self.isArray = isArray
        self.arrayDimensions = arrayDimensions
    }

    init(from objc: OPCVariant?) {
        guard let objc = objc else {
            self.typedValue = .null
            self.builtinType = .variant
            self.isArray = false
            self.arrayDimensions = []
            return
        }
        let type = OPCUABuiltinType(rawValue: Int(objc.builtinType.rawValue)) ?? .variant
        self.builtinType = type
        self.isArray = objc.isArray
        self.arrayDimensions = (objc.arrayDimensions ?? []).map(\.uint32Value)
        if objc.isArray, let elements = objc.value as? [Any] {
            self.typedValue = .array(elements.map { Self.toTypedValue($0, type: type) })
        } else {
            self.typedValue = Self.toTypedValue(objc.value, type: type)
            if let text = objc.value as? OPCLocalizedText { self.locale = text.locale }
        }
    }

    private static func toTypedValue(_ value: Any?, type: OPCUABuiltinType) -> VariantValue {
        guard let value = value, !(value is NSNull) else { return .null }
        // Numbers arrive as NSNumber (or, for legacy paths, as text).
        let number = value as? NSNumber
        let text = value as? String
        switch type {
        case .boolean: return .boolean(number?.boolValue ?? (text == "true"))
        case .sbyte: return .sbyte(number?.int8Value ?? text.flatMap { Int8($0) } ?? 0)
        case .byte: return .byte(number?.uint8Value ?? text.flatMap { UInt8($0) } ?? 0)
        case .int16: return .int16(number?.int16Value ?? text.flatMap { Int16($0) } ?? 0)
        case .uint16: return .uint16(number?.uint16Value ?? text.flatMap { UInt16($0) } ?? 0)
        case .int32: return .int32(number?.int32Value ?? text.flatMap { Int32($0) } ?? 0)
        case .uint32: return .uint32(number?.uint32Value ?? text.flatMap { UInt32($0) } ?? 0)
        case .int64: return .int64(number?.int64Value ?? text.flatMap { Int64($0) } ?? 0)
        case .uint64: return .uint64(number?.uint64Value ?? text.flatMap { UInt64($0) } ?? 0)
        case .float: return .float(number?.floatValue ?? text.flatMap { Float($0) } ?? 0)
        case .double: return .double(number?.doubleValue ?? text.flatMap { Double($0) } ?? 0)
        case .string: return .string(text ?? String(describing: value))
        case .dateTime: return .dateTime(value as? Date ?? Date())
        case .guid: return .guid(text ?? "")
        case .byteString: return .byteString(value as? Data ?? Data())
        case .nodeId: return .nodeId(String(describing: value))
        case .expandedNodeId:
            return .nodeId((value as? OPCExpandedNodeId)?.toString() ?? String(describing: value))
        case .statusCode: return .statusCode(number?.uint32Value ?? 0)
        case .qualifiedName: return .qualifiedName(String(describing: value))
        case .localizedText: return .localizedText(String(describing: value))
        case .extensionObject:
            guard let eo = value as? OPCExtensionObject else { return .opaque(String(describing: value)) }
            return .extensionObject(ExtensionObjectValue(from: eo))
        case .variant:
            if let inner = value as? OPCVariant { return OPCUAVariant(from: inner).typedValue }
            return .opaque(String(describing: value))
        }
    }

    /// Why a value cannot be sent to the server. Never written as a fallback
    /// (text, an empty Variant or a shortened array) instead.
    nonisolated enum ConversionError: LocalizedError, Sendable {
        /// A structure the type registry cannot encode (unknown type definition).
        case unencodableStructure(String)
        /// An element of a structure array that is no structure.
        case notAStructure(String)
        /// A value kind the bridge has no wire form for.
        case unsupported(String)

        var errorDescription: String? {
            switch self {
            case .unencodableStructure(let type):
                String(localized: "The structure \(type) cannot be encoded: its data type definition is unknown.")
            case .notAStructure(let value):
                String(localized: "Every element of a structure array must be a structure (found \(value)).")
            case .unsupported(let value):
                String(localized: "The value \(value) cannot be written.")
            }
        }
    }

    /// The bridge value for writes and method arguments. Throws instead of
    /// sending text, an empty Variant or a silently shortened array.
    func toObjC() throws(ConversionError) -> OPCVariant {
        func typed(_ value: Any, _ type: OPCBuiltinType) -> OPCVariant {
            OPCVariant(value: value, builtinType: type, isArray: false)
        }
        switch typedValue {
        case .null:
            // No value: the bridge refuses to write it instead of sending "".
            return OPCVariant()
        case .boolean(let v): return OPCVariant(bool: v)
        case .sbyte(let v): return typed(NSNumber(value: v), .sByte)
        case .byte(let v): return typed(NSNumber(value: v), .byte)
        case .int16(let v): return typed(NSNumber(value: v), .int16)
        case .uint16(let v): return typed(NSNumber(value: v), .uInt16)
        case .int32(let v): return OPCVariant(int32: v)
        case .uint32(let v): return OPCVariant(uInt32: v)
        case .int64(let v): return OPCVariant(int64: v)
        case .uint64(let v): return OPCVariant(uInt64: v)
        case .float(let v): return OPCVariant(float: v)
        case .double(let v): return OPCVariant(double: v)
        case .string(let v): return OPCVariant(string: v)
        case .dateTime(let v): return OPCVariant(date: v)
        case .byteString(let d): return OPCVariant(data: d)
        // The bridge validates the Guid text and rejects malformed input.
        case .guid(let g): return typed(g, .guid)
        case .nodeId(let s):
            // The bridge parses ExpandedNodeId text itself (nsu=, svr=).
            if builtinType == .expandedNodeId { return typed(s, .expandedNodeId) }
            // Invalid text stays text; the bridge rejects it with an error
            // instead of writing i=0.
            if let nodeId = OPCUANodeId.parse(s)?.toObjC() { return OPCVariant(nodeId: nodeId) }
            return typed(s, .nodeId)
        case .statusCode(let code): return typed(NSNumber(value: code), .statusCode)
        case .localizedText(let text):
            if !locale.isEmpty { return typed(OPCLocalizedText(locale: locale, text: text), .localizedText) }
            return typed(text, .localizedText)
        case .qualifiedName(let name): return typed(name, .qualifiedName)
        case .enumeration(let e):
            return OPCVariant(int32: e.value)
        case .extensionObject(let eo):
            return OPCVariant(extensionObject: eo.toObjC())
        case .structure(let s):
            guard let eo = CustomTypeRegistry.shared.encode(s) else {
                throw .unencodableStructure(s.typeName)
            }
            return OPCVariant(extensionObject: eo.toObjC())
        case .array(let values):
            let dimensions: [NSNumber]? = arrayDimensions.count > 1 ? arrayDimensions.map { NSNumber(value: $0) } : nil
            if values.contains(where: \.isStructured) {
                // Every element must encode; a shorter array would shift data.
                var objects: [Any] = []
                objects.reserveCapacity(values.count)
                for value in values {
                    switch value {
                    case .extensionObject(let eo):
                        objects.append(eo.toObjC())
                    case .structure(let s):
                        guard let eo = CustomTypeRegistry.shared.encode(s) else {
                            throw .unencodableStructure(s.typeName)
                        }
                        objects.append(eo.toObjC())
                    default:
                        throw .notAStructure(value.description)
                    }
                }
                return OPCVariant(array: objects, type: .extensionObject, arrayDimensions: dimensions)
            }
            if builtinType == .variant {
                var elements: [Any] = []
                elements.reserveCapacity(values.count)
                for value in values {
                    elements.append(try OPCUAVariant(typedValue: value, type: value.inferredBuiltinType).toObjC())
                }
                return OPCVariant(array: elements, type: .variant, arrayDimensions: dimensions)
            }
            let objcType = OPCBuiltinType(rawValue: builtinType.rawValue) ?? .string
            var elements: [Any] = []
            elements.reserveCapacity(values.count)
            for value in values {
                // ExpandedNodeId elements go as text, so nsu=/svr= survive.
                if builtinType == .expandedNodeId, case .nodeId(let text) = value {
                    elements.append(text)
                } else {
                    elements.append(try Self.objcScalar(value))
                }
            }
            return OPCVariant(array: elements, type: objcType, arrayDimensions: dimensions)
        case .opaque(let text):
            throw .unsupported(text)
        }
    }

    /// Map a scalar VariantValue to the Objective-C element value the bridge
    /// expects for an array OPCVariant (NSNumber, NSString, NSDate, NSData,
    /// OPCNodeId); never display text for typed values.
    private static func objcScalar(_ v: VariantValue) throws(ConversionError) -> Any {
        switch v {
        case .boolean(let b): return NSNumber(value: b)
        case .sbyte(let x): return NSNumber(value: x)
        case .byte(let x): return NSNumber(value: x)
        case .int16(let x): return NSNumber(value: x)
        case .uint16(let x): return NSNumber(value: x)
        case .int32(let x): return NSNumber(value: x)
        case .uint32(let x): return NSNumber(value: x)
        case .int64(let x): return NSNumber(value: x)
        case .uint64(let x): return NSNumber(value: x)
        case .float(let x): return NSNumber(value: x)
        case .double(let x): return NSNumber(value: x)
        case .string(let x): return x
        case .dateTime(let d): return d as NSDate
        case .byteString(let d): return d as NSData
        case .guid(let g): return g
        case .nodeId(let s): return OPCUANodeId.parse(s)?.toObjC() ?? s
        case .statusCode(let code): return NSNumber(value: code)
        case .localizedText(let text): return text
        case .qualifiedName(let name): return name
        case .enumeration(let e): return NSNumber(value: e.value)
        // The bridge rejects a missing element with a clear error.
        case .null: return NSNull()
        case .array, .extensionObject, .structure, .opaque:
            throw .unsupported(v.description)
        }
    }

    var description: String { typedValue.description }

    var isEmpty: Bool { typedValue.isNull }
}

// Data Value

struct OPCUADataValue {
    let value: OPCUAVariant
    let status: OPCUAStatusCode
    let sourceTimestamp: Date?
    let serverTimestamp: Date?

    init(value: OPCUAVariant, status: OPCUAStatusCode = .good,
         sourceTimestamp: Date? = nil, serverTimestamp: Date? = nil) {
        self.value = value
        self.status = status
        self.sourceTimestamp = sourceTimestamp
        self.serverTimestamp = serverTimestamp
    }

    init(from objc: OPCDataValue?) {
        guard let objc = objc else {
            self.value = OPCUAVariant(value: nil, type: .variant)
            self.status = .good
            self.sourceTimestamp = nil
            self.serverTimestamp = nil
            return
        }
        self.value = OPCUAVariant(from: objc.value)
        self.status = OPCUAStatusCode(code: objc.status.code)
        self.sourceTimestamp = objc.sourceTimestamp
        self.serverTimestamp = objc.serverTimestamp
    }

    var isGood: Bool { status.isGood }
    var hasValue: Bool { !value.isEmpty }
}

// Status Code

struct OPCUAStatusCode: CustomStringConvertible, Sendable {
    let code: UInt32

    nonisolated init(code: UInt32) {
        self.code = code
    }

    nonisolated var isGood: Bool { (code & 0xC0000000) == 0 }
    nonisolated var isUncertain: Bool { (code & 0x40000000) != 0 }
    nonisolated var isBad: Bool { (code & 0x80000000) != 0 }

    nonisolated var description: String {
        if code == 0 { return "Good" }
        return String(format: "0x%08X", code)
    }

    /// Symbolic name from the stack, e.g. "BadInvalidState".
    nonisolated var name: String {
        code == 0 ? "Good" : OPCStatusCode(code: code).toString()
    }

    /// "BadInvalidState (0x80AF0000): the object is in the wrong state…" so a
    /// failed call tells the user what the server meant.
    nonisolated var explained: String {
        let hex = String(format: "0x%08X", code)
        if let reason = Self.reason(for: code) { return "\(name) (\(hex)): \(reason)" }
        return "\(name) (\(hex))"
    }

    /// Reasons for the codes a client runs into most; others show name and
    /// hex. Keyed by the code without its info bits (as UA_StatusCode_name
    /// does), checked against the stack's names in OPCUAStatusCodeTests.
    nonisolated static func reason(for code: UInt32) -> String? {
        switch code & 0xFFFF_0000 {
        case 0x80010000: return String(localized: "The server reported an unexpected error.")
        case 0x80020000: return String(localized: "The server reported an internal error.")
        case 0x80040000: return String(localized: "The server has no free resources for this request.")
        case 0x80050000: return String(localized: "A communication error occurred.")
        case 0x800A0000: return String(localized: "The server did not answer in time.")
        case 0x800B0000: return String(localized: "The server does not support this service.")
        case 0x800C0000: return String(localized: "The server is shutting down.")
        case 0x800D0000: return String(localized: "Not connected to the server.")
        case 0x800E0000: return String(localized: "The server has halted.")
        case 0x80100000: return String(localized: "Too many operations in one request. Try fewer nodes at once.")
        case 0x80120000: return String(localized: "The server rejected the certificate.")
        case 0x80130000: return String(localized: "A security check failed.")
        case 0x801A0000: return String(localized: "The server does not trust the client certificate.")
        case 0x801F0000: return String(localized: "Your user is not allowed to do this.")
        case 0x80200000, 0x80210000: return String(localized: "The server rejected the user credentials.")
        case 0x80250000, 0x80260000: return String(localized: "The session is no longer valid. Reconnect.")
        case 0x80280000: return String(localized: "The subscription no longer exists on the server.")
        case 0x80310000: return String(localized: "No communication with the device.")
        case 0x80340000: return String(localized: "The node does not exist on this server.")
        case 0x80350000: return String(localized: "The attribute is not valid for this node.")
        case 0x80360000: return String(localized: "The index range is invalid.")
        case 0x80370000: return String(localized: "There is no data in the requested index range.")
        case 0x803A0000: return String(localized: "The node is not readable.")
        case 0x803B0000: return String(localized: "The node is not writable.")
        case 0x803C0000: return String(localized: "The value is outside the allowed range.")
        case 0x803D0000: return String(localized: "The server does not support this operation.")
        case 0x803E0000: return String(localized: "The requested item was not found.")
        case 0x80400000: return String(localized: "The server has not implemented this.")
        case 0x80420000: return String(localized: "The monitored item no longer exists on the server.")
        case 0x80450000: return String(localized: "The server does not allow this filter.")
        case 0x80740000: return String(localized: "An argument has the wrong data type.")
        case 0x80750000: return String(localized: "The method does not exist on this object.")
        case 0x80760000: return String(localized: "Input arguments are missing.")
        case 0x80770000: return String(localized: "The server has too many subscriptions.")
        case 0x80790000: return String(localized: "There is no subscription to publish on.")
        case 0x80850000: return String(localized: "The request timed out on the server.")
        case 0x80860000: return String(localized: "The secure channel was closed. Reconnect.")
        case 0x808A0000: return String(localized: "The device is not connected.")
        case 0x808B0000: return String(localized: "The device reports a failure.")
        case 0x808D0000: return String(localized: "The device is out of service.")
        case 0x80970000: return String(localized: "A condition refresh is already running.")
        case 0x80980000: return String(localized: "The condition is already disabled.")
        case 0x80990000: return String(localized: "The condition is disabled.")
        case 0x80AB0000: return String(localized: "An argument is invalid.")
        case 0x80AC0000: return String(localized: "The server rejected the connection.")
        case 0x80AD0000: return String(localized: "The connection was closed by the server.")
        case 0x80AE0000: return String(localized: "The connection has been closed.")
        case 0x80AF0000: return String(localized: "The object is in a state in which this is not allowed (e.g. the program is not running or already running).")
        case 0x80BF0000: return String(localized: "The state is not active.")
        case 0x80CC0000: return String(localized: "The condition is already enabled.")
        case 0x80CD0000: return String(localized: "The dialog is not active.")
        case 0x80CE0000: return String(localized: "The response is not valid for this dialog.")
        case 0x80CF0000: return String(localized: "This branch is already acknowledged.")
        case 0x80D00000: return String(localized: "This branch is already confirmed.")
        case 0x80D10000: return String(localized: "The condition is already shelved.")
        case 0x80D20000: return String(localized: "The condition is not shelved.")
        case 0x80D30000: return String(localized: "The shelving time is out of range.")
        case 0x80DB0000: return String(localized: "The server has too many monitored items.")
        case 0x80E50000: return String(localized: "Too many input arguments.")
        case 0x80E60000: return String(localized: "Not allowed over this secure channel. Use Sign or SignAndEncrypt.")
        default: return nil
        }
    }

    /// Every code `reason(for:)` explains, for the table test.
    nonisolated static let explainedCodes: [UInt32] = [
        0x80010000, 0x80020000, 0x80040000, 0x80050000, 0x800A0000, 0x800B0000, 0x800C0000, 0x800D0000,
        0x800E0000, 0x80100000, 0x80120000, 0x80130000, 0x801A0000, 0x801F0000, 0x80200000, 0x80210000,
        0x80250000, 0x80260000, 0x80280000, 0x80310000, 0x80340000, 0x80350000, 0x80360000, 0x80370000,
        0x803A0000, 0x803B0000, 0x803C0000, 0x803D0000, 0x803E0000, 0x80400000, 0x80420000, 0x80450000,
        0x80740000, 0x80750000, 0x80760000, 0x80770000, 0x80790000, 0x80850000, 0x80860000, 0x808A0000,
        0x808B0000, 0x808D0000, 0x80970000, 0x80980000, 0x80990000, 0x80AB0000, 0x80AC0000, 0x80AD0000,
        0x80AE0000, 0x80AF0000, 0x80BF0000, 0x80CC0000, 0x80CD0000, 0x80CE0000, 0x80CF0000, 0x80D00000,
        0x80D10000, 0x80D20000, 0x80D30000, 0x80DB0000, 0x80E50000, 0x80E60000,
    ]

    /// The OPC UA status a bridge error carries (OPCUAStatusCodeErrorKey),
    /// nil for errors without one.
    nonisolated init?(error: any Error) {
        let ns = error as NSError
        guard let number = ns.userInfo[OPCUAStatusCodeErrorKey] as? NSNumber else { return nil }
        self.init(code: number.uint32Value)
    }

    static let good = OPCUAStatusCode(code: 0)
    static let badServerNotConnected = OPCUAStatusCode(code: 0x800D0000)
    static let badNodeIdUnknown = OPCUAStatusCode(code: 0x80340000)
    static let badTimeout = OPCUAStatusCode(code: 0x800A0000)
}

// Reference Description

struct OPCUAReferenceDescription: Identifiable, Sendable {
    let id = UUID()
    let referenceTypeId: OPCUANodeId
    let isForward: Bool
    let nodeId: OPCUANodeId
    let browseName: String
    let displayName: String
    let nodeClass: OPCUANodeClass
    let typeDefinition: OPCUANodeId?

    init(from objc: OPCReferenceDescription) {
        self.referenceTypeId = OPCUANodeId(from: objc.referenceTypeId)
        self.isForward = objc.isForward
        self.nodeId = OPCUANodeId(from: objc.nodeId)
        self.browseName = objc.browseName.toString()
        self.displayName = objc.displayName.text
        self.nodeClass = OPCUANodeClass(rawValue: UInt32(objc.nodeClass.rawValue)) ?? .unspecified
        if let typeDef = objc.typeDefinition {
            self.typeDefinition = OPCUANodeId(from: typeDef)
        } else {
            self.typeDefinition = nil
        }
    }
}

// Node Information

struct OPCUANodeInfo: Identifiable, Sendable {
    let id: String
    let nodeId: OPCUANodeId
    let nodeClass: OPCUANodeClass
    let browseName: String
    let displayName: String
    let description: String
    let writeMask: UInt32
    let userWriteMask: UInt32

    // Variable attributes
    let value: OPCUADataValue?
    let dataType: OPCUANodeId?
    let accessLevel: UInt8
    let userAccessLevel: UInt8
    let isReadable: Bool
    let isWritable: Bool
    let minimumSamplingInterval: Double
    let historizing: Bool

    // Method attributes
    let executable: Bool
    let userExecutable: Bool

    // Type attributes
    let isAbstract: Bool

    // Variable shape (read from the server, not inferred from the value)
    let valueRank: Int32
    let arrayDimensions: [UInt32]

    // ReferenceType / Object / View attributes (nil = not reported)
    let symmetric: Bool?
    let inverseName: String?
    let eventNotifier: UInt8?
    let containsNoLoops: Bool?

    /// UserAccessLevel was reported; isReadable/isWritable then apply to the
    /// logged-in user (AccessLevel AND UserAccessLevel).
    let hasUserAccessLevel: Bool
    /// AccessLevel alone allows writing (for some user, maybe not this one).
    let isWritableByServer: Bool
    /// Attribute ids the server reported Good; the non-optional fields above
    /// hold 0/false for attributes missing here (show "—" for those).
    let reportedAttributes: Set<UInt32>

    init(from objc: OPCNodeInfo) {
        self.id = objc.nodeId.toString()
        self.nodeId = OPCUANodeId(from: objc.nodeId)
        self.nodeClass = OPCUANodeClass(rawValue: UInt32(objc.nodeClass.rawValue)) ?? .unspecified
        self.browseName = objc.browseName.toString()
        self.displayName = objc.displayName.text
        self.description = objc.nodeDescription?.text ?? ""
        self.writeMask = objc.writeMask?.uint32Value ?? 0
        self.userWriteMask = objc.userWriteMask?.uint32Value ?? 0

        if let value = objc.value {
            self.value = OPCUADataValue(from: value)
        } else {
            self.value = nil
        }

        if let dataType = objc.dataType {
            self.dataType = OPCUANodeId(from: dataType)
        } else {
            self.dataType = nil
        }

        self.accessLevel = objc.accessLevel?.uint8Value ?? 0
        self.userAccessLevel = objc.userAccessLevel?.uint8Value ?? 0
        self.isReadable = objc.isReadable()
        self.isWritable = objc.isWritable()
        self.hasUserAccessLevel = objc.hasUserAccessLevel()
        self.isWritableByServer = objc.isWritableByAccessLevel()
        self.minimumSamplingInterval = objc.minimumSamplingInterval?.doubleValue ?? 0
        self.historizing = objc.historizing?.boolValue ?? false

        self.executable = objc.executable?.boolValue ?? false
        self.userExecutable = objc.userExecutable?.boolValue ?? false

        self.isAbstract = objc.isAbstract?.boolValue ?? false

        self.valueRank = objc.valueRank?.int32Value ?? -1
        self.arrayDimensions = (objc.arrayDimensions ?? []).map { $0.uint32Value }

        self.symmetric = objc.symmetric?.boolValue
        self.inverseName = objc.inverseName?.text
        self.eventNotifier = objc.eventNotifier?.uint8Value
        self.containsNoLoops = objc.containsNoLoops?.boolValue

        let optional: [(UInt32, NSNumber?)] = [
            (6, objc.writeMask), (7, objc.userWriteMask), (8, objc.isAbstract), (9, objc.symmetric),
            (11, objc.containsNoLoops), (12, objc.eventNotifier), (15, objc.valueRank),
            (17, objc.accessLevel), (18, objc.userAccessLevel), (19, objc.minimumSamplingInterval),
            (20, objc.historizing), (21, objc.executable), (22, objc.userExecutable)
        ]
        var reported: Set<UInt32> = [1, 2, 3, 4]
        for (attribute, value) in optional where value != nil { reported.insert(attribute) }
        if objc.nodeDescription != nil { reported.insert(5) }
        if objc.inverseName != nil { reported.insert(10) }
        if objc.value != nil { reported.insert(13) }
        if objc.dataType != nil { reported.insert(14) }
        if objc.arrayDimensions != nil { reported.insert(16) }
        self.reportedAttributes = reported
    }

    var dataTypeString: String {
        guard let dataType = dataType else { return "Unknown" }
        return OPCUADataTypeRegistry.typeName(for: dataType) ?? dataType.toString()
    }
}

// Method Argument

struct OPCUAArgument: Identifiable, Sendable {
    let id = UUID()
    let name: String
    let dataType: OPCUANodeId
    let valueRank: Int32
    let description: String

    init(from objc: OPCArgument) {
        self.name = objc.name
        self.dataType = OPCUANodeId(from: objc.dataType)
        self.valueRank = objc.valueRank
        self.description = objc.argumentDescription?.text ?? ""
    }
}

// Method Info

struct OPCUAMethodInfo: Identifiable, Sendable {
    let id: String
    let methodId: OPCUANodeId
    let objectId: OPCUANodeId
    let displayName: String
    let inputArguments: [OPCUAArgument]
    let outputArguments: [OPCUAArgument]
    let executable: Bool
    let userExecutable: Bool

    init(from objc: OPCMethodInfo) {
        self.id = objc.methodId.toString()
        self.methodId = OPCUANodeId(from: objc.methodId)
        self.objectId = OPCUANodeId(from: objc.objectId)
        self.displayName = objc.displayName
        self.inputArguments = objc.inputArguments.map { OPCUAArgument(from: $0) }
        self.outputArguments = objc.outputArguments.map { OPCUAArgument(from: $0) }
        self.executable = objc.executable
        self.userExecutable = objc.userExecutable
    }
}

// Endpoint Description

struct OPCUAEndpoint: Identifiable, Hashable, Sendable {
    let id = UUID()
    let endpointUrl: String
    let securityMode: SecurityMode
    let securityPolicyUri: String
    let securityLevel: UInt8
    let supportsAnonymous: Bool
    let supportsUserPassword: Bool
    let supportsCertificate: Bool
    /// The server's DER-encoded application instance certificate (for encrypted
    /// endpoints), used by the trust-on-first-use flow. nil for None endpoints.
    let serverCertificate: Data?
    /// ApplicationUri of the server (EndpointDescription.server); its
    /// certificate must carry the same URI. nil when the server sent none.
    let serverApplicationUri: String?

    enum SecurityMode: Int, CaseIterable {
        case invalid = 0
        case none = 1
        case sign = 2
        case signAndEncrypt = 3

        /// Localized, user-facing name. Do not persist; use `persistedName`.
        var displayName: String {
            switch self {
            case .invalid: return String(localized: "Invalid")
            case .none: return String(localized: "None")
            case .sign: return String(localized: "Sign")
            case .signAndEncrypt: return String(localized: "Sign & Encrypt")
            }
        }

        /// Stable, non-localized name for persistence and logs (matches the
        /// values already stored in connection_history.security_mode).
        var persistedName: String {
            switch self {
            case .invalid: return "Invalid"
            case .none: return "None"
            case .sign: return "Sign"
            case .signAndEncrypt: return "Sign & Encrypt"
            }
        }

        var iconName: String {
            switch self {
            case .invalid: return "xmark.circle"
            case .none: return "lock.open"
            case .sign: return "checkmark.shield"
            case .signAndEncrypt: return "lock.shield"
            }
        }
    }

    init(from objc: OPCEndpointDescription) {
        self.endpointUrl = objc.endpointUrl
        self.securityMode = SecurityMode(rawValue: Int(objc.securityMode.rawValue)) ?? .none
        self.securityPolicyUri = objc.securityPolicyUri ?? ""
        self.securityLevel = objc.securityLevel
        self.supportsAnonymous = objc.supportsAnonymous()
        self.supportsUserPassword = objc.supportsUserPassword()
        self.supportsCertificate = objc.supportsCertificate()
        self.serverCertificate = objc.serverCertificate
        self.serverApplicationUri = objc.serverApplicationUri
    }

    var securityPolicyName: String {
        if securityPolicyUri.contains("Basic256Sha256") { return "Basic256Sha256" }
        if securityPolicyUri.contains("Basic256") { return "Basic256" }
        if securityPolicyUri.contains("Basic128Rsa15") { return "Basic128Rsa15" }
        if securityPolicyUri.contains("Aes256") { return "Aes256-Sha256-RsaPss" }
        if securityPolicyUri.contains("Aes128") { return "Aes128-Sha256-RsaOaep" }
        if securityPolicyUri.contains("None") { return "None" }
        return securityPolicyUri.components(separatedBy: "#").last ?? "Unknown"
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(endpointUrl)
        hasher.combine(securityMode)
        hasher.combine(securityPolicyUri)
    }

    static func == (lhs: OPCUAEndpoint, rhs: OPCUAEndpoint) -> Bool {
        lhs.endpointUrl == rhs.endpointUrl &&
        lhs.securityMode == rhs.securityMode &&
        lhs.securityPolicyUri == rhs.securityPolicyUri
    }
}

// Server Info

struct OPCUAServerInfo {
    let applicationName: String
    let applicationUri: String
    let productUri: String
    let endpoints: [OPCUAEndpoint]
    let namespaceArray: [String]

    init(from objc: OPCServerInfo) {
        self.applicationName = objc.application.applicationName.text
        self.applicationUri = objc.application.applicationUri
        self.productUri = objc.application.productUri ?? ""
        self.endpoints = objc.endpoints.map { OPCUAEndpoint(from: $0) }
        self.namespaceArray = objc.namespaceArray
    }
}

// Subscription

struct OPCUASubscription: Identifiable, Sendable {
    let id: UInt32
    var publishingInterval: Double
    var lifetimeCount: UInt32
    var maxKeepAliveCount: UInt32
    var maxNotificationsPerPublish: UInt32
    var priority: UInt8
    var isEnabled: Bool
    var monitoredItems: [OPCUAMonitoredItem]
    /// What the server granted (nil until known). The requested values above
    /// are what a re-created subscription asks for again.
    var revisedPublishingInterval: Double?
    var revisedLifetimeCount: UInt32?
    var revisedMaxKeepAliveCount: UInt32?
    /// Set when the server dropped this subscription while the session lived
    /// on (lifetime expired, BadSubscriptionIdInvalid) and re-creating it
    /// failed: its items deliver nothing more. nil = live.
    var lostReason: String?

    init(id: UInt32, publishingInterval: Double = 500,
         lifetimeCount: UInt32 = 10000, maxKeepAliveCount: UInt32 = 10,
         maxNotificationsPerPublish: UInt32 = 0, priority: UInt8 = 0,
         isEnabled: Bool = true) {
        self.id = id
        self.publishingInterval = publishingInterval
        self.lifetimeCount = lifetimeCount
        self.maxKeepAliveCount = maxKeepAliveCount
        self.maxNotificationsPerPublish = maxNotificationsPerPublish
        self.priority = priority
        self.isEnabled = isEnabled
        self.monitoredItems = []
    }
}

// DataChange Filter (UA Part 4 §7.17.2)

/// Trigger semantics for a DataChangeFilter. Determines which value changes
/// the server reports as a notification.
nonisolated enum OPCUADataChangeTrigger: Int, CaseIterable, Identifiable, Codable, Sendable {
    case status = 0
    case statusValue = 1
    case statusValueTimestamp = 2

    var id: Int { rawValue }
    var displayName: String {
        switch self {
        case .status:
            return String(localized: "Status only")
        case .statusValue:
            return String(localized: "Status + Value")
        case .statusValueTimestamp:
            return String(localized: "Status + Value + Timestamp")
        }
    }
}

/// Deadband filtering modes per UA Part 4. Absolute deadband uses
/// `deadbandValue` directly; Percent uses it against the variable's EURange.
nonisolated enum OPCUADeadbandType: Int, CaseIterable, Identifiable, Codable, Sendable {
    case none = 0
    case absolute = 1
    case percent = 2

    var id: Int { rawValue }
    var displayName: String {
        switch self {
        case .none:     return String(localized: "None")
        case .absolute: return String(localized: "Absolute")
        case .percent:  return String(localized: "Percent")
        }
    }
}

/// DataChangeFilter of a monitored item. The service passes it as
/// `OPCMonitoringParameters.filter`; the C++ layer sends it as
/// `UA_DataChangeFilter` in CreateMonitoredItems and ModifyMonitoredItems.
nonisolated struct OPCUADataChangeFilter: Equatable, Codable, Sendable {
    var trigger: OPCUADataChangeTrigger = .statusValue
    var deadbandType: OPCUADeadbandType = .none
    var deadbandValue: Double = 0

    static let `default` = OPCUADataChangeFilter()
}

// Monitored Item

struct OPCUAMonitoredItem: Identifiable, Sendable {
    /// Unique across subscriptions; MonitoredItemIds alone repeat per subscription.
    nonisolated struct Key: Hashable, Sendable {
        let subscriptionId: UInt32
        let monitoredItemId: UInt32
    }

    /// Server-assigned MonitoredItemId (unique only within its subscription).
    let monitoredItemId: UInt32
    let subscriptionId: UInt32
    nonisolated var id: Key { Key(subscriptionId: subscriptionId, monitoredItemId: monitoredItemId) }
    let nodeId: OPCUANodeId
    let displayName: String
    /// What the server granted (revised values).
    var samplingInterval: Double
    var queueSize: UInt32
    var discardOldest: Bool
    var lastValue: OPCUADataValue?
    var lastUpdateTime: Date?
    /// Mirrors the server: set by create and SetMonitoringMode.
    var monitoringMode: OPCMonitoringMode
    var dataChangeFilter: OPCUADataChangeFilter

    /// False only for Disabled; Sampling still samples (without reporting).
    var isEnabled: Bool { monitoringMode != .disabled }
    /// True while values are delivered.
    var isReporting: Bool { monitoringMode == .reporting }

    init(id: UInt32, subscriptionId: UInt32 = 0, nodeId: OPCUANodeId, displayName: String,
         samplingInterval: Double = 250, queueSize: UInt32 = 1, discardOldest: Bool = true,
         monitoringMode: OPCMonitoringMode = .reporting,
         dataChangeFilter: OPCUADataChangeFilter = .default) {
        self.monitoredItemId = id
        self.subscriptionId = subscriptionId
        self.nodeId = nodeId
        self.displayName = displayName
        self.samplingInterval = samplingInterval
        self.queueSize = queueSize
        self.discardOldest = discardOldest
        self.monitoringMode = monitoringMode
        self.dataChangeFilter = dataChangeFilter
    }
}

// Data Change Notification

struct OPCUADataChange: Identifiable, Sendable {
    let id = UUID()
    let nodeId: OPCUANodeId
    let displayName: String
    let value: OPCUADataValue
    let timestamp: Date
    /// The monitored item that delivered the value (one node can be monitored
    /// in several subscriptions). nil for changes not tied to a live item.
    /// Follows the item's new ids after a restore (`monitoredItemRemap`).
    let itemKey: OPCUAMonitoredItem.Key?

    init(from objc: OPCDataChangeNotification, displayName: String = "", itemKey: OPCUAMonitoredItem.Key? = nil) {
        self.nodeId = OPCUANodeId(from: objc.nodeId)
        self.displayName = displayName.isEmpty ? objc.nodeId.toString() : displayName
        self.value = OPCUADataValue(from: objc.value)
        self.timestamp = objc.timestamp
        self.itemKey = itemKey
    }

    init(nodeId: OPCUANodeId, displayName: String, value: OPCUADataValue, timestamp: Date,
         itemKey: OPCUAMonitoredItem.Key? = nil) {
        self.nodeId = nodeId
        self.displayName = displayName
        self.value = value
        self.timestamp = timestamp
        self.itemKey = itemKey
    }
}

/// A BrowseName (namespace index + name), e.g. one segment of a browse path.
nonisolated struct OPCUAQualifiedName: Hashable, Sendable, CustomStringConvertible {
    var namespaceIndex: UInt16
    var name: String

    init(namespaceIndex: UInt16 = 0, name: String) {
        self.namespaceIndex = namespaceIndex
        self.name = name
    }

    /// "2:Name", just "Name" in namespace 0.
    var description: String { namespaceIndex == 0 ? name : "\(namespaceIndex):\(name)" }

    func toObjC() -> OPCQualifiedName { OPCQualifiedName(namespace: namespaceIndex, name: name) }
}

// Event Notification

struct OPCUAEvent: Identifiable {
    let id = UUID()
    let sourceNode: OPCUANodeId
    let eventType: String
    let message: String
    let severity: UInt16
    let timestamp: Date
    /// False when the server sent no Time field (often history events):
    /// `timestamp` is then only when it was received or read.
    var hasTimestamp: Bool = true
    let fields: [String: OPCUAVariant]
    /// A&C: set for acknowledgeable conditions so the UI can Acknowledge/Confirm.
    let conditionId: OPCUANodeId?
    let eventId: Data?

    /// True when this event carries a condition identity that can be acknowledged.
    var isAcknowledgeable: Bool {
        conditionId != nil && (eventId?.isEmpty == false)
    }

    init(sourceNode: OPCUANodeId, eventType: String, message: String = "", severity: UInt16 = 0,
         timestamp: Date = .now, hasTimestamp: Bool = true, fields: [String: OPCUAVariant] = [:],
         conditionId: OPCUANodeId? = nil, eventId: Data? = nil) {
        self.sourceNode = sourceNode
        self.eventType = eventType
        self.message = message
        self.severity = severity
        self.timestamp = timestamp
        self.hasTimestamp = hasTimestamp
        self.fields = fields
        self.conditionId = conditionId
        self.eventId = eventId
    }

    init(from objc: OPCEventNotification) {
        self.sourceNode = OPCUANodeId(from: objc.sourceNode)
        self.eventType = objc.eventType
        self.message = objc.message
        self.severity = objc.severity
        self.timestamp = objc.timestamp
        self.hasTimestamp = objc.hasTimestamp

        var fields: [String: OPCUAVariant] = [:]
        for (key, value) in objc.eventFields {
            fields[key] = OPCUAVariant(from: value)
        }
        self.fields = fields
        self.conditionId = objc.conditionId.map { OPCUANodeId(from: $0) }
        self.eventId = objc.eventId
    }

    var severityLevel: SeverityLevel {
        switch severity {
        case 0..<200: return .low
        case 200..<400: return .medium
        case 400..<600: return .mediumHigh
        case 600..<800: return .high
        default: return .critical
        }
    }

    enum SeverityLevel: String, CaseIterable {
        case low = "Low"
        case medium = "Medium"
        case mediumHigh = "Medium-High"
        case high = "High"
        case critical = "Critical"

        var color: String {
            switch self {
            case .low: return "green"
            case .medium: return "blue"
            case .mediumHigh: return "yellow"
            case .high: return "orange"
            case .critical: return "red"
            }
        }

        /// Localized, human-readable severity label for display in the UI.
        var label: LocalizedStringKey {
            switch self {
            case .low:        return "Low"
            case .medium:     return "Medium"
            case .mediumHigh: return "Medium-High"
            case .high:       return "High"
            case .critical:   return "Critical"
            }
        }
    }
}

// Connection State

enum OPCUAConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case error(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var displayName: String {
        switch self {
        case .disconnected: return String(localized: "Disconnected")
        case .connecting: return String(localized: "Connecting…")
        case .connected: return String(localized: "Connected")
        case .error(let msg): return String(localized: "Error: \(msg)")
        }
    }

    var iconName: String {
        switch self {
        case .disconnected: return "wifi.slash"
        case .connecting: return "wifi.exclamationmark"
        case .connected: return "wifi"
        case .error: return "exclamationmark.triangle"
        }
    }
}

// Client Configuration

struct OPCUAClientConfiguration {
    var applicationName: String = "iOPCPlayer"
    var applicationUri: String = CertificateTrustStore.clientApplicationUri

    var connectTimeout: UInt32 = 5000
    var requestTimeout: UInt32 = 10000
    var sessionTimeout: UInt32 = 1200000

    // SECURITY: Default to SignAndEncrypt for secure connections
    // Using .none is only recommended for development/testing environments
    var securityMode: OPCUAEndpoint.SecurityMode = .signAndEncrypt
    var securityPolicy: String = "http://opcfoundation.org/UA/SecurityPolicy#Basic256Sha256"

    var authType: AuthenticationType = .anonymous
    var username: String = ""
    var password: String = ""
    var certificatePath: String = ""
    var privateKeyPath: String = ""
    /// DER paths of trusted server certificates (trust-on-first-use). Passed to
    /// open62541 as the trust list so the server certificate is validated.
    var trustListPaths: [String] = []

    enum AuthenticationType: Int, CaseIterable {
        case anonymous = 0
        case userPassword = 1
        case certificate = 2

        var displayName: String {
            switch self {
            case .anonymous: return String(localized: "Anonymous")
            case .userPassword: return String(localized: "Username/Password")
            case .certificate: return String(localized: "Certificate")
            }
        }
    }

    func toObjC() -> OPCClientConfig {
        // applicationName/-Uri are not forwarded: the client always announces
        // OPCUAClientApplicationUri, which the instance certificate carries.
        let config = OPCClientConfig.default()
        config.connectTimeout = connectTimeout
        config.requestTimeout = requestTimeout
        config.sessionTimeout = sessionTimeout
        config.securityMode = OPCMessageSecurityMode(rawValue: securityMode.rawValue) ?? .none
        config.securityPolicy = securityPolicy
        config.authType = OPCUserTokenType(rawValue: authType.rawValue) ?? .anonymous
        config.username = username
        config.password = password
        config.certificatePath = certificatePath
        config.privateKeyPath = privateKeyPath
        if !trustListPaths.isEmpty {
            config.trustListPaths = trustListPaths
        }
        return config
    }
}

// Browse Tree Node

@MainActor
@Observable
final class BrowseTreeNode: Identifiable {
    let id = UUID()
    let nodeId: OPCUANodeId
    let browseName: String
    let displayName: String
    let nodeClass: OPCUANodeClass
    let typeDefinition: OPCUANodeId?

    var children: [BrowseTreeNode] = []
    var isExpanded: Bool = false
    var isLoading: Bool = false
    var isLoaded: Bool = false

    // `parent` must not be tracked by Observation (it would create a
    // reference cycle in the dependency graph and is only used for path walks).
    @ObservationIgnored weak var parent: BrowseTreeNode?

    init(nodeId: OPCUANodeId, browseName: String, displayName: String,
         nodeClass: OPCUANodeClass, typeDefinition: OPCUANodeId? = nil) {
        self.nodeId = nodeId
        self.browseName = browseName
        self.displayName = displayName
        self.nodeClass = nodeClass
        self.typeDefinition = typeDefinition
    }

    convenience init(from reference: OPCUAReferenceDescription) {
        self.init(
            nodeId: reference.nodeId,
            browseName: reference.browseName,
            displayName: reference.displayName,
            nodeClass: reference.nodeClass,
            typeDefinition: reference.typeDefinition
        )
    }

    var path: [BrowseTreeNode] {
        var path: [BrowseTreeNode] = []
        var current: BrowseTreeNode? = self
        while let node = current {
            path.insert(node, at: 0)
            current = node.parent
        }
        return path
    }
}

// Favorite Node

struct FavoriteNode: Identifiable, Codable, Sendable {
    let id: UUID
    let nodeId: OPCUANodeId
    let displayName: String
    let nodeClass: OPCUANodeClass
    let path: String
    let addedDate: Date

    init(nodeId: OPCUANodeId, displayName: String, nodeClass: OPCUANodeClass, path: String) {
        self.id = UUID()
        self.nodeId = nodeId
        self.displayName = displayName
        self.nodeClass = nodeClass
        self.path = path
        self.addedDate = Date()
    }

    enum CodingKeys: String, CodingKey {
        case id, nodeId, displayName, nodeClass, path, addedDate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Tolerate legacy JSON without an id: mint one (persisted on next save).
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        nodeId = try container.decode(OPCUANodeId.self, forKey: .nodeId)
        displayName = try container.decode(String.self, forKey: .displayName)
        let classRaw = try container.decode(UInt32.self, forKey: .nodeClass)
        nodeClass = OPCUANodeClass(rawValue: classRaw) ?? .unspecified
        path = try container.decode(String.self, forKey: .path)
        addedDate = try container.decodeIfPresent(Date.self, forKey: .addedDate) ?? Date()
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(nodeId, forKey: .nodeId)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(nodeClass.rawValue, forKey: .nodeClass)
        try container.encode(path, forKey: .path)
        try container.encode(addedDate, forKey: .addedDate)
    }
}

// Node Reference (for detailed reference browsing)

struct NodeReference: Identifiable, Sendable {
    let id = UUID()
    let referenceTypeId: OPCUANodeId
    let referenceTypeName: String
    let isForward: Bool
    let targetNodeId: OPCUANodeId
    let targetBrowseName: String
    let targetDisplayName: String
    let targetNodeClass: OPCUANodeClass

    init(from ref: OPCUAReferenceDescription) {
        self.referenceTypeId = ref.referenceTypeId
        self.referenceTypeName = Self.getReferenceTypeName(ref.referenceTypeId)
        self.isForward = ref.isForward
        self.targetNodeId = ref.nodeId
        self.targetBrowseName = ref.browseName
        self.targetDisplayName = ref.displayName
        self.targetNodeClass = ref.nodeClass
    }

    static func getReferenceTypeName(_ nodeId: OPCUANodeId) -> String {
        guard nodeId.namespaceIndex == 0, let id = UInt32(nodeId.identifier) else {
            return nodeId.toString()
        }
        switch id {
        case 31: return "References"
        case 32: return "NonHierarchicalReferences"
        case 33: return "HierarchicalReferences"
        case 34: return "HasChild"
        case 35: return "Organizes"
        case 36: return "HasEventSource"
        case 37: return "HasModellingRule"
        case 38: return "HasEncoding"
        case 39: return "HasDescription"
        case 40: return "HasTypeDefinition"
        case 41: return "GeneratesEvent"
        case 44: return "Aggregates"
        case 45: return "HasSubtype"
        case 46: return "HasProperty"
        case 47: return "HasComponent"
        case 48: return "HasNotifier"
        case 49: return "HasOrderedComponent"
        case 51: return "FromState"
        case 52: return "ToState"
        case 53: return "HasCause"
        case 54: return "HasEffect"
        case 56: return "HasHistoricalConfiguration"
        // IDs verified against deps/ua-nodeset/Schema/NodeIds.csv (UA 1.05.02).
        case 117: return "HasSubStateMachine"
        case 129: return "HasArgumentDescription"
        case 131: return "HasOptionalInputArgumentDescription"
        case 3065: return "AlwaysGeneratesEvent"
        case 9004: return "HasTrueSubState"
        case 9005: return "HasFalseSubState"
        case 9006: return "HasCondition"
        case 17603: return "HasInterface"
        case 17604: return "HasAddIn"
        default: return "Reference(\(id))"
        }
    }

    var directionIcon: String {
        isForward ? "arrow.right.circle" : "arrow.left.circle"
    }

    var directionColor: String {
        isForward ? "green" : "orange"
    }
}

// Server Capabilities (OPC UA 1.05)

struct ServerCapabilities {
    var maxBrowseContinuationPoints: UInt16 = 0
    var maxHistoryContinuationPoints: UInt16 = 0
    var maxQueryContinuationPoints: UInt16 = 0
    var maxArrayLength: UInt32 = 0
    var maxStringLength: UInt32 = 0
    var maxByteStringLength: UInt32 = 0
    var operationLimits: OperationLimits = OperationLimits()
    /// False when the server has no OperationLimits object (limits unknown).
    var operationLimitsReported = false

    var serverProfiles: [String] = []
    var localeIdArray: [String] = []
    var minSupportedSampleRate: Double = 0

    // OPC UA 1.05 features
    var supportsEvents: Bool = false
    var supportsHistorizing: Bool = false
    var supportsAudit: Bool = false
    var supportsAlarms: Bool = false
    var supportsPubSub: Bool = false
    var supportsRoleBasedSecurity: Bool = false

    struct OperationLimits {
        var maxNodesPerRead: UInt32 = 0
        var maxNodesPerWrite: UInt32 = 0
        var maxNodesPerBrowse: UInt32 = 0
        var maxNodesPerMethodCall: UInt32 = 0
        var maxNodesPerRegisterNodes: UInt32 = 0
        var maxNodesPerTranslateBrowsePaths: UInt32 = 0
        var maxNodesPerNodeManagement: UInt32 = 0
        var maxMonitoredItemsPerCall: UInt32 = 0
        var maxNodesPerHistoryReadData: UInt32 = 0
        var maxNodesPerHistoryReadEvents: UInt32 = 0
        var maxNodesPerHistoryUpdateData: UInt32 = 0
        var maxNodesPerHistoryUpdateEvents: UInt32 = 0
    }
}
