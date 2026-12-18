//
//  NodeSetStandardIds.swift
//  OPC_player
//
//  Namespace-0 DataType / ReferenceType ids and small NodeSet XML helpers
//  shared by parser, exporter, C++ generator and validator. Everything here
//  is nonisolated so export and code generation can run off the main actor.
//  Author: Lucas Abdulwahed
//

import Foundation

nonisolated enum NodeSetStandardIds {

    static let opcUaNamespaceUri = "http://opcfoundation.org/UA/"

    /// ns=0 DataTypes by BrowseName (verified against ua-nodeset NodeIds.csv).
    static let dataTypes: [String: UInt32] = [
        "Boolean": 1, "SByte": 2, "Byte": 3, "Int16": 4, "UInt16": 5, "Int32": 6, "UInt32": 7,
        "Int64": 8, "UInt64": 9, "Float": 10, "Double": 11, "String": 12, "DateTime": 13,
        "Guid": 14, "ByteString": 15, "XmlElement": 16, "NodeId": 17, "ExpandedNodeId": 18,
        "StatusCode": 19, "QualifiedName": 20, "LocalizedText": 21, "Structure": 22,
        "DataValue": 23, "BaseDataType": 24, "DiagnosticInfo": 25, "Number": 26, "Integer": 27,
        "UInteger": 28, "Enumeration": 29, "Image": 30, "Decimal": 50, "PermissionType": 94,
        "AccessRestrictionType": 95, "RolePermissionType": 96, "DataTypeDefinition": 97,
        "StructureDefinition": 99, "EnumDefinition": 100, "StructureField": 101, "EnumField": 102,
        "IntegerId": 288, "Counter": 289, "Duration": 290, "NumericRange": 291, "UtcTime": 294,
        "LocaleId": 295, "Argument": 296, "ApplicationDescription": 308,
        "ApplicationInstanceCertificate": 311, "BuildInfo": 338, "AttributeWriteMask": 347,
        "SessionAuthenticationToken": 388, "ContinuationPoint": 521, "ServerStatusDataType": 862,
        "Range": 884, "EUInformation": 887, "ImageBMP": 2000, "ImageGIF": 2001, "ImageJPG": 2002,
        "ImagePNG": 2003, "EnumValueType": 7594, "TimeZoneDataType": 8912, "AxisInformation": 12079,
        "XVType": 12080, "ComplexNumberType": 12171, "DoubleComplexNumberType": 12172,
        "OptionSet": 12755, "Union": 12756, "NormalizedString": 12877, "DecimalString": 12878,
        "DurationString": 12879, "TimeString": 12880, "DateString": 12881, "KeyValuePair": 14533,
        "AccessLevelType": 15031, "EventNotifierType": 15033, "AccessLevelExType": 15406,
        "AudioDataType": 16307, "Index": 17588, "VersionTime": 20998, "UriString": 23751,
        "SemanticVersionString": 24263,
        // Built-in encoding names that share the Structure / BaseDataType ids.
        "ExtensionObject": 22, "Variant": 24
    ]

    /// All ns=0 ReferenceTypes by BrowseName (UA 1.05, Opc.Ua.NodeSet2.xml).
    static let referenceTypes: [String: UInt32] = [
        "References": 31, "NonHierarchicalReferences": 32, "HierarchicalReferences": 33,
        "HasChild": 34, "Organizes": 35, "HasEventSource": 36, "HasModellingRule": 37,
        "HasEncoding": 38, "HasDescription": 39, "HasTypeDefinition": 40, "GeneratesEvent": 41,
        "Aggregates": 44, "HasSubtype": 45, "HasProperty": 46, "HasComponent": 47,
        "HasNotifier": 48, "HasOrderedComponent": 49, "FromState": 51, "ToState": 52,
        "HasCause": 53, "HasEffect": 54, "HasHistoricalConfiguration": 56,
        "HasSubStateMachine": 117, "HasArgumentDescription": 129,
        "HasOptionalInputArgumentDescription": 131, "AlwaysGeneratesEvent": 3065,
        "HasTrueSubState": 9004, "HasFalseSubState": 9005, "HasCondition": 9006,
        "HasPubSubConnection": 14476, "DataSetToWriter": 14936, "HasGuard": 15112,
        "HasDataSetWriter": 15296, "HasDataSetReader": 15297, "HasAlarmSuppressionGroup": 16361,
        "AlarmGroupMember": 16362, "HasEffectDisable": 17276, "HasDictionaryEntry": 17597,
        "HasInterface": 17603, "HasAddIn": 17604, "HasEffectEnable": 17983,
        "HasEffectSuppressed": 17984, "HasEffectUnsuppressed": 17985, "HasWriterGroup": 18804,
        "HasReaderGroup": 18805, "AliasFor": 23469, "IsDeprecated": 23562,
        "HasStructuredComponent": 24136, "AssociatedWith": 24137,
        "UsesPriorityMappingTable": 25237, "HasLowerLayerInterface": 25238,
        "IsExecutableOn": 25253, "Controls": 25254, "Utilizes": 25255, "Requires": 25256,
        "IsPhysicallyConnectedTo": 25257, "RepresentsSameEntityAs": 25258,
        "RepresentsSameHardwareAs": 25259, "RepresentsSameFunctionalityAs": 25260,
        "IsHostedBy": 25261, "HasPhysicalComponent": 25262, "HasContainedComponent": 25263,
        "HasAttachedComponent": 25264, "IsExecutingOn": 25265, "HasPushedSecurityGroup": 25345,
        "AlarmSuppressionGroupMember": 32059, "HasReferenceDescription": 32679
    ]

    /// HierarchicalReferences (33) and all its ns=0 subtypes.
    static let hierarchicalReferenceIds: Set<UInt32> = [
        33, 34, 35, 36, 44, 45, 46, 47, 48, 49, 56, 129, 131, 14476, 14936, 15112, 15296, 15297,
        16361, 16362, 17604, 18804, 18805, 24136, 25238, 25254, 25256, 25262, 25263, 25264,
        25345, 32059, 32679
    ]

    /// Aggregates (44) and its ns=0 subtypes: the parent owns these children.
    static let aggregatesReferenceIds: Set<UInt32> = [
        44, 46, 47, 49, 56, 129, 131, 14476, 15112, 15296, 15297, 16361, 17604, 18804, 18805,
        24136, 25262, 25263, 25264
    ]

    /// Hierarchical, non-abstract reference types that can attach an
    /// instance to its parent (HasSubtype is for types only).
    static let placementReferenceIds: Set<UInt32> =
        hierarchicalReferenceIds.subtracting([33, 34, 44, 45])

    private static let referenceTypeNamesById: [UInt32: String] =
        Dictionary(referenceTypes.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })

    static func referenceTypeName(_ id: UInt32) -> String? { referenceTypeNamesById[id] }

    /// "i=N" / "ns=0;i=N" → N.
    static func ns0NumericId(_ nodeId: String) -> UInt32? {
        var rest = Substring(nodeId.trimmingCharacters(in: .whitespaces))
        if rest.hasPrefix("ns=0;") { rest = rest.dropFirst(5) }
        guard rest.hasPrefix("i=") else { return nil }
        return UInt32(rest.dropFirst(2))
    }

    /// True for a syntactically valid `ns=N;{i,s,g,b}=…` NodeId string.
    static func isNodeId(_ value: String) -> Bool {
        OPCUANodeId.parse(value) != nil
    }

    /// Namespace index of a NodeId string (`ns=` prefix, else 0); nil for
    /// forms whose index is not known locally (`nsu=`).
    static func namespaceIndex(ofNodeId nodeId: String) -> Int? {
        let trimmed = nodeId.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("nsu=") { return nil }
        guard trimmed.hasPrefix("ns="), let semi = trimmed.firstIndex(of: ";") else { return 0 }
        return Int(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 3)..<semi])
    }

    /// DataType / ReferenceType text → NodeId: an alias wins, then the ns=0
    /// standard names. Unknown names are returned unchanged.
    static func resolve(_ value: String, aliases: [String: String]) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if let target = aliases[trimmed] { return target }
        if isNodeId(trimmed) { return trimmed }
        if let id = dataTypes[trimmed] ?? referenceTypes[trimmed] { return "i=\(id)" }
        return trimmed
    }

    /// ns=0 numeric id of a reference type given as name, alias or NodeId.
    static func referenceNumericId(_ referenceType: String, aliases: [String: String]) -> UInt32? {
        let trimmed = referenceType.trimmingCharacters(in: .whitespaces)
        if let target = aliases[trimmed] { return ns0NumericId(target) }
        if let numeric = ns0NumericId(trimmed) { return numeric }
        return referenceTypes[trimmed]
    }

    static func isReferenceType(_ referenceType: String, _ numericId: UInt32,
                                aliases: [String: String]) -> Bool {
        referenceNumericId(referenceType, aliases: aliases) == numericId
    }

    /// Alias table as name → NodeId (first definition wins).
    static func aliasMap<S: Sequence>(_ pairs: S) -> [String: String] where S.Element == (String, String) {
        Dictionary(Array(pairs), uniquingKeysWith: { first, _ in first })
    }
}

