//
//  AttributeViewModel.swift
//  OPC_player
//
//  Handles reading and writing node attribute values
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation
import Combine

@MainActor
final class AttributeViewModel {
    unowned let main: MainViewModel

    // Only the latest refresh owns `isRefreshingValue` (see BrowseViewModel).
    private var refreshGeneration = 0
    /// NodeId the value in `main.currentNodeValue` was read from.
    private var currentValueNodeId: OPCUANodeId?

    init(main: MainViewModel) {
        self.main = main
    }

    func refreshCurrentValue() async {
        guard let node = main.selectedNode, node.nodeClass == .variable else { return }

        refreshGeneration &+= 1
        let generation = refreshGeneration
        main.isRefreshingValue = true
        defer {
            if generation == refreshGeneration { main.isRefreshingValue = false }
        }

        do {
            // The batched Read returns the full DataValue: values with an
            // Uncertain status and the server's own timestamps survive.
            guard let value = try await main.opcuaService.readValues(of: [node.nodeId]).first else {
                throw OPCUAError.readFailed(String(localized: "The server returned an unexpected number of results."))
            }
            // Discard the value if the selection changed while reading.
            guard main.selectedNode === node, generation == refreshGeneration else { return }
            main.currentNodeValue = value
            currentValueNodeId = node.nodeId
        } catch {
            guard main.selectedNode === node, generation == refreshGeneration else { return }
            // Keep the last good value of this node, but never show another
            // node's value under the current selection.
            if currentValueNodeId != node.nodeId {
                main.currentNodeValue = nil
                currentValueNodeId = nil
            }
            main.presentError(error.localizedDescription)
        }
    }

    /// Element/scalar parsing context of the selected variable, or nil when
    /// its attributes aren't loaded.
    private func writeTarget() -> (nodeId: OPCUANodeId, dataType: OPCUANodeId?, isArray: Bool,
                                   current: VariantValue?, currentVariant: OPCUAVariant?)? {
        guard let node = main.selectedNode, node.nodeClass == .variable,
              let nodeInfo = main.selectedNodeInfo, nodeInfo.nodeId == node.nodeId else { return nil }
        // Array by declared ValueRank (>= 0: one or more dimensions) or by the
        // current value, never by a comma in the text ("12,5" is a decimal).
        let isArray = nodeInfo.valueRank >= 0 || (nodeInfo.value?.value.isArray ?? false)
        // Latest read of this node, else the value loaded with its attributes.
        let current = (currentValueNodeId == node.nodeId ? main.currentNodeValue : nil) ?? nodeInfo.value
        return (nodeInfo.nodeId, nodeInfo.dataType, isArray, current?.value.typedValue, current?.value)
    }

    /// Inline message for text that can't be written to the selected
    /// variable (Write stays disabled); nil when it parses.
    func validationMessage(for valueString: String, allowResize: Bool = false) -> String? {
        guard let target = writeTarget() else { return nil }
        return OPCUADataTypeRegistry.validationMessage(for: valueString, dataType: target.dataType,
                                                       isArray: target.isArray,
                                                       current: allowResize ? nil : target.current)
    }

    /// Parses and writes text input. Invalid input is reported and nothing
    /// is written; returns true when the write succeeded. Array input must
    /// keep the current element count unless `allowResize` (the user
    /// confirmed a new length).
    @discardableResult
    func writeValue(_ valueString: String, allowResize: Bool = false) async -> Bool {
        // Take node and attributes from one consistent snapshot: the DataType
        // must belong to the node we write to, not to a previous selection
        // whose attributes are still displayed while the new ones load.
        guard let node = main.selectedNode, node.nodeClass == .variable else {
            main.presentError(String(localized: "No variable selected"))
            return false
        }
        guard main.selectedNodeInfo?.nodeId == node.nodeId else {
            main.presentError(String(localized: "Node attributes are not loaded yet. Try again."))
            return false
        }
        // Simple subtypes (Duration, a custom alias of Double, …) are written
        // as their builtin base type once the registry resolved them.
        if let declared = main.selectedNodeInfo?.dataType {
            await CustomTypeRegistry.shared.prepare(declared)
        }
        guard let target = writeTarget(), target.nodeId == node.nodeId else {
            main.presentError(String(localized: "Node attributes are not loaded yet. Try again."))
            return false
        }

        var variant: OPCUAVariant
        do {
            if target.isArray {
                variant = try OPCUADataTypeRegistry.parseArrayVariant(from: valueString, dataType: target.dataType)
                if !allowResize {
                    try OPCUADataTypeRegistry.checkElementCount(of: variant, replacing: target.current)
                }
                // A matrix stays a matrix (same element count, same shape).
                variant = variant.shaped(target.currentVariant?.arrayDimensions ?? [])
            } else {
                variant = try OPCUADataTypeRegistry.parseVariant(from: valueString, dataType: target.dataType)
                // Writing a LocalizedText back keeps its locale.
                if variant.builtinType == .localizedText, let current = target.currentVariant,
                   current.builtinType == .localizedText, !current.isArray {
                    variant.locale = current.locale
                }
            }
        } catch {
            main.presentError(error.localizedDescription)
            return false
        }

        main.isLoading = true
        defer { main.isLoading = false }
        do {
            try await main.opcuaService.writeValue(variant, to: target.nodeId)
            // refreshCurrentValue re-checks the selection itself.
            await refreshCurrentValue()
            return true
        } catch {
            main.presentError(error.localizedDescription)
            return false
        }
    }

    /// Writes a value edited against a DataType (structures, enumerations,
    /// arrays). `nodeId` must still be the selected variable. A matrix keeps
    /// `arrayDimensions`, by default the shape of the current value.
    @discardableResult
    func writeTypedValue(_ value: VariantValue, to nodeId: OPCUANodeId,
                         dataTypeId: String, valueRank: Int32, arrayDimensions: [UInt32]? = nil) async -> Bool {
        guard let node = main.selectedNode, node.nodeClass == .variable, node.nodeId == nodeId,
              let nodeInfo = main.selectedNodeInfo, nodeInfo.nodeId == nodeId else {
            main.presentError(String(localized: "Node attributes are not loaded yet. Try again."))
            return false
        }
        await CustomTypeRegistry.shared.resolve(dataTypeId)
        main.isLoading = true
        defer { main.isLoading = false }
        do {
            let shape = arrayDimensions ?? (valueRank >= 0 ? writeTarget()?.currentVariant?.arrayDimensions ?? [] : [])
            let variant = try OPCUAVariant.typed(value, dataTypeId: dataTypeId, valueRank: valueRank,
                                                 arrayDimensions: shape)
            try await main.opcuaService.writeValue(variant, to: nodeId)
            await refreshCurrentValue()
            return true
        } catch {
            main.presentError(error.localizedDescription)
            return false
        }
    }
}
