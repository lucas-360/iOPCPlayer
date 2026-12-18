//
//  OPCUADataTypeRegistry.swift
//  OPC_player
//
//  Consolidated OPC UA data type mappings used across the app
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import os

enum OPCUADataTypeRegistry {

    nonisolated private static let logger = Logger(subsystem: "com.LucasAapps.iOPCPlayer", category: "datatype")

    // Display Name (ns=0 numeric ID -> human-readable name)

    static func typeName(for numericId: UInt32) -> String {
        switch numericId {
        case 1: return "Boolean"
        case 2: return "SByte"
        case 3: return "Byte"
        case 4: return "Int16"
        case 5: return "UInt16"
        case 6: return "Int32"
        case 7: return "UInt32"
        case 8: return "Int64"
        case 9: return "UInt64"
        case 10: return "Float"
        case 11: return "Double"
        case 12: return "String"
        case 13: return "DateTime"
        case 14: return "Guid"
        case 15: return "ByteString"
        case 16: return "XmlElement"
        case 17: return "NodeId"
        case 18: return "ExpandedNodeId"
        case 19: return "StatusCode"
        case 20: return "QualifiedName"
        case 21: return "LocalizedText"
        case 22: return "ExtensionObject"
        case 23: return "DataValue"
        case 24: return "Variant"
        default: return standardDataTypeNames[numericId] ?? "Unknown(\(numericId))"
        }
    }

    /// Resolve a display name for a data type NodeId (ns=0 only)
    static func typeName(for nodeId: OPCUANodeId) -> String? {
        guard nodeId.namespaceIndex == 0, let numId = UInt32(nodeId.identifier) else { return nil }
        return typeName(for: numId)
    }

    // Variant Creation (string -> OPCUAVariant)

    /// Builtin type (1...21) a DataType is written as; nil when it has no
    /// simple text form (structures, abstract types, unresolved custom types).
    static func inputBuiltinType(for dataType: OPCUANodeId?) -> UInt8? {
        guard let dataType else { return nil }
        if dataType.namespaceIndex == 0, let id = UInt32(dataType.identifier), (1...21).contains(id) {
            return UInt8(id)
        }
        // Simple subtypes (Duration, custom aliases of Double, OptionSets, …).
        guard let builtin = CustomTypeRegistry.shared.builtinType(for: dataType.toString()),
              (1...21).contains(builtin.rawValue) else { return nil }
        return UInt8(builtin.rawValue)
    }

    /// Strict parse of user input: errors for text that doesn't fit the type
    /// (never a silent 0 or "now"). Types without a text form stay String.
    static func parseVariant(from string: String, dataType: OPCUANodeId?) throws(ValueInputError) -> OPCUAVariant {
        guard let type = inputBuiltinType(for: dataType) else { return OPCUAVariant(value: string, type: .string) }
        let value = try OPCUAValueParser.parse(string, builtinType: type)
        if type != 18 { try rejectExpandedNodeIds([value]) }
        return OPCUAVariant(typedValue: value, type: OPCUABuiltinType(rawValue: Int(type)) ?? .string)
    }

    /// 1-D array from a list ("1; 2; 3", one per line, or "1, 2, 3"); every
    /// element is checked and "" is an empty array.
    static func parseArrayVariant(from string: String, dataType: OPCUANodeId?) throws(ValueInputError) -> OPCUAVariant {
        let type = inputBuiltinType(for: dataType) ?? 12
        let values = try OPCUAValueParser.parseArray(string, builtinType: type)
        if type != 18 { try rejectExpandedNodeIds(values) }
        return OPCUAVariant(typedValue: .array(values), type: OPCUABuiltinType(rawValue: Int(type)) ?? .string,
                            isArray: true)
    }

    /// A NodeId-typed value would lose "nsu="/"svr=" and silently target
    /// another node; such values are refused (ExpandedNodeId targets keep them).
    private static func rejectExpandedNodeIds(_ values: [VariantValue]) throws(ValueInputError) {
        if let expanded = values.first(where: { $0.variantTypeCode == 18 }) {
            throw .unsupportedExpandedNodeId(expanded.plainText)
        }
    }

    /// Text input must keep the length of the array it replaces: a list
    /// whose separators got lost would otherwise overwrite a large array
    /// with a single element. An empty or unknown current value takes any length.
    static func checkElementCount(of parsed: OPCUAVariant, replacing current: VariantValue?) throws(ValueInputError) {
        guard case .array(let new) = parsed.typedValue, case .array(let old)? = current,
              !old.isEmpty, new.count != old.count else { return }
        throw .elementCount(got: new.count, expected: old.count)
    }

