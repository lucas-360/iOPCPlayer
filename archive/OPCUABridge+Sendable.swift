///
//  OPCUABridge+Sendable.swift
//  OPC_player
//
//  Sendability conformances for the Objective-C++ bridge types so that
//  blocking client calls (browse / read / write) can run on a detached task
//  instead of freezing the MainActor.
//
//  Safety rationale:
//  * `OPCUAClient` serializes every call through the C++ layer's `mutex_`,
//    so concurrent invocation is well-defined.
//  * The remaining types (OPCNodeId, OPCBrowseResult, OPCReferenceDescription,
//    OPCDataValue, OPCNodeInfo, OPCVariant, …) are immutable data carriers in
//    our usage — once the bridge returns them we only read their properties,
//    never mutate. Hence `@unchecked Sendable` is a sound assertion.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import Foundation

extension OPCUAClient: @unchecked @retroactive Sendable {}
extension OPCNodeId: @unchecked @retroactive Sendable {}
extension OPCBrowseResult: @unchecked @retroactive Sendable {}
extension OPCReferenceDescription: @unchecked @retroactive Sendable {}
extension OPCDataValue: @unchecked @retroactive Sendable {}
extension OPCNodeInfo: @unchecked @retroactive Sendable {}
extension OPCVariant: @unchecked @retroactive Sendable {}
extension OPCStatusCode: @unchecked @retroactive Sendable {}
extension OPCLocalizedText: @unchecked @retroactive Sendable {}
extension OPCQualifiedName: @unchecked @retroactive Sendable {}
extension OPCMethodInfo: @unchecked @retroactive Sendable {}
extension OPCCallMethodResult: @unchecked @retroactive Sendable {}
// History events + monitoring parameters: history reads and event-monitor
// creation now run off the MainActor too (see the off-main methods in OPCUAService).
extension OPCEventNotification: @unchecked @retroactive Sendable {}
extension OPCMonitoringParameters: @unchecked @retroactive Sendable {}
