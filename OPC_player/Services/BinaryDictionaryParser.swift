//
//  BinaryDictionaryParser.swift
//  OPC_player
//
//  Parses OPC UA 1.03 binary type dictionaries (Opc.Binary XML schema)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

/// Types declared in one DataTypeDictionary.
nonisolated struct BinaryDictionary: Sendable {
    struct Field: Sendable {
        let name: String
        let typeName: String
        let lengthField: String?
        let switchField: String?
        let switchValue: UInt32?
        let bitLength: Int
    }

    /// EnumeratedType attributes beyond the values.
    struct EnumInfo: Sendable {
        var lengthInBits = 32
        var isOptionSet = false
    }

    static let binarySchemaNamespace = "http://opcfoundation.org/BinarySchema/"
    static let uaNamespace = "http://opcfoundation.org/UA/"

    var structured: [String: [Field]] = [:]
    var enumerated: [String: [(value: Int64, name: String)]] = [:]
    var enumInfo: [String: EnumInfo] = [:]
    /// TargetNamespace of the dictionary ("" when missing).
    var targetNamespace = ""
    /// xmlns prefixes declared on the root ("tns" -> "urn:vendor").
    var prefixes: [String: String] = [:]
    /// opc:Import Namespace values.
    var imports: [String] = []

    static func parse(_ data: Data) -> BinaryDictionary? {
        let parser = XMLParser(data: data)
        let delegate = BinaryDictionaryParserDelegate()
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        guard parser.parse() else { return nil }
        return delegate.result
    }

    /// Parses on the concurrent executor; dictionaries can be several MB and
    /// must not block the MainActor.
    @concurrent
    static func parseInBackground(_ data: Data) async -> BinaryDictionary? {
        parse(data)
    }

    /// Strips the namespace prefix ("opc:Double" -> "Double").
    static func localName(_ typeName: String) -> String {
        typeName.split(separator: ":").last.map(String.init) ?? typeName
    }

    static func prefix(_ typeName: String) -> String? {
        guard let colon = typeName.firstIndex(of: ":") else { return nil }
        return String(typeName[..<colon])
    }

    /// Namespace URI a prefixed type name refers to; nil for an undeclared
    /// prefix (treated as this dictionary by the converter).
    func namespace(of typeName: String) -> String? {
        guard let prefix = Self.prefix(typeName) else { return targetNamespace }
        return prefixes[prefix]
    }

    /// Namespaces of other dictionaries that field types refer to.
    var foreignNamespaces: Set<String> {
        var result: Set<String> = []
        for fields in structured.values {
            for field in fields {
                guard let uri = namespace(of: field.typeName), uri != targetNamespace,
                      uri != Self.uaNamespace, uri != Self.binarySchemaNamespace else { continue }
                result.insert(uri)
            }
        }
        return result
    }

    /// Builtin type id for an Opc.Binary / UA type name, or nil.
    static func builtinId(for typeName: String) -> UInt8? {
        switch localName(typeName) {
        case "Boolean": return 1
        case "SByte", "Char": return 2
        case "Byte": return 3
        case "Int16": return 4
        case "UInt16": return 5
        case "Int32": return 6
        case "UInt32": return 7
        case "Int64": return 8
        case "UInt64": return 9
        case "Float": return 10
        case "Double": return 11
        case "String", "CharArray", "WideString", "WideCharArray": return 12
        case "DateTime": return 13
        case "Guid": return 14
        case "ByteString": return 15
        case "XmlElement": return 16
        case "NodeId": return 17
        case "ExpandedNodeId": return 18
        case "StatusCode": return 19
        case "QualifiedName": return 20
        case "LocalizedText": return 21
        case "ExtensionObject": return 22
        case "DataValue": return 23
        case "Variant": return 24
        case "DiagnosticInfo": return 25
        default: return nil
        }
    }
}

