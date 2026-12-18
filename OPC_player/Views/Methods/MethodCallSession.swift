//
//  MethodCallSession.swift
//  OPC_player
//
//  Per-window method call state: typed inputs, last results and call history
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Observation

@MainActor
@Observable
final class MethodCallSession {
    struct Outcome {
        let date: Date
        let outputs: [OPCUAVariant]
        let errorMessage: String?
        let duration: Duration
        /// Method status of a call that returned (nil when it failed).
        var status: OPCUAStatusCode? = nil
        /// Per input argument, when the server reported them (may be empty).
        var inputArgumentResults: [OPCUAStatusCode] = []
        var succeeded: Bool { errorMessage == nil }
        /// The call returned, but with Uncertain or a Good code that carries
        /// information (e.g. GoodClamped).
        var hasQualifiedStatus: Bool { status.map(MethodCallSession.isQualified) ?? false }
    }

    /// Input argument the server reported a non-Good result for.
    struct ArgumentNote {
        let index: Int
        let name: String
        let status: OPCUAStatusCode
    }

    struct Record: Identifiable {
        let id = UUID()
        let date: Date
        let method: OPCUAMethodInfo
        /// Object the method was called on (path or name).
        let context: String
        let inputs: [VariantValue]
        let outputs: [OPCUAVariant]
        let errorMessage: String?
        let duration: Duration
        var status: OPCUAStatusCode? = nil
        var inputArgumentResults: [OPCUAStatusCode] = []
        var succeeded: Bool { errorMessage == nil }
        /// Returned with Uncertain or an informative Good code (see `Outcome`).
        var hasQualifiedStatus: Bool { succeeded && (status.map(MethodCallSession.isQualified) ?? false) }
    }

    enum InputError: LocalizedError {
        case missingValue
        case abstractStructure
        case typeNotLoaded
        case argument(name: String, message: String)

        var errorDescription: String? {
            switch self {
            case .missingValue: return String(localized: "Enter a value.")
            case .abstractStructure: return String(localized: "Abstract structure types can't be entered here.")
            case .typeNotLoaded: return String(localized: "The type definition is not loaded yet.")
            case .argument(let name, let message): return String(localized: "\(name): \(message)")
            }
        }
    }

    private struct StoredInputs {
        /// DataType/ValueRank per argument; stale values are dropped when it changes.
        let signature: [String]
        var values: [VariantValue]
    }

    private(set) var history: [Record] = []
    private(set) var outcomes: [String: Outcome] = [:]
    private(set) var runningKeys: Set<String> = []
    private var inputs: [String: StoredInputs] = [:]

    var maxHistory = 200
    /// Toasts for finished calls (inline results are always shown).
    let postsToasts: Bool

    init(postsToasts: Bool = true) {
        self.postsToasts = postsToasts
    }

    static func key(for method: OPCUAMethodInfo) -> String {
        "\(method.objectId.toString())|\(method.methodId.toString())"
    }

    static func argumentName(_ argument: OPCUAArgument, at index: Int) -> String {
        argument.name.isEmpty ? String(localized: "Argument \(index + 1)") : argument.name
    }

    private static func signature(of method: OPCUAMethodInfo) -> [String] {
        method.inputArguments.map { "\($0.dataType.toString())#\($0.valueRank)" }
    }

    // State

    func isCalling(_ method: OPCUAMethodInfo) -> Bool {
        runningKeys.contains(Self.key(for: method))
    }

    func outcome(for method: OPCUAMethodInfo) -> Outcome? {
        outcomes[Self.key(for: method)]
    }

    func clearOutcome(for method: OPCUAMethodInfo) {
        outcomes[Self.key(for: method)] = nil
    }

    func clearHistory() {
        history.removeAll()
    }

    // Inputs

    func values(for method: OPCUAMethodInfo) -> [VariantValue] {
        if let stored = inputs[Self.key(for: method)], stored.signature == Self.signature(of: method) {
            return stored.values
        }
        return method.inputArguments.map(Self.defaultValue(for:))
    }

    func value(at index: Int, for method: OPCUAMethodInfo) -> VariantValue {
        let all = values(for: method)
        return index < all.count ? all[index] : .null
    }

    func setValue(_ value: VariantValue, at index: Int, for method: OPCUAMethodInfo) {
        var all = values(for: method)
        guard index < all.count else { return }
        all[index] = value
        inputs[Self.key(for: method)] = StoredInputs(signature: Self.signature(of: method), values: all)
    }

    func setValues(_ values: [VariantValue], for method: OPCUAMethodInfo) {
        guard values.count == method.inputArguments.count else { return }
        inputs[Self.key(for: method)] = StoredInputs(signature: Self.signature(of: method), values: values)
    }

    /// Store defaults for empty inputs; call once the argument types are resolved.
    func prepareInputs(for method: OPCUAMethodInfo) {
        let key = Self.key(for: method)
        var all = values(for: method)
        var changed = inputs[key]?.signature != Self.signature(of: method)
        for (index, argument) in method.inputArguments.enumerated() where all[index].isNull {
            let fallback = Self.defaultValue(for: argument)
            if !fallback.isNull {
                all[index] = fallback
                changed = true
            }
        }
        if changed {
            inputs[key] = StoredInputs(signature: Self.signature(of: method), values: all)
        }
    }

    func resetInputs(for method: OPCUAMethodInfo) {
        inputs[Self.key(for: method)] = nil
        prepareInputs(for: method)
    }