// XML helpers

nonisolated enum NodeSetXML {

    /// xs:boolean: "true"/"1" and "false"/"0" (surrounding whitespace allowed).
    static func bool(_ text: String?) -> Bool? {
        switch text?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "true", "1": return true
        case "false", "0": return false
        default: return nil
        }
    }

    /// NodeSet BrowseName semantics: a numeric "n:" prefix is the namespace
    /// index; without one the name lives in namespace 0.
    static func splitBrowseName(_ browseName: String) -> (namespaceIndex: UInt16, name: String) {
        guard let colon = browseName.firstIndex(of: ":"),
              let ns = UInt16(browseName[browseName.startIndex..<colon]) else {
            return (0, browseName)
        }
        return (ns, String(browseName[browseName.index(after: colon)...]))
    }

    static func localBrowseName(_ browseName: String) -> String {
        splitBrowseName(browseName).name
    }

    /// Standard ns=0 BrowseNames that are legitimately unprefixed on nodes of
    /// other namespaces (instance declarations of ns=0 types).
    static let standardChildBrowseNames: Set<String> = [
        "InputArguments", "OutputArguments", "EnumStrings", "EnumValues", "OptionSetValues",
        "Default Binary", "Default XML", "Default JSON", "EURange", "EngineeringUnits",
        "InstrumentRange", "ValuePrecision", "Definition", "TrueState", "FalseState",
        "CurrentState", "LastTransition", "StateNumber", "TransitionNumber", "Id", "Name",
        "Number", "EffectiveDisplayName", "NamespaceUri", "NamespaceVersion",
        "NamespacePublicationDate", "IsNamespaceSubset", "StaticNodeIdTypes",
        "StaticNumericNodeIdRange", "StaticStringNodeIdPattern", "DefaultRolePermissions",
        "DefaultUserRolePermissions", "DefaultAccessRestrictions", "NodeVersion", "Icon",
        "LocalTime", "DataTypeVersion", "DictionaryFragment", "AllowNulls", "ValueAsText",
        "MaxStringLength", "MaxCharacters", "MaxByteStringLength", "MaxArrayLength", "Title", "AxisScaleType", "XAxisDefinition", "YAxisDefinition",
        "ZAxisDefinition", "AxisDefinition", "Frame", "Orientation", "CartesianCoordinates",
        "Lengths", "Size", "Writable", "UserWritable", "OpenCount", "Open", "Close", "Read",
        "Write", "GetPosition", "SetPosition", "MimeType", "MaxTimeInterval", "MinTimeInterval",
        "ExceptionDeviation", "ExceptionDeviationFormat", "Stepped",
        "AggregateConfiguration", "AggregateFunctions",
        // Overrides the Professional editor exports for events, alarms and programs.
        "Severity", "HighHighLimit", "HighLimit", "LowLimit", "LowLowLimit", "ConfirmedState",
        "Confirm", "SuppressedState", "ShelvingState", "Start", "Suspend", "Resume", "Halt", "Reset"
    ]
}
