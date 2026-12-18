//
//  MethodValueFormatting.swift
//  OPC_player
//
//  Type labels and enum-aware display values for arguments and variables
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

enum MethodValueFormatting {
    /// Readable DataType name; simple subtypes show their builtin base, arrays get "[]".
    static func typeLabel(_ dataTypeId: String, valueRank: Int32 = -1) -> String {
        let registry = CustomTypeRegistry.shared
        var name = registry.typeName(for: dataTypeId) ?? dataTypeId
        if name.hasPrefix("Unknown(") { name = dataTypeId }
        if name == dataTypeId, let builtin = registry.builtinType(for: dataTypeId) {
            name = "\(dataTypeId) (\(builtin.displayName))"
        }
        return valueRank >= 0 ? "\(name)[]" : name
    }

    /// Type label with a matrix shape: `Double[3×4]` for a value with more
    /// than one ArrayDimension, else as `typeLabel(_:valueRank:)`.
    static func typeLabel(_ dataTypeId: String, valueRank: Int32, arrayDimensions: [UInt32]) -> String {
        guard arrayDimensions.count > 1 else { return typeLabel(dataTypeId, valueRank: valueRank) }
        return typeLabel(dataTypeId) + shapeSuffix(isArray: true, arrayDimensions: arrayDimensions)
    }

    /// `[3×4]` for a matrix, `[]` for a one-dimensional array, empty for a
    /// scalar. A dimension of 0 (unknown length) shows as `?`.
    static func shapeSuffix(isArray: Bool, arrayDimensions: [UInt32]) -> String {
        if arrayDimensions.count > 1 {
            return "[" + arrayDimensions.map { $0 == 0 ? "?" : String($0) }.joined(separator: "×") + "]"
        }
        return isArray || arrayDimensions.count == 1 ? "[]" : ""
    }

    /// Builtin types that must carry a value (no meaningful null on the wire).
    static func requiresValue(_ builtinType: UInt8) -> Bool {
        switch builtinType {
        case 12, 15, 16, 24: return false
        default: return true
        }
    }
}

extension VariantValue {
    /// Value prepared for display: structures decoded, integers of an
    /// enumerated DataType shown with their names.
    func displayValue(forDataType dataTypeId: String?) -> VariantValue {
        let value = resolved
        let registry = CustomTypeRegistry.shared
        guard let dataTypeId, case .enumeration(let enumId)? = registry.layout(for: dataTypeId),
              let definition = registry.definition(for: enumId) else { return value }
        func named(_ item: VariantValue) -> VariantValue {
            switch item {
            case .int32(let raw):
                return .enumeration(EnumerationValue(value: raw, name: definition.enumName(for: raw)))
            case .enumeration(let e) where e.name == nil:
                return .enumeration(EnumerationValue(value: e.value, name: definition.enumName(for: e.value)))
            default:
                return item
            }
        }
        if case .array(let items) = value { return .array(items.map(named)) }
        return named(value)
    }
}