    /// Form default; `.null` while the type is unknown (the form then uses text input).
    static func defaultValue(for argument: OPCUAArgument) -> VariantValue {
        let registry = CustomTypeRegistry.shared
        let id = argument.dataType.toString()
        guard registry.layout(for: id) != nil else { return .null }
        return registry.defaultValue(for: id, valueRank: argument.valueRank >= 0 ? argument.valueRank : -1)
    }

    // Encoding

    /// Typed variant for one argument; throws readable messages for the form.
    static func variant(for argument: OPCUAArgument, value: VariantValue) throws -> OPCUAVariant {
        let registry = CustomTypeRegistry.shared
        let id = argument.dataType.toString()
        guard let layout = registry.layout(for: id) else {
            // Type unknown to the registry: strict text parsing, so invalid
            // input is rejected here instead of being sent as text.
            if argument.valueRank >= 0 {
                return try OPCUADataTypeRegistry.parseArrayVariant(from: value.plainText, dataType: argument.dataType)
            }
            return try OPCUADataTypeRegistry.parseVariant(from: value.plainText, dataType: argument.dataType)
        }
        if argument.valueRank < 0 {
            switch layout {
            case .builtin(let type):
                if type == 22, !value.isStructured { throw InputError.abstractStructure }
                if value.isNull, MethodValueFormatting.requiresValue(type) { throw InputError.missingValue }
            case .structure(let structureId):
                if registry.definition(for: structureId) == nil { throw InputError.typeNotLoaded }
                if !value.isStructured { throw InputError.missingValue }
            case .enumeration:
                if value.isNull { throw InputError.missingValue }
            }
        }
        return try OPCUAVariant.typed(value, dataTypeId: id, valueRank: argument.valueRank)
    }

    func arguments(for method: OPCUAMethodInfo, values: [VariantValue]) throws -> [OPCUAVariant] {
        try method.inputArguments.enumerated().map { index, argument in
            let value = index < values.count ? values[index] : .null
            do {
                return try Self.variant(for: argument, value: value)
            } catch {
                throw InputError.argument(name: Self.argumentName(argument, at: index),
                                          message: error.localizedDescription)
            }
        }
    }

    // Status

    /// Uncertain, or Good with a sub-code (not plain Good 0x00000000).
    nonisolated static func isQualified(_ status: OPCUAStatusCode) -> Bool {
        !status.isBad && status.code != 0
    }

    /// Input arguments with a result other than plain Good, named after
    /// the method's arguments (positions beyond them get a number).
    static func argumentNotes(_ results: [OPCUAStatusCode], arguments: [OPCUAArgument]) -> [ArgumentNote] {
        results.enumerated().compactMap { index, status in
            guard status.code != 0 else { return nil }
            let name = index < arguments.count
                ? argumentName(arguments[index], at: index)
                : String(localized: "Argument \(index + 1)")
            return ArgumentNote(index: index, name: name, status: status)
        }
    }

    // Calling

    /// Calls with the stored inputs (or `explicit` ones, e.g. a repeated call).
    @discardableResult
    func call(_ method: OPCUAMethodInfo, inputs explicit: [VariantValue]? = nil,
              context: String = "", service: OPCUAService) async -> Bool {
        let key = Self.key(for: method)
        guard runningKeys.insert(key).inserted else { return false }
        defer { runningKeys.remove(key) }

        let values = explicit ?? self.values(for: method)
        let clock = ContinuousClock()
        let start = clock.now
        var duration = Duration.zero
        var outputs: [OPCUAVariant] = []
        var errorMessage: String?
        var status: OPCUAStatusCode?
        var inputResults: [OPCUAStatusCode] = []
        do {
            let arguments = try arguments(for: method, values: values)
            // Detailed: an Uncertain or GoodX status and the per-argument
            // results are shown, not only the outputs.
            let result = try await service.callMethodDetailed(methodId: method.methodId, objectId: method.objectId,
                                                              arguments: arguments)
            outputs = result.outputs
            status = result.status
            inputResults = result.inputArgumentResults
            duration = start.duration(to: clock.now)
            // Resolve structured outputs so they show decoded.
            for output in outputs {
                await CustomTypeRegistry.shared.prepare(output.typedValue)
            }
        } catch {
            duration = start.duration(to: clock.now)
            errorMessage = error.localizedDescription
        }

        let now = Date()
        outcomes[key] = Outcome(date: now, outputs: outputs, errorMessage: errorMessage, duration: duration,
                                status: status, inputArgumentResults: inputResults)
        history.insert(Record(date: now, method: method, context: context, inputs: values, outputs: outputs,
                              errorMessage: errorMessage, duration: duration,
                              status: status, inputArgumentResults: inputResults), at: 0)
        if history.count > maxHistory {
            history.removeLast(history.count - maxHistory)
        }

        if postsToasts {
            if let errorMessage {
                ToastManager.shared.error(String(localized: "toast.methodFailed"), message: errorMessage)
            } else if let status, Self.isQualified(status) {
                ToastManager.shared.warning(String(localized: "toast.methodCalled"),
                                            message: String(localized: "\(method.displayName): \(status.explained)"))
            } else {
                let result = outputs.isEmpty
                    ? String(localized: "method.executed")
                    : String(localized: "method.returnedValues \(outputs.count)")
                ToastManager.shared.success(String(localized: "toast.methodCalled"),
                                            message: String(localized: "\(method.displayName): \(result)"))
            }
        }
        return errorMessage == nil
    }
}
