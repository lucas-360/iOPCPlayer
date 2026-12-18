//
//  MainViewModel+Monitoring.swift
//  OPC_player
//
//  Bulk monitoring: many nodes at once, objects expanded to their variables
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

struct MonitorRequest: Hashable, Sendable {
    let nodeId: OPCUANodeId
    let displayName: String
}

struct BulkMonitorResult: Sendable {
    var added = 0
    var skipped = 0
    var failed: [String] = []
}

extension MainViewModel {
    /// Node ids already monitored in any subscription.
    var monitoredNodeIds: Set<String> {
        Set(opcuaService.subscriptions.flatMap(\.monitoredItems).map { $0.nodeId.toString() })
    }

    /// Node ids monitored in one subscription.
    func monitoredNodeIds(in subscriptionId: UInt32) -> Set<String> {
        Set(opcuaService.subscriptions.first { $0.id == subscriptionId }?.monitoredItems.map { $0.nodeId.toString() } ?? [])
    }

    /// Monitor several nodes in `subscriptionId`, else in the default
    /// subscription (`OPCUAService.defaultSubscriptionId`, else the first;
    /// created on demand). Nodes already in that subscription are skipped,
    /// so one node can run at two rates in two subscriptions. One
    /// CreateMonitoredItems request per server chunk; failures are collected
    /// instead of raising one alert per node.
    @discardableResult
    func monitorNodes(_ requests: [MonitorRequest], in subscriptionId: UInt32? = nil) async -> BulkMonitorResult {
        var result = BulkMonitorResult()
        guard isConnected, !requests.isEmpty else { return result }
        let target: UInt32
        do {
            target = try await opcuaService.ensureSubscription(preferred: subscriptionId)
        } catch {
            result.failed = requests.map(\.displayName)
            return result
        }
        // Re-checked after the await: another window may have added some meanwhile.
        var known = monitoredNodeIds(in: target)
        var batch: [MonitorRequest] = []
        var keys: [String] = []
        for request in requests {
            let node = request.nodeId.toString()
            let key = "\(target)|\(node)"
            guard known.insert(node).inserted, !monitorRequestsInFlight.contains(key) else {
                result.skipped += 1
                continue
            }
            batch.append(request)
            keys.append(key)
        }
        guard !batch.isEmpty else { return result }
        monitorRequestsInFlight.formUnion(keys)
        defer { monitorRequestsInFlight.subtract(keys) }

        do {
            let outcomes = try await opcuaService.createMonitoredItems(
                batch.map { MonitoredItemRequest(nodeId: $0.nodeId, displayName: $0.displayName) },
                subscriptionId: target)
            for (request, outcome) in zip(batch, outcomes) {
                switch outcome {
                case .success: result.added += 1
                case .failure: result.failed.append(request.displayName)
                }
            }
        } catch {
            result.failed += batch.map(\.displayName)
        }
        // Callers add in chunks: one hint per bulk add, not per chunk.
        if result.added > 0, opcuaService.subscriptions.first(where: { $0.id == target })?.isEnabled == false,
           lastPausedTargetHint.map({ Date.now.timeIntervalSince($0) > 10 }) ?? true {
            lastPausedTargetHint = .now
            ToastManager.postWarning(String(localized: "Publishing is paused for this subscription"),
                                     message: String(localized: "The new items deliver values once publishing is resumed."))
        }
        return result
    }

    /// Variables at or below the given nodes: variables are taken as they
    /// are, objects/folders are expanded recursively (properties skipped).
    func collectVariables(from nodes: [DraggableNodeInfo], maxDepth: Int = 5,
                          limit: Int = 2000) async -> [MonitorRequest] {
        var result: [MonitorRequest] = []
        var seen: Set<String> = []
        var queue: [(id: OPCUANodeId, name: String, depth: Int)] = []
        for node in nodes {
            if node.opcuaNodeClass == .variable {
                if seen.insert(node.nodeId.toString()).inserted {
                    result.append(MonitorRequest(nodeId: node.nodeId, displayName: node.displayName))
                }
            } else {
                queue.append((node.nodeId, node.displayName, 0))
            }
        }
        var head = 0
        while head < queue.count, result.count < limit {
            if Task.isCancelled { break }
            let (id, name, depth) = queue[head]
            head += 1
            guard let children = try? await opcuaService.browse(id, referenceType: OPCUANodeId(numericId: 33)) else { continue }
            for child in children where seen.insert(child.nodeId.toString()).inserted {
                let childName = child.displayName.isEmpty ? child.browseName : child.displayName
                switch child.nodeClass {
                case .variable:
                    // HasProperty (46) children are metadata, not data points.
                    if child.referenceTypeId != OPCUANodeId(numericId: 46) {
                        result.append(MonitorRequest(nodeId: child.nodeId, displayName: "\(name).\(childName)"))
                    }
                case .object where depth + 1 < maxDepth:
                    queue.append((child.nodeId, "\(name).\(childName)", depth + 1))
                default:
                    break
                }
                if result.count >= limit { break }
            }
        }
        return result
    }
}
