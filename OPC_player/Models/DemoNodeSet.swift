//
//  DemoNodeSet.swift
//  OPC_player
//
//  Self-contained sample model for the embedded simulation server. Lets a new
//  user (or an App Review tester) get a live, browsable OPC UA server with
//  animated values in one click — no external server, file or credentials.
//
//  Author: Lucas Abdulwahed
//

import Foundation

extension EditableNodeSet {
    /// A small ready-to-run model: a "DemoDevice" object holding a handful of
    /// scalar variables that the server animates on its tick (counter, sine,
    /// temperature with history, toggle), a static label and an alarm that
    /// the event simulation switches on and off. Mirrors the reference
    /// structure the editor produces so it loads into the server without warnings.
    static func demo() -> EditableNodeSet {
        let set = EditableNodeSet(
            name: "iOPCPlayer Demo",
            namespaceUri: "http://lucasapps.com/iOPCPlayer/Demo/",
            version: "1.0.0"
        )

        let deviceId = "ns=1;i=1000"
        let device = EditableNode(
            nodeId: deviceId,
            browseName: "1:DemoDevice",
            displayName: "Demo Device",
            nodeClass: .object
        )
        device.nodeDescription = "Sample device exposed by the embedded simulation server."
        device.parentNodeId = "i=85" // Objects folder
        device.eventNotifier = 1     // SubscribeToEvents: the alarm below reports here
        device.references = [
            EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=58"), // BaseObjectType
            EditableReference(referenceType: "Organizes", isForward: false, targetNodeId: "i=85")
        ]
        set.addNode(device)

        var nextId = 1001
        @discardableResult
        func addVariable(_ name: String, dataType: String, value: String,
                         description: String, writable: Bool = false) -> EditableNode {
            let node = EditableNode(
                nodeId: "ns=1;i=\(nextId)",
                browseName: "1:\(name)",
                displayName: name,
                nodeClass: .variable
            )
            node.nodeDescription = description
            node.dataType = dataType
            node.value = value
            node.accessLevel = writable ? 3 : 1 // CurrentRead (+ CurrentWrite)
            node.userAccessLevel = node.accessLevel
            node.parentNodeId = deviceId
            node.references = [
                EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=63"), // BaseDataVariableType
                EditableReference(referenceType: "HasComponent", isForward: false, targetNodeId: deviceId)
            ]
            set.addNode(node)
            nextId += 1
            return node
        }

        // The texts describe what the simulation tick actually produces.
        addVariable("Counter", dataType: "Int32", value: "0",
                    description: "Counter that increments on every simulation tick.")
        addVariable("Sine", dataType: "Double", value: "0",
                    description: "Sine wave between -1 and 1.")
        let temperature = addVariable("Temperature", dataType: "Double", value: "21.0",
                                      description: "Simulated temperature swinging around 21 °C (about 19 to 23 °C). The server keeps its history.")
        temperature.historizing = true
        addVariable("Switch", dataType: "Boolean", value: "false",
                    description: "Boolean that toggles on every tick until a client writes it; then it keeps the written value.",
                    writable: true)
        addVariable("Label", dataType: "String", value: "iOPCPlayer Demo",
                    description: "Static text label.", writable: true)

        let alarm = EditableNode(
            nodeId: "ns=1;i=\(nextId)",
            browseName: "1:OverTemperatureAlarm",
            displayName: "Over Temperature Alarm",
            nodeClass: .object
        )
        alarm.nodeDescription = "Alarm condition that becomes active and inactive while “Generate events and alarms” is on; acknowledge and confirm it from the Events view."
        alarm.parentNodeId = deviceId
        alarm.references = [
            EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=2915"), // AlarmConditionType
            EditableReference(referenceType: "HasComponent", isForward: false, targetNodeId: deviceId)
        ]
        set.addNode(alarm)

        // Reseed so any node added later gets an id past the demo's fixed ones.
        set.reseedNodeIdCounter()
        return set
    }
}