private nonisolated final class BinaryDictionaryParserDelegate: NSObject, XMLParserDelegate {
    var result = BinaryDictionary()
    private var currentStruct: String?
    private var currentFields: [BinaryDictionary.Field] = []
    private var currentEnum: String?
    private var currentValues: [(value: Int64, name: String)] = []

    private func local(_ element: String) -> String {
        element.split(separator: ":").last.map(String.init) ?? element
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String] = [:]) {
        switch local(elementName) {
        case "TypeDictionary":
            result.targetNamespace = attributes["TargetNamespace"] ?? ""
            // Without namespace processing, xmlns declarations are plain attributes.
            for (key, value) in attributes where key.hasPrefix("xmlns:") {
                result.prefixes[String(key.dropFirst(6))] = value
            }
        case "Import":
            if let namespace = attributes["Namespace"] { result.imports.append(namespace) }
        case "StructuredType":
            currentStruct = attributes["Name"]
            currentFields = []
        case "Field" where currentStruct != nil:
            guard let name = attributes["Name"] else { return }
            currentFields.append(BinaryDictionary.Field(
                name: name,
                typeName: attributes["TypeName"] ?? "opc:Byte",
                lengthField: attributes["LengthField"],
                switchField: attributes["SwitchField"],
                switchValue: attributes["SwitchValue"].flatMap { UInt32($0) },
                bitLength: attributes["Length"].flatMap { Int($0) } ?? 1))
        case "EnumeratedType":
            currentEnum = attributes["Name"]
            currentValues = []
            if let name = currentEnum {
                result.enumInfo[name] = BinaryDictionary.EnumInfo(
                    lengthInBits: attributes["LengthInBits"].flatMap { Int($0) } ?? 32,
                    isOptionSet: attributes["IsOptionSet"]?.lowercased() == "true")
            }
        case "EnumeratedValue" where currentEnum != nil:
            if let name = attributes["Name"], let value = attributes["Value"].flatMap({ Int64($0) }) {
                currentValues.append((value, name))
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        switch local(elementName) {
        case "StructuredType":
            if let name = currentStruct { result.structured[name] = currentFields }
            currentStruct = nil
        case "EnumeratedType":
            if let name = currentEnum { result.enumerated[name] = currentValues }
            currentEnum = nil
        default:
            break
        }
    }
}

// Conversion to definitions

/// Converts dictionary types to definitions without touching the server.
/// Nested types get synthetic ids ("dict:<dictionary>#<Name>"); cycles are
/// cut by registering the id before descending, so self-referencing types
/// terminate.
struct DictionaryTypeConverter {
    struct Source: Sendable {
        let key: String
        let dictionary: BinaryDictionary
    }

    /// Dictionaries by namespace URI (the root and any loaded imports).
    let sources: [String: Source]
    /// "key#Name" -> DataType id already known for that dictionary type.
    var knownIds: [String: String]
    /// Ids that are already registered and need no conversion.
    let existing: Set<String>
    /// ns0 types by BrowseName ("Range" -> 884).
    let namespaceZeroIds: [String: UInt32]

    private(set) var definitions: [CustomDataTypeDefinition] = []
    private(set) var problems: [String] = []
    private var converting: Set<String> = []

    init(sources: [String: Source], knownIds: [String: String], existing: Set<String>,
         namespaceZeroIds: [String: UInt32]) {
        self.sources = sources
        self.knownIds = knownIds
        self.existing = existing
        self.namespaceZeroIds = namespaceZeroIds
    }

    static func syntheticId(key: String, name: String) -> String { "dict:\(key)#\(name)" }

    /// Converts the top-level type; nested types land in `definitions`.
    mutating func convertRoot(_ typeName: String, in source: Source, dataTypeId: String,
                              name: String, encodingId: String?) -> CustomDataTypeDefinition? {
        knownIds["\(source.key)#\(typeName)"] = dataTypeId
        converting.insert(dataTypeId)
        defer { converting.remove(dataTypeId) }
        return convert(typeName, in: source, dataTypeId: dataTypeId, name: name, encodingId: encodingId)
    }

    private mutating func convert(_ typeName: String, in source: Source, dataTypeId: String,
                                  name: String, encodingId: String?) -> CustomDataTypeDefinition? {
        let dictionary = source.dictionary
        if let values = dictionary.enumerated[typeName] {
            return enumeration(values, info: dictionary.enumInfo[typeName] ?? .init(),
                               dataTypeId: dataTypeId, name: name)
        }
        guard let raw = dictionary.structured[typeName] else {
            problems.append("\(typeName) is not declared in the dictionary")
            return nil
        }
        func isBit(_ field: BinaryDictionary.Field) -> Bool {
            BinaryDictionary.localName(field.typeName) == "Bit"
                && dictionary.namespace(of: field.typeName).map { $0 == BinaryDictionary.binarySchemaNamespace || $0 == dictionary.targetNamespace } ?? true
        }
        let lengthFields = Set(raw.compactMap(\.lengthField))
        let switchFields = Set(raw.compactMap(\.switchField))
        let selectors = Set(raw.filter { $0.switchValue != nil }.compactMap(\.switchField))

        // Leading opc:Bit fields form the optional-field mask; switch bits are
        // addressed by their position in it, padding ("Reserved…") is skipped.
        var bitOffsets: [String: Int] = [:]
        var maskBits = 0
        var seenData = false
        for field in raw {
            if isBit(field) {
                guard !seenData else { return unsupported(typeName, "bit fields after data fields") }
                if !switchFields.contains(field.name) && !field.name.hasPrefix("Reserved") {
                    return unsupported(typeName, "bit field \(field.name) carries data")
                }
                bitOffsets[field.name] = maskBits
                maskBits += max(field.bitLength, 0)
            } else {
                seenData = true
            }
        }
        guard maskBits <= 32 else { return unsupported(typeName, "optional-field mask wider than 32 bits") }

        let isUnion = !selectors.isEmpty
        if isUnion {
            guard selectors.count == 1, let selector = selectors.first, maskBits == 0,
                  raw.first(where: { !lengthFields.contains($0.name) })?.name == selector else {
                return unsupported(typeName, "switch field layout")
            }
            for field in raw where field.name != selector && !lengthFields.contains(field.name) {
                guard field.switchField == selector, field.switchValue != nil else {
                    return unsupported(typeName, "union member \(field.name) without SwitchValue")
                }
            }
        } else {
            for field in raw where field.switchField != nil && bitOffsets[field.switchField ?? ""] == nil {
                return unsupported(typeName, "field \(field.name) switched by a non-bit field")
            }
        }

        var fields: [CustomDataTypeDefinition.Field] = []
        for field in raw {
            if isBit(field) || lengthFields.contains(field.name) { continue }
            if isUnion && field.switchValue == nil { continue }     // the selector itself
            let fieldType = self.fieldType(field.typeName, in: source)
            var converted = CustomDataTypeDefinition.Field(
                name: field.name,
                dataTypeId: fieldType,
                valueRank: field.lengthField != nil ? 1 : -1,
                arrayDimensions: [], maxStringLength: 0,
                isOptional: !isUnion && field.switchField != nil,
                description: "")
            if isUnion { converted.switchValue = field.switchValue }
            if !isUnion, let switchField = field.switchField { converted.optionalBit = bitOffsets[switchField] }
            fields.append(converted)
        }
        let kind: CustomDataTypeDefinition.Kind = isUnion ? .union
            : (maskBits > 0 || fields.contains(where: \.isOptional) ? .structureWithOptionalFields : .structure)
        var def = CustomDataTypeDefinition(dataTypeId: dataTypeId, name: name, kind: kind, encodingId: encodingId,
                                           baseDataTypeId: "i=22", fields: fields, enumFields: [])
        if kind == .structureWithOptionalFields { def.optionalMaskBits = max(maskBits, 1) }
        return def
    }

    private func enumeration(_ values: [(value: Int64, name: String)], info: BinaryDictionary.EnumInfo,
                             dataTypeId: String, name: String) -> CustomDataTypeDefinition {
        var fields: [CustomDataTypeDefinition.EnumField]
        if info.isOptionSet {
            // BSD OptionSet values are masks (1, 2, 4, …); definitions use bit positions.
            fields = values.compactMap { entry in
                guard entry.value > 0, entry.value & (entry.value - 1) == 0 else { return nil }
                return .init(value: Int64(entry.value.trailingZeroBitCount), name: entry.name,
                             displayName: entry.name, description: "")
            }
        } else {
            fields = values.map { .init(value: $0.value, name: $0.name, displayName: $0.name, description: "") }
        }
        var def = CustomDataTypeDefinition(dataTypeId: dataTypeId, name: name, kind: .enumeration, encodingId: nil,
                                           baseDataTypeId: "i=29", fields: [], enumFields: fields)
        let base: UInt8? = switch info.lengthInBits {
        case ...8: 3
        case ...16: 5
        case ...32: 7
        default: 9
        }
        if info.isOptionSet {
            def.optionSetBase = base
        } else {
            def.enumBits = info.lengthInBits <= 8 ? 8 : (info.lengthInBits <= 16 ? 16 : 32)
        }
        return def
    }

    private mutating func unsupported(_ typeName: String, _ reason: String) -> CustomDataTypeDefinition? {
        problems.append("\(typeName): \(reason)")
        return nil
    }

    /// "i=N" for builtins and ns0 types, the known or a synthetic id for
    /// dictionary types (converted on first use).
    mutating func fieldType(_ typeName: String, in source: Source) -> String {
        let dictionary = source.dictionary
        let local = BinaryDictionary.localName(typeName)
        // Undeclared "ua:"/"opc:" prefixes still mean the standard namespaces.
        let uri = dictionary.namespace(of: typeName) ?? {
            switch BinaryDictionary.prefix(typeName) {
            case "ua": return BinaryDictionary.uaNamespace
            case "opc": return BinaryDictionary.binarySchemaNamespace
            default: return nil
            }
        }()
        switch uri {
        case BinaryDictionary.binarySchemaNamespace?:
            if let builtin = BinaryDictionary.builtinId(for: local) { return "i=\(builtin)" }
        case BinaryDictionary.uaNamespace?:
            if let builtin = BinaryDictionary.builtinId(for: local) { return "i=\(builtin)" }
            if let known = namespaceZeroIds[local] { return "i=\(known)" }
            // Unknown ns0 type: an id that never resolves keeps the value raw.
            return "ua:\(local)"
        default:
            break
        }
        // This dictionary (or an undeclared prefix), else an imported one.
        let target: Source
        if uri == nil || uri == dictionary.targetNamespace || uri == "" {
            target = source
        } else if let uri, let imported = sources[uri] {
            target = imported
        } else {
            return Self.syntheticId(key: uri ?? source.key, name: local)
        }
        let isDeclared = target.dictionary.structured[local] != nil || target.dictionary.enumerated[local] != nil
        if !isDeclared, let builtin = BinaryDictionary.builtinId(for: local) { return "i=\(builtin)" }
        if let known = knownIds["\(target.key)#\(local)"] { return known }
        let synthetic = Self.syntheticId(key: target.key, name: local)
        knownIds["\(target.key)#\(local)"] = synthetic
        guard !existing.contains(synthetic), converting.insert(synthetic).inserted else { return synthetic }
        defer { converting.remove(synthetic) }
        if let def = convert(local, in: target, dataTypeId: synthetic, name: local, encodingId: nil) {
            definitions.append(def)
        }
        return synthetic
    }
}