    /// Message for invalid input (shown inline, Write disabled); nil if valid.
    /// With `current`, array input must also keep its element count.
    static func validationMessage(for string: String, dataType: OPCUANodeId?, isArray: Bool,
                                  current: VariantValue? = nil) -> String? {
        do {
            if isArray {
                let parsed = try parseArrayVariant(from: string, dataType: dataType)
                try checkElementCount(of: parsed, replacing: current)
            } else {
                _ = try parseVariant(from: string, dataType: dataType)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Lenient form for initial values: "" gives the type's default (0,
    /// false, now) as `addRemoteNode` needs. Text that doesn't parse is sent
    /// as String so the server rejects it (BadTypeMismatch) instead of a 0
    /// being written. User input should go through `parseVariant`.
    static func createVariant(from string: String, dataType: OPCUANodeId?) -> OPCUAVariant {
        guard let type = inputBuiltinType(for: dataType) else { return OPCUAVariant(value: string, type: .string) }
        let builtin = OPCUABuiltinType(rawValue: Int(type)) ?? .string
        if string.trimmingCharacters(in: .whitespaces).isEmpty, type != 12, type != 16, type != 20, type != 21 {
            return OPCUAVariant(typedValue: CustomTypeRegistry.defaultBuiltin(type), type: builtin)
        }
        do {
            let value = try OPCUAValueParser.parse(string, builtinType: type)
            if type != 18 { try rejectExpandedNodeIds([value]) }
            return OPCUAVariant(typedValue: value, type: builtin)
        } catch {
            logger.warning("Value \"\(string, privacy: .public)\" is not a valid \(builtin.displayName, privacy: .public); sent as text")
            return OPCUAVariant(value: string, type: .string)
        }
    }

    /// Lenient array form (see `createVariant`); elements that don't parse
    /// make the whole value text so the server rejects it.
    static func createArrayVariant(from string: String, dataType: OPCUANodeId?) -> OPCUAVariant {
        if let variant = try? parseArrayVariant(from: string, dataType: dataType) { return variant }
        logger.warning("Array input \"\(string, privacy: .public)\" doesn't parse; sent as text")
        return OPCUAVariant(value: string, type: .string)
    }

    // UAX Type Name (for NodeSet XML export)

    static func uaxTypeName(_ dataType: String) -> String {
        uaxTypeMap[dataType] ?? dataType
    }

    // Node ID Resolution (name/alias -> "i=N")

    static func resolveToNodeId(_ dataType: String, aliases: [EditableAlias]) -> String {
        if dataType.hasPrefix("i=") || dataType.hasPrefix("ns=") {
            return dataType
        }
        for alias in aliases where alias.name == dataType {
            return alias.nodeId
        }
        return nameToNodeIdMap[dataType] ?? dataType
    }

    // Normalize (strip "i=" prefix, map to name)

    static func normalize(_ dataType: String) -> String {
        let stripped = dataType
            .replacingOccurrences(of: "i=", with: "")
            .trimmingCharacters(in: .whitespaces)
        return nodeIdToNameMap[stripped] ?? dataType
    }

    // C++ Type Mapping (for code generator)

    static func cppType(_ dataType: String) -> String {
        cppTypeMap[dataType] ?? "UA_Variant"
    }

    // UA_TYPES Constant (for code generator)

    static func uaTypesConstant(_ dataType: String) -> String {
        uaTypesConstantMap[dataType] ?? "UA_TYPES_VARIANT"
    }

    // Private Lookup Tables

    private static let uaxTypeMap: [String: String] = [
        "Boolean": "Boolean", "i=1": "Boolean",
        "SByte": "SByte", "i=2": "SByte",
        "Byte": "Byte", "i=3": "Byte",
        "Int16": "Int16", "i=4": "Int16",
        "UInt16": "UInt16", "i=5": "UInt16",
        "Int32": "Int32", "i=6": "Int32",
        "UInt32": "UInt32", "i=7": "UInt32",
        "Int64": "Int64", "i=8": "Int64",
        "UInt64": "UInt64", "i=9": "UInt64",
        "Float": "Float", "i=10": "Float",
        "Double": "Double", "i=11": "Double",
        "String": "String", "i=12": "String",
        "DateTime": "DateTime", "i=13": "DateTime",
        "Guid": "Guid", "i=14": "Guid",
        "ByteString": "ByteString", "i=15": "ByteString",
        "XmlElement": "XmlElement", "i=16": "XmlElement",
        "NodeId": "NodeId", "i=17": "NodeId",
        "ExpandedNodeId": "ExpandedNodeId", "i=18": "ExpandedNodeId",
        "StatusCode": "StatusCode", "i=19": "StatusCode",
        "QualifiedName": "QualifiedName", "i=20": "QualifiedName",
        "LocalizedText": "LocalizedText", "i=21": "LocalizedText",
        "ExtensionObject": "ExtensionObject", "i=22": "ExtensionObject",
        "DataValue": "DataValue", "i=23": "DataValue",
        "Variant": "Variant", "i=24": "Variant",
    ]

    /// Namespace-0 DataType NodeIds by BrowseName. Every id verified against
    /// Dependencies/open62541/deps/ua-nodeset/Schema/NodeIds.csv (UA 1.05.02).
    private static let standardDataTypes: [(name: String, id: UInt32)] = [
        // Builtin types
        ("Boolean", 1), ("SByte", 2), ("Byte", 3), ("Int16", 4), ("UInt16", 5),
        ("Int32", 6), ("UInt32", 7), ("Int64", 8), ("UInt64", 9), ("Float", 10),
        ("Double", 11), ("String", 12), ("DateTime", 13), ("Guid", 14),
        ("ByteString", 15), ("XmlElement", 16), ("NodeId", 17), ("ExpandedNodeId", 18),
        ("StatusCode", 19), ("QualifiedName", 20), ("LocalizedText", 21),
        ("Structure", 22), ("DataValue", 23), ("BaseDataType", 24), ("DiagnosticInfo", 25),
        // Abstract types
        ("Number", 26), ("Integer", 27), ("UInteger", 28), ("Enumeration", 29),
        // Common simple / derived types
        ("Image", 30), ("Decimal", 50), ("IntegerId", 288), ("Counter", 289),
        ("Duration", 290), ("NumericRange", 291), ("UtcTime", 294), ("LocaleId", 295),
        ("Argument", 296), ("Range", 884), ("EUInformation", 887),
        ("EnumValueType", 7594), ("TimeZoneDataType", 8912),
        ("NormalizedString", 12877), ("DecimalString", 12878), ("DurationString", 12879),
        ("TimeString", 12880), ("DateString", 12881), ("Index", 17588),
        ("VersionTime", 20998), ("UriString", 23751), ("SemanticVersionString", 24263),
    ]

    private static let standardDataTypeNames: [UInt32: String] =
        Dictionary(standardDataTypes.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })

    private static let nameToNodeIdMap: [String: String] = {
        var map: [String: String] = [:]
        for entry in standardDataTypes {
            map[entry.name] = "i=\(entry.id)"
        }
        // Builtin encoding names sharing the Structure / BaseDataType NodeIds.
        map["ExtensionObject"] = "i=22"
        map["Variant"] = "i=24"
        return map
    }()

    private static let nodeIdToNameMap: [String: String] = [
        "1": "Boolean", "2": "SByte", "3": "Byte",
        "4": "Int16", "5": "UInt16", "6": "Int32",
        "7": "UInt32", "8": "Int64", "9": "UInt64",
        "10": "Float", "11": "Double", "12": "String",
        "13": "DateTime", "14": "Guid", "15": "ByteString",
    ]

    private static let cppTypeMap: [String: String] = [
        "Boolean": "UA_Boolean", "i=1": "UA_Boolean",
        "SByte": "UA_SByte", "i=2": "UA_SByte",
        "Byte": "UA_Byte", "i=3": "UA_Byte",
        "Int16": "UA_Int16", "i=4": "UA_Int16",
        "UInt16": "UA_UInt16", "i=5": "UA_UInt16",
        "Int32": "UA_Int32", "i=6": "UA_Int32",
        "UInt32": "UA_UInt32", "i=7": "UA_UInt32",
        "Int64": "UA_Int64", "i=8": "UA_Int64",
        "UInt64": "UA_UInt64", "i=9": "UA_UInt64",
        "Float": "UA_Float", "i=10": "UA_Float",
        "Double": "UA_Double", "i=11": "UA_Double",
        "String": "UA_String", "i=12": "UA_String",
        "DateTime": "UA_DateTime", "i=13": "UA_DateTime",
        "Guid": "UA_Guid", "i=14": "UA_Guid",
        "ByteString": "UA_ByteString", "i=15": "UA_ByteString",
        "NodeId": "UA_NodeId", "i=17": "UA_NodeId",
        "StatusCode": "UA_StatusCode", "i=19": "UA_StatusCode",
        "QualifiedName": "UA_QualifiedName", "i=20": "UA_QualifiedName",
        "LocalizedText": "UA_LocalizedText", "i=21": "UA_LocalizedText",
    ]

    private static let uaTypesConstantMap: [String: String] = [
        "Boolean": "UA_TYPES_BOOLEAN", "i=1": "UA_TYPES_BOOLEAN",
        "SByte": "UA_TYPES_SBYTE", "i=2": "UA_TYPES_SBYTE",
        "Byte": "UA_TYPES_BYTE", "i=3": "UA_TYPES_BYTE",
        "Int16": "UA_TYPES_INT16", "i=4": "UA_TYPES_INT16",
        "UInt16": "UA_TYPES_UINT16", "i=5": "UA_TYPES_UINT16",
        "Int32": "UA_TYPES_INT32", "i=6": "UA_TYPES_INT32",
        "UInt32": "UA_TYPES_UINT32", "i=7": "UA_TYPES_UINT32",
        "Int64": "UA_TYPES_INT64", "i=8": "UA_TYPES_INT64",
        "UInt64": "UA_TYPES_UINT64", "i=9": "UA_TYPES_UINT64",
        "Float": "UA_TYPES_FLOAT", "i=10": "UA_TYPES_FLOAT",
        "Double": "UA_TYPES_DOUBLE", "i=11": "UA_TYPES_DOUBLE",
        "String": "UA_TYPES_STRING", "i=12": "UA_TYPES_STRING",
        "DateTime": "UA_TYPES_DATETIME", "i=13": "UA_TYPES_DATETIME",
        "Guid": "UA_TYPES_GUID", "i=14": "UA_TYPES_GUID",
        "ByteString": "UA_TYPES_BYTESTRING", "i=15": "UA_TYPES_BYTESTRING",
    ]
}
