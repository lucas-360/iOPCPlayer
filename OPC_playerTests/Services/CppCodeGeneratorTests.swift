//
//  CppCodeGeneratorTests.swift
//  OPC_playerTests
//
//  Identifier uniqueness and sanitizing, method callback linkage, creation
//  order and NodeId emission of the open62541 code generator.
//  Author: Lucas Abdulwahed
//

import XCTest
@testable import OPC_player

@MainActor
final class CppCodeGeneratorTests: XCTestCase {

    private func makeNode(_ nodeId: String, _ browseName: String, _ nodeClass: EditableNodeClass,
                          parent: String? = nil, dataType: String = "") -> EditableNode {
        let node = EditableNode(nodeId: nodeId, browseName: browseName,
                                displayName: browseName, nodeClass: nodeClass)
        if let parent {
            node.parentNodeId = parent
            node.references.append(EditableReference(referenceType: "HasComponent", isForward: false,
                                                      targetNodeId: parent))
        }
        node.dataType = dataType
        return node
    }

    private func allCode(_ result: CppCodeGeneratorResult) -> String {
        ([result.headerFile, result.sourceFile] + result.additionalFiles).map(\.content).joined(separator: "\n")
    }

    private func occurrences(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }

    // Same BrowseName on different nodes

    func test_sameBrowseName_onDifferentNodes_getsUniqueIdentifiers() {
        let set = EditableNodeSet(name: "Plant", namespaceUri: "urn:plant")
        set.nodes = [
            makeNode("ns=1;i=1", "1:Device1", .object),
            makeNode("ns=1;i=2", "1:Device2", .object),
            makeNode("ns=1;i=10", "1:Temperature", .variable, parent: "ns=1;i=1", dataType: "Double"),
            makeNode("ns=1;i=11", "1:Temperature", .variable, parent: "ns=1;i=2", dataType: "Double")
        ]

        let result = CppCodeGenerator().generate(from: set)
        let header = result.headerFile.content
        let source = result.sourceFile.content

        XCTAssertEqual(occurrences(of: "UA_NodeId NodeId_Temperature();", in: header), 1)
        XCTAssertEqual(occurrences(of: "UA_NodeId NodeId_Temperature_2();", in: header), 1)
        XCTAssertEqual(occurrences(of: "static UA_StatusCode createTemperature(UA_Server* server) {", in: source), 1)
        XCTAssertEqual(occurrences(of: "static UA_StatusCode createTemperature_2(UA_Server* server) {", in: source), 1)
        // Each identifier is bound to its own NodeId (namespace via the server mapping).
        XCTAssertTrue(source.contains("UA_NodeId NodeId_Temperature() {\n    return UA_NODEID_NUMERIC(nsIndex(1), 10);"))
        XCTAssertTrue(source.contains("UA_NodeId NodeId_Temperature_2() {\n    return UA_NODEID_NUMERIC(nsIndex(1), 11);"))
    }

    func test_identifiers_areDeterministic() {
        func header() -> String {
            let set = EditableNodeSet(name: "Plant", namespaceUri: "urn:plant")
            set.nodes = [makeNode("ns=1;i=1", "1:A", .object), makeNode("ns=1;i=2", "1:A", .object)]
            return CppCodeGenerator().generate(from: set).headerFile.content
                .split(separator: "\n").filter { !$0.hasPrefix("// Date:") }.joined(separator: "\n")
        }
        XCTAssertEqual(header(), header())
    }

    // Hostile BrowseNames / names

    func test_maliciousBrowseName_isNeutralized() {
        let set = EditableNodeSet(name: "../../evil model", namespaceUri: "urn:evil")
        let hostile = makeNode("ns=1;i=1", "1:x;}\nsystem(\"rm -rf /\");//", .object)
        hostile.displayName = "??/"
        hostile.nodeDescription = "*/ int injected = 1; /* trailing\\"
        set.nodes = [
            hostile,
            makeNode("ns=1;i=2", "1:Temperature (°C)", .variable, parent: "ns=1;i=1", dataType: "Double"),
            makeNode("ns=1;i=3", "1:class", .objectType),
            makeNode("ns=1;i=4", "1:1stSensor", .object),
            makeNode("ns=1;i=5", "1:UA_Server", .objectType)
        ]
        var config = CppCodeGeneratorConfiguration()
        config.namespaceName = "Opc Ua; int x"

        let result = CppCodeGenerator(configuration: config).generate(from: set)
        let code = allCode(result)

        // No raw injection outside escaped literals / neutralized comments.
        XCTAssertFalse(code.contains("system(\"rm"))
        XCTAssertFalse(code.contains("??/"), "Trigraph must be broken up")
        // The description may appear verbatim only inside a string literal;
        // in comments "*/" must be neutralized.
        for line in code.split(separator: "\n") where line.contains("int injected") {
            XCTAssertTrue(line.contains("UA_LOCALIZEDTEXT") || !line.contains("*/ int injected"),
                          "Comment breakout: \(line)")
        }
        XCTAssertTrue(code.contains("NodeId_x_system_rm_rf"))
        XCTAssertTrue(code.contains("NodeId_Temperature_C"))
        XCTAssertTrue(code.contains("class class_"), "Keyword gets a suffix")
        XCTAssertTrue(code.contains("NodeId_1stSensor"), "Leading digit gets an underscore prefix")
        XCTAssertTrue(code.contains("class UA_Server_"), "open62541 names are avoided")
        XCTAssertTrue(code.contains("namespace Opc_Ua_int_x {"))
        // No comment line may end in a backslash (line splice).
        for line in code.split(separator: "\n") where line.contains("//") || line.hasPrefix(" *") {
            XCTAssertFalse(line.hasSuffix("\\"), "Line splice in comment: \(line)")
        }
        // File names, header guards and CMake targets use the sanitized model name.
        XCTAssertEqual(result.headerFile.filename, "evil_model.hpp")
        XCTAssertTrue(result.headerFile.content.contains("#ifndef EVIL_MODEL_HPP"))
        XCTAssertTrue(result.cmakeFile?.content.contains("add_library(evil_model STATIC") == true)
        for file in [result.headerFile, result.sourceFile] + result.additionalFiles {
            XCTAssertFalse(file.filename.contains("/"))
        }
        // Only [A-Za-z0-9_] in every generated identifier-bearing declaration.
        let identifierLines = code.split(separator: "\n").filter {
            $0.hasPrefix("UA_NodeId NodeId_") || $0.hasPrefix("static UA_StatusCode create")
        }
        XCTAssertFalse(identifierLines.isEmpty)
        for line in identifierLines {
            let name = line.split(separator: " ").dropFirst(line.hasPrefix("static") ? 2 : 1).first ?? ""
            let identifier = name.prefix { $0 != "(" && $0 != ";" }
            XCTAssertTrue(identifier.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") },
                          "Unsafe identifier: \(identifier)")
        }
    }

    // Method callbacks link

    func test_methodCallbacks_haveHeaderPrototype_andExternalLinkage() {
        let set = EditableNodeSet(name: "Methods", namespaceUri: "urn:m")
        let method = makeNode("ns=1;i=20", "1:Start", .method, parent: "ns=1;i=1")
        method.inputArguments = [EditableArgument(name: "input", dataType: "Int32")]
        method.outputArguments = [EditableArgument(name: "ok", dataType: "Boolean")]
        set.nodes = [makeNode("ns=1;i=1", "1:Machine", .object), method]

        let result = CppCodeGenerator().generate(from: set)
        let methods = result.additionalFiles.first { $0.filename == "Methods_methods.cpp" }?.content ?? ""

        XCTAssertTrue(result.headerFile.content.contains("UA_StatusCode startMethodCallback("))
        XCTAssertTrue(result.sourceFile.content.contains("&startMethodCallback"))
        XCTAssertFalse(methods.contains("static UA_StatusCode"))
        XCTAssertTrue(methods.contains("UA_StatusCode startMethodCallback("))
        // An argument named like a callback parameter gets its own name.
        XCTAssertTrue(methods.contains("const UA_Int32 input_2 ="))
    }

    // Creation order and aggregated status

    func test_creationOrder_putsParentsBeforeChildren_andContinuesOnFailure() {
        let set = EditableNodeSet(name: "Order", namespaceUri: "urn:o")
        let child = makeNode("ns=1;i=30", "1:Child", .object, parent: "ns=1;i=31")
        let parent = makeNode("ns=1;i=31", "1:Parent", .object)
        let type = makeNode("ns=1;i=32", "1:MachineType", .objectType)
        parent.references.append(EditableReference(referenceType: "HasTypeDefinition", isForward: true,
                                                   targetNodeId: "ns=1;i=32"))
        set.nodes = [child, parent, type]

        let source = CppCodeGenerator().generate(from: set).sourceFile.content
        guard let typeIndex = source.range(of: "{\"ns=1;i=32\", &createMachineType, &finishMachineType,")?.lowerBound,
              let parentIndex = source.range(of: "{\"ns=1;i=31\", &createParent, &finishParent,")?.lowerBound,
              let childIndex = source.range(of: "{\"ns=1;i=30\", &createChild, &finishChild,")?.lowerBound else {
            return XCTFail("Creation table incomplete")
        }
        XCTAssertLessThan(typeIndex, parentIndex)
        XCTAssertLessThan(parentIndex, childIndex)
        XCTAssertTrue(source.contains("UA_StatusCode rc = creators[i].begin(server);"))
        XCTAssertFalse(source.contains("if (status != UA_STATUSCODE_GOOD) return status;"))
    }

    /// Offset of a node's row in the creators table.
    private func creationIndex(of nodeId: String, in source: String) -> String.Index? {
        source.range(of: "{\"\(nodeId)\", &create")?.lowerBound
    }

    func test_creationOrder_instanceDeclarations_withStandardOrRecursiveTypes_followTheirParent() throws {
        let set = EditableNodeSet(name: "Decl", namespaceUri: "urn:d")
        // DeviceType with a declaration of type BaseObjectType (i=58) that has a child.
        let deviceType = makeNode("ns=1;i=1", "1:DeviceType", .objectType)
        deviceType.references = [EditableReference(referenceType: "HasSubtype", isForward: false, targetNodeId: "i=58")]
        let parameterSet = makeNode("ns=1;i=2", "1:ParameterSet", .object, parent: "ns=1;i=1")
        parameterSet.references.append(EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=58"))
        let parameter = makeNode("ns=1;i=3", "1:Parameter", .variable, parent: "ns=1;i=2", dataType: "Double")
        parameter.references.append(EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=63"))
        // Self-recursive type: GroupType contains a Group of type GroupType.
        let groupType = makeNode("ns=1;i=10", "1:GroupType", .objectType)
        groupType.references = [EditableReference(referenceType: "HasSubtype", isForward: false, targetNodeId: "i=58")]
        let group = makeNode("ns=1;i=11", "1:Group", .object, parent: "ns=1;i=10")
        group.references.append(EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "ns=1;i=10"))
        let identifier = makeNode("ns=1;i=12", "1:Identifier", .variable, parent: "ns=1;i=11", dataType: "String")
        // An instance of DeviceType elsewhere comes after the type's declarations.
        let device = makeNode("ns=1;i=20", "1:Device", .object)
        device.references.append(EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "ns=1;i=1"))
        // Children listed first, so only the ordering can put them right.
        set.nodes = [device, identifier, parameter, group, parameterSet, groupType, deviceType]

        let source = CppCodeGenerator().generate(from: set).sourceFile.content
        let index = { (id: String) throws -> String.Index in
            try XCTUnwrap(self.creationIndex(of: id, in: source), "\(id) missing in the creators table")
        }

        XCTAssertLessThan(try index("ns=1;i=1"), try index("ns=1;i=2"))
        XCTAssertLessThan(try index("ns=1;i=2"), try index("ns=1;i=3"))
        XCTAssertLessThan(try index("ns=1;i=10"), try index("ns=1;i=11"))
        XCTAssertLessThan(try index("ns=1;i=11"), try index("ns=1;i=12"))
        XCTAssertLessThan(try index("ns=1;i=3"), try index("ns=1;i=20"), "Instances after their type's declarations")
    }

    func test_creationOrder_ofTheDINodeSet_putsEveryParentFirst() async throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Dependencies/open62541/deps/ua-nodeset/DI/Opc.Ua.Di.NodeSet2.xml")
        try XCTSkipUnless(FileManager.default.isReadableFile(atPath: url.path), "ua-nodeset dependency not readable")
        let parsed = try await NodeSetParser().parse(fileURL: url)
        let source = CppCodeGenerator().generate(from: EditableNodeSet.imported(from: parsed)).sourceFile.content

        var wrongOrder: [String] = []
        for node in parsed.nodes {
            guard let parent = node.parentNodeId,
                  let parentIndex = creationIndex(of: parent, in: source),
                  let childIndex = creationIndex(of: node.nodeId, in: source) else { continue }
            if childIndex < parentIndex { wrongOrder.append("\(node.nodeId) before \(parent)") }
        }
        XCTAssertTrue(wrongOrder.isEmpty, wrongOrder.prefix(10).joined(separator: ", "))
    }

    func test_arrayVariables_getArrayDimensionsMatchingTheValueRank() {
        let set = EditableNodeSet(name: "Arrays", namespaceUri: "urn:a")
        let names = makeNode("ns=1;i=1", "1:Names", .variable, dataType: "String")
        names.valueRank = 1
        names.arrayDimensions = "0"
        let matrix = makeNode("ns=1;i=2", "1:Matrix", .variable, dataType: "Double")
        matrix.valueRank = 2
        matrix.arrayDimensions = "3"
        let arrayType = makeNode("ns=1;i=3", "1:ListType", .variableType, dataType: "Int32")
        arrayType.valueRank = 1
        let scalar = makeNode("ns=1;i=4", "1:Scalar", .variable, dataType: "Double")
        set.nodes = [names, matrix, arrayType, scalar]

        let source = CppCodeGenerator().generate(from: set).sourceFile.content

        XCTAssertEqual(occurrences(of: "UA_UInt32 attrArrayDimensions[1] = {0U};", in: source), 2)
        XCTAssertTrue(source.contains("UA_UInt32 attrArrayDimensions[2] = {3U, 0U};"), "Missing dimensions are 0")
        XCTAssertEqual(occurrences(of: "attr.arrayDimensionsSize = 1;", in: source), 2)
        XCTAssertEqual(occurrences(of: "attr.arrayDimensionsSize = 2;", in: source), 1)
    }

    // GUID / ByteString NodeIds and literal escaping

    func test_guidAndByteStringNodeIds_useTheirIdentifierTypes() {
        let set = EditableNodeSet(name: "Ids", namespaceUri: "urn:i")
        set.nodes = [
            makeNode("ns=1;g=72962B91-FA75-4AE6-8D28-B404DC7DAF63", "1:G", .object),
            makeNode("ns=1;b=AQID", "1:B", .object)
        ]

        let source = CppCodeGenerator().generate(from: set).sourceFile.content

        XCTAssertTrue(source.contains("UA_NODEID_GUID(nsIndex(1), UA_Guid{0x72962B91U, 0xFA75U, 0x4AE6U, {0x8DU, 0x28U, 0xB4U, 0x04U, 0xDCU, 0x7DU, 0xAFU, 0x63U}})"))
        XCTAssertTrue(source.contains("UA_NODEIDTYPE_BYTESTRING"))
        XCTAssertTrue(source.contains("id.identifier.byteString.length = 3"))
        XCTAssertFalse(source.contains("const_cast<char*>(\"g="))
        XCTAssertFalse(source.contains("const_cast<char*>(\"b="))
    }

    // Namespaces are registered and mapped (ns=1 of a server is its own namespace)

    func test_allModelNamespaces_areRegistered_andNodeIdsUseTheMapping() {
        let set = EditableNodeSet(name: "Plant", namespaceUri: "urn:plant")
        set.addNamespace("urn:di")
        set.nodes = [makeNode("ns=1;i=10", "1:Pump", .object), makeNode("ns=2;i=20", "2:Device", .object)]

        let result = CppCodeGenerator().generate(from: set)
        let source = result.sourceFile.content

        XCTAssertTrue(source.contains("g_namespaceIndex[1] = UA_Server_addNamespace(server, \"urn:plant\");"))
        XCTAssertTrue(source.contains("g_namespaceIndex[2] = UA_Server_addNamespace(server, \"urn:di\");"))
        XCTAssertTrue(source.contains("UA_NODEID_NUMERIC(nsIndex(2), 20)"))
        XCTAssertTrue(source.contains("UA_QUALIFIEDNAME(nsIndex(1), const_cast<char*>(\"Pump\"))"))
        XCTAssertFalse(source.contains("UA_NODEID_NUMERIC(1, 10)"), "No hard-coded model namespace index")
    }

    func test_namespaceWithoutNodes_isReportedAsRequiredModel() {
        let set = EditableNodeSet(name: "Plant", namespaceUri: "urn:plant")
        set.addNamespace("http://opcfoundation.org/UA/DI/")
        let device = makeNode("ns=1;i=10", "1:Pump", .object)
        device.references.append(EditableReference(referenceType: "HasTypeDefinition", isForward: true,
                                                   targetNodeId: "ns=2;i=1002"))
        set.nodes = [device]

        let result = CppCodeGenerator().generate(from: set)

        XCTAssertTrue(result.sourceFile.content.contains("// Requires the model http://opcfoundation.org/UA/DI/"))
        XCTAssertTrue(result.warnings.contains { $0.contains("http://opcfoundation.org/UA/DI/") })
    }

    // Two-phase creation, reference phase, modelling rules

    func test_nodes_useTwoPhaseCreation_andFinishChildrenFirst() {
        let set = EditableNodeSet(name: "Analog", namespaceUri: "urn:a")
        let variable = makeNode("ns=1;i=10", "1:Level", .variable, dataType: "Double")
        variable.references.append(EditableReference(referenceType: "HasTypeDefinition", isForward: true,
                                                     targetNodeId: "i=2368"))  // AnalogItemType
        let range = makeNode("ns=1;i=11", "EURange", .variable, parent: "ns=1;i=10", dataType: "i=884")
        range.references = [EditableReference(referenceType: "HasProperty", isForward: false, targetNodeId: "ns=1;i=10")]
        set.nodes = [variable, range]

        let source = CppCodeGenerator().generate(from: set).sourceFile.content

        XCTAssertTrue(source.contains("UA_Server_addNode_begin("))
        XCTAssertTrue(source.contains("UA_NODECLASS_VARIABLE"))
        XCTAssertTrue(source.contains("return UA_Server_addNode_finish(server, UA_NODEID_NUMERIC(nsIndex(1), 11));"))
        XCTAssertTrue(source.contains("for (size_t i = count; i-- > 0;)"), "Finish in reverse order (children first)")
        // Unprefixed BrowseName = namespace 0 (NodeSet semantics), as clients expect.
        XCTAssertTrue(source.contains("UA_QUALIFIEDNAME(0, const_cast<char*>(\"EURange\"))"))
        XCTAssertFalse(source.contains("UA_Server_addVariableNode(\n        server,\n        UA_NODEID_NUMERIC(nsIndex(1), 11)"))
    }

    func test_modellingRule_andExtraReferences_areAddedInReferencePhase() {
        let set = EditableNodeSet(name: "Types", namespaceUri: "urn:t")
        let pumpType = makeNode("ns=1;i=1", "1:PumpType", .objectType)
        pumpType.references = [EditableReference(referenceType: "HasSubtype", isForward: false, targetNodeId: "i=58")]
        let speed = makeNode("ns=1;i=2", "1:Speed", .variable, parent: "ns=1;i=1", dataType: "Double")
        speed.modellingRule = .mandatory
        let folderA = makeNode("ns=1;i=3", "1:A", .object)
        let folderB = makeNode("ns=1;i=4", "1:B", .object)
        let shared = makeNode("ns=1;i=5", "1:Shared", .object)
        shared.references = [
            EditableReference(referenceType: "Organizes", isForward: false, targetNodeId: "ns=1;i=3"),
            EditableReference(referenceType: "Organizes", isForward: false, targetNodeId: "ns=1;i=4")
        ]
        // The same reference stated from both sides is added once.
        folderB.references.append(EditableReference(referenceType: "Organizes", isForward: true, targetNodeId: "ns=1;i=5"))
        set.nodes = [pumpType, speed, folderA, folderB, shared]

        let source = CppCodeGenerator().generate(from: set).sourceFile.content

        XCTAssertTrue(source.contains("UA_NODEID_NUMERIC(nsIndex(1), 2), UA_NODEID_NUMERIC(0, 37), UA_NODEID_NUMERIC(0, 78)"),
                      "HasModellingRule Mandatory for the instance declaration")
        XCTAssertEqual(occurrences(of: "UA_NODEID_NUMERIC(nsIndex(1), 4), UA_NODEID_NUMERIC(0, 35), UA_NODEID_NUMERIC(nsIndex(1), 5)", in: source), 1,
                       "Second Organizes parent added exactly once")
        XCTAssertFalse(source.contains("UA_NODEID_NUMERIC(nsIndex(1), 3), UA_NODEID_NUMERIC(0, 35), UA_NODEID_NUMERIC(nsIndex(1), 5)"),
                       "The placement reference is created by addNode_begin, not again")
        XCTAssertFalse(source.contains("UA_NODEID_NUMERIC(0, 58), UA_NODEID_NUMERIC(0, 45)"), "Subtype comes from addNode_begin")
        // References are added between phase 1 and the finish phase.
        let phase2 = source.range(of: "addModelReferences(server, &failed, &firstError);")?.lowerBound
        let phase3 = source.range(of: "for (size_t i = count; i-- > 0;)")?.lowerBound
        XCTAssertNotNil(phase2)
        if let phase2, let phase3 { XCTAssertLessThan(phase2, phase3) }
    }

    func test_encodingObject_isNotPlacedViaHasEncoding() {
        let set = EditableNodeSet(name: "Enc", namespaceUri: "urn:e")
        let dataType = makeNode("ns=1;i=1", "1:Point", .dataType)
        dataType.structureFields = [StructureField(name: "X", dataType: "Double")]
        let encoding = makeNode("ns=1;i=2", "Default Binary", .object)
        encoding.references = [
            EditableReference(referenceType: "HasEncoding", isForward: false, targetNodeId: "ns=1;i=1"),
            EditableReference(referenceType: "HasTypeDefinition", isForward: true, targetNodeId: "i=76")
        ]
        set.nodes = [dataType, encoding]

        let source = CppCodeGenerator().generate(from: set).sourceFile.content

        XCTAssertTrue(source.contains("        UA_NODECLASS_OBJECT,\n        UA_NODEID_NUMERIC(nsIndex(1), 2),\n        UA_NODEID_NULL,\n        UA_NODEID_NULL,"),
                      "Encoding objects have no hierarchical parent")
        XCTAssertTrue(source.contains("UA_NODEID_NUMERIC(nsIndex(1), 1), UA_NODEID_NUMERIC(0, 38), UA_NODEID_NUMERIC(nsIndex(1), 2)"),
                      "HasEncoding is added as a reference")
    }

    func test_unplacedNodes_goBelowObjectsWithOrganizes() {
        let set = EditableNodeSet(name: "Flat", namespaceUri: "urn:f")
        set.nodes = [makeNode("ns=1;i=1", "1:Level", .variable, dataType: "Double")]

        let source = CppCodeGenerator().generate(from: set).sourceFile.content

        XCTAssertTrue(source.contains("        UA_NODEID_NUMERIC(nsIndex(1), 1),\n        UA_NODEID_NUMERIC(0, UA_NS0ID_OBJECTSFOLDER),\n        UA_NODEID_NUMERIC(0, UA_NS0ID_ORGANIZES),"),
                      "Same fallback as the simulation server")
    }

    func test_unplacedMethod_goesBelowObjectsWithHasComponent() {
        let set = EditableNodeSet(name: "Flat", namespaceUri: "urn:f")
        set.nodes = [makeNode("ns=1;i=5", "1:Reset", .method)]

        let source = CppCodeGenerator().generate(from: set).sourceFile.content

        // open62541's Call rejects a method not linked by HasComponent.
        XCTAssertTrue(source.contains("        UA_NODEID_NUMERIC(nsIndex(1), 5),\n        UA_NODEID_NUMERIC(0, UA_NS0ID_OBJECTSFOLDER),\n        UA_NODEID_NUMERIC(0, UA_NS0ID_HASCOMPONENT),"),
                      "Same fallback as the XML export")
    }

    func test_modeledMethodArguments_keepTheirNodeIds() {
        let set = EditableNodeSet(name: "Args", namespaceUri: "urn:a")
        let method = makeNode("ns=1;i=20", "1:Start", .method, parent: "ns=1;i=1")
        method.inputArguments = [EditableArgument(name: "speed", dataType: "Double")]
        method.outputArguments = [EditableArgument(name: "ok", dataType: "Boolean")]
        let input = makeNode("ns=1;i=21", "InputArguments", .variable, dataType: "i=296")
        input.references = [EditableReference(referenceType: "HasProperty", isForward: false, targetNodeId: "ns=1;i=20")]
        set.nodes = [makeNode("ns=1;i=1", "1:Machine", .object), method, input]

        let source = CppCodeGenerator().generate(from: set).sourceFile.content

        XCTAssertTrue(source.contains("server, UA_NODEID_NUMERIC(nsIndex(1), 21), UA_NODEID_NUMERIC(nsIndex(1), 20),"),
                      "The modeled InputArguments NodeId is created before the method is finished")
        XCTAssertEqual(occurrences(of: "UA_QUALIFIEDNAME(0, const_cast<char*>(\"InputArguments\"))", in: source), 1)
        XCTAssertFalse(source.contains("\"OutputArguments\"))"), "Unmodeled ones are left to addMethodNode_finish")
        XCTAssertFalse(source.contains("static UA_StatusCode createInputArguments"), "Not created as a separate node")
    }

    func test_customNonHierarchicalReference_isNotUsedAsPlacement() {
        let set = EditableNodeSet(name: "Refs", namespaceUri: "urn:r")
        let refType = makeNode("ns=1;i=1", "1:Feeds", .referenceType)
        refType.references = [EditableReference(referenceType: "HasSubtype", isForward: false, targetNodeId: "i=32")]
        let parent = makeNode("ns=1;i=2", "1:Line", .object)
        let child = makeNode("ns=1;i=3", "1:Tank", .object)
        child.references = [
            EditableReference(referenceType: "ns=1;i=1", isForward: false, targetNodeId: "ns=1;i=2"),
            EditableReference(referenceType: "HasComponent", isForward: false, targetNodeId: "ns=1;i=2")
        ]
        set.nodes = [refType, parent, child]

        let source = CppCodeGenerator().generate(from: set).sourceFile.content

        XCTAssertTrue(source.contains("        UA_NODEID_NUMERIC(nsIndex(1), 3),\n        UA_NODEID_NUMERIC(nsIndex(1), 2),\n        UA_NODEID_NUMERIC(0, 47),"),
                      "HasComponent places the node")
        XCTAssertTrue(source.contains("UA_NODEID_NUMERIC(nsIndex(1), 2), UA_NODEID_NUMERIC(nsIndex(1), 1), UA_NODEID_NUMERIC(nsIndex(1), 3)"),
                      "The custom reference is added afterwards")
    }

    // Enumerations

    func test_importedEnumValuesProperty_getsItsValue() async throws {
        let xml = """
        <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd" xmlns:uax="http://opcfoundation.org/UA/2008/02/Types.xsd">
          <NamespaceUris><Uri>urn:e</Uri></NamespaceUris>
          <UADataType NodeId="ns=1;i=10" BrowseName="1:Mode">
            <DisplayName>Mode</DisplayName>
            <References>
              <Reference ReferenceType="i=45" IsForward="false">i=29</Reference>
              <Reference ReferenceType="i=46">ns=1;i=11</Reference>
            </References>
            <Definition Name="1:Mode"><Field Name="Off" Value="0" /><Field Name="On" Value="10" /></Definition>
          </UADataType>
          <UAVariable NodeId="ns=1;i=11" BrowseName="EnumValues" ParentNodeId="ns=1;i=10" DataType="i=7594" ValueRank="1">
            <DisplayName>EnumValues</DisplayName>
            <References><Reference ReferenceType="i=46" IsForward="false">ns=1;i=10</Reference></References>
          </UAVariable>
        </UANodeSet>
        """
        let set = EditableNodeSet.imported(from: try await NodeSetParser().parse(xmlString: xml))

        let source = CppCodeGenerator().generate(from: set).sourceFile.content

        XCTAssertTrue(source.contains("UA_TYPES_ENUMVALUETYPE"))
        XCTAssertTrue(source.contains("const_cast<char*>(\"On\")"))
        XCTAssertTrue(source.contains("attrEnumValues[1].value = 10LL;"))
        XCTAssertTrue(source.contains("UA_Variant_setArray(&attr.value, attrEnumValues, 2"))
    }

    func test_nonContiguousEnum_getsEnumValues_contiguousGetsEnumStrings() {
        let set = EditableNodeSet(name: "Enums", namespaceUri: "urn:e")
        let gaps = makeNode("ns=1;i=1", "1:Gaps", .dataType)
        gaps.enumValues = [EnumValueEntry(name: "Off", value: 0), EnumValueEntry(name: "On", value: 10)]
        let plain = makeNode("ns=1;i=2", "1:Plain", .dataType)
        plain.enumValues = [EnumValueEntry(name: "A", value: 0), EnumValueEntry(name: "B", value: 1)]
        set.nodes = [gaps, plain]

        let source = CppCodeGenerator().generate(from: set).sourceFile.content

        XCTAssertTrue(source.contains("UA_QUALIFIEDNAME(0, const_cast<char*>(\"EnumValues\"))"))
        XCTAssertTrue(source.contains("UA_QUALIFIEDNAME(0, const_cast<char*>(\"EnumStrings\"))"))
    }

    func test_importedEnumStrings_ofNonContiguousEnum_isReplacedByEnumValues() async throws {
        let xml = """
        <UANodeSet xmlns="http://opcfoundation.org/UA/2011/03/UANodeSet.xsd" xmlns:uax="http://opcfoundation.org/UA/2008/02/Types.xsd">
          <NamespaceUris><Uri>urn:e</Uri></NamespaceUris>
          <UADataType NodeId="ns=1;i=10" BrowseName="1:Mode">
            <DisplayName>Mode</DisplayName>
            <References>
              <Reference ReferenceType="i=45" IsForward="false">i=29</Reference>
              <Reference ReferenceType="i=46">ns=1;i=11</Reference>
            </References>
            <Definition Name="1:Mode"><Field Name="Off" Value="0" /><Field Name="On" Value="1" /></Definition>
          </UADataType>
          <UAVariable NodeId="ns=1;i=11" BrowseName="EnumStrings" ParentNodeId="ns=1;i=10" DataType="LocalizedText" ValueRank="1">
            <DisplayName>EnumStrings</DisplayName>
            <References><Reference ReferenceType="i=46" IsForward="false">ns=1;i=10</Reference></References>
          </UAVariable>
        </UANodeSet>
        """
        let set = EditableNodeSet.imported(from: try await NodeSetParser().parse(xmlString: xml))
        // The user gives "On" the value 5: EnumStrings can no longer express it.
        let mode = try XCTUnwrap(set.nodes.first { $0.nodeId == "ns=1;i=10" })
        mode.enumValues[1].value = 5

        let result = CppCodeGenerator().generate(from: set)
        let source = result.sourceFile.content

        XCTAssertFalse(source.contains("UA_QUALIFIEDNAME(0, const_cast<char*>(\"EnumStrings\"))"))
        XCTAssertNil(creationIndex(of: "ns=1;i=11", in: source), "The stale EnumStrings node is not created")
        XCTAssertTrue(source.contains("UA_QUALIFIEDNAME(0, const_cast<char*>(\"EnumValues\"))"))
        XCTAssertTrue(source.contains("attrEnumValues[1].value = 5LL;") || source.contains("pattrEnumValues[1].value = 5LL;"))
        XCTAssertFalse(source.contains("ns=1;i=11"), "No reference to the dropped node")
        XCTAssertTrue(result.warnings.contains { $0.contains("EnumValues") })
    }

    // Honest targets

    func test_noUnsupportedSdkCode_isGenerated() {
        let set = EditableNodeSet(name: "Plain", namespaceUri: "urn:p")
        set.nodes = [makeNode("ns=1;i=1", "1:A", .object)]
        let code = allCode(CppCodeGenerator().generate(from: set))
        XCTAssertFalse(code.contains("uaservercpp"))
        XCTAssertFalse(code.contains("uabase"))
        XCTAssertFalse(code.contains("TODO: Implement for"))
    }

    // Re-export keeps user-edited files

    func test_reExport_keepsEditedMethodAndMainFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cppwriter-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }

        let set = EditableNodeSet(name: "Plant", namespaceUri: "urn:plant")
        let method = makeNode("ns=1;i=20", "1:Start", .method, parent: "ns=1;i=1")
        set.nodes = [makeNode("ns=1;i=1", "1:Machine", .object), method]
        let first = CppCodeGenerator().generate(from: set)
        XCTAssertEqual(try CppBundleWriter.write(first, to: folder).keptUserFiles.count, 0)

        let methodsURL = folder.appendingPathComponent("Plant_methods.cpp")
        let mainURL = folder.appendingPathComponent("main.cpp")
        try "// my implementation\n".write(to: methodsURL, atomically: true, encoding: .utf8)
        try "// my main\n".write(to: mainURL, atomically: true, encoding: .utf8)

        // New method in the model, export again into the same folder.
        set.nodes.append(makeNode("ns=1;i=21", "1:Stop", .method, parent: "ns=1;i=1"))
        let report = try CppBundleWriter.write(CppCodeGenerator().generate(from: set), to: folder)

        XCTAssertEqual(try String(contentsOf: methodsURL, encoding: .utf8), "// my implementation\n")
        XCTAssertEqual(try String(contentsOf: mainURL, encoding: .utf8), "// my main\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: methodsURL.path + ".generated"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mainURL.path + ".generated"))
        XCTAssertTrue(report.missingCallbacks.contains("stopMethodCallback"))
        XCTAssertTrue(try String(contentsOf: folder.appendingPathComponent("Plant.cpp"), encoding: .utf8).contains("createStop"),
                      "Generated files are updated")
    }

    func test_reExport_withoutEdits_updatesUserFilesInPlace() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cppwriter-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }

        let set = EditableNodeSet(name: "Plant", namespaceUri: "urn:plant")
        set.nodes = [makeNode("ns=1;i=1", "1:Machine", .object), makeNode("ns=1;i=20", "1:Start", .method, parent: "ns=1;i=1")]
        _ = try CppBundleWriter.write(CppCodeGenerator().generate(from: set), to: folder)

        // Unchanged model: nothing to keep, no side copies.
        let again = try CppBundleWriter.write(CppCodeGenerator().generate(from: set), to: folder)
        XCTAssertTrue(again.keptUserFiles.isEmpty)

        // New method: the untouched method file is updated with its stub.
        set.nodes.append(makeNode("ns=1;i=21", "1:Stop", .method, parent: "ns=1;i=1"))
        let report = try CppBundleWriter.write(CppCodeGenerator().generate(from: set), to: folder)

        let methodsURL = folder.appendingPathComponent("Plant_methods.cpp")
        XCTAssertTrue(report.keptUserFiles.isEmpty)
        XCTAssertTrue(report.missingCallbacks.isEmpty)
        XCTAssertTrue(try String(contentsOf: methodsURL, encoding: .utf8).contains("UA_StatusCode stopMethodCallback("))
        XCTAssertFalse(FileManager.default.fileExists(atPath: methodsURL.path + ".generated"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("main.cpp.generated").path))
    }

    func test_reExport_keepsEditedCMakeLists_andUpdatesAnUneditedOne() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cppwriter-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }

        let set = EditableNodeSet(name: "Plant", namespaceUri: "urn:plant")
        set.nodes = [makeNode("ns=1;i=1", "1:Machine", .object), makeNode("ns=1;i=20", "1:Start", .method, parent: "ns=1;i=1")]
        _ = try CppBundleWriter.write(CppCodeGenerator().generate(from: set), to: folder)
        let cmakeURL = folder.appendingPathComponent("CMakeLists.txt")
        let written = try String(contentsOf: cmakeURL, encoding: .utf8)
        XCTAssertTrue(written.contains("\n# iOPCPlayer-Checksum: "), "CMake comment syntax, not //")
        XCTAssertFalse(written.contains("// iOPCPlayer-Checksum"))
        XCTAssertTrue(CppBundleWriter.isUntouched(written, filename: "CMakeLists.txt"))

        // Unchanged model: identical content (no timestamp), nothing kept aside.
        let again = try CppBundleWriter.write(CppCodeGenerator().generate(from: set), to: folder)
        XCTAssertTrue(again.keptUserFiles.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cmakeURL.path + ".generated"))

        // Edited by the user: kept, the new version goes next to it.
        let edited = written.replacingOccurrences(of: "cmake_minimum_required", with: "add_subdirectory(extra)\ncmake_minimum_required")
        try edited.write(to: cmakeURL, atomically: true, encoding: .utf8)
        set.nodes.append(makeNode("ns=1;i=21", "1:Stop", .method, parent: "ns=1;i=1"))
        let report = try CppBundleWriter.write(CppCodeGenerator().generate(from: set), to: folder)
        XCTAssertEqual(try String(contentsOf: cmakeURL, encoding: .utf8), edited)
        XCTAssertTrue(report.keptUserFiles.contains { $0.file == "CMakeLists.txt" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: cmakeURL.path + ".generated"))
    }

    func test_export_intoAnExistingProject_neverReplacesItsOwnFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cppwriter-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // The user's own CMake project and a header that happens to share the name.
        let ownCMake = "cmake_minimum_required(VERSION 3.20)\nproject(Mine)\n"
        let ownHeader = "#pragma once\nint mine();\n"
        try ownCMake.write(to: folder.appendingPathComponent("CMakeLists.txt"), atomically: true, encoding: .utf8)
        try ownHeader.write(to: folder.appendingPathComponent("Plant.hpp"), atomically: true, encoding: .utf8)

        let set = EditableNodeSet(name: "Plant", namespaceUri: "urn:plant")
        set.nodes = [makeNode("ns=1;i=1", "1:Machine", .object)]
        let report = try CppBundleWriter.write(CppCodeGenerator().generate(from: set), to: folder)

        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("CMakeLists.txt"), encoding: .utf8), ownCMake)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("Plant.hpp"), encoding: .utf8), ownHeader)
        XCTAssertEqual(Set(report.keptUserFiles.map(\.file)), ["CMakeLists.txt", "Plant.hpp"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Plant.hpp.generated").path))

        // A header written by an earlier export is ours and is updated.
        XCTAssertTrue(try String(contentsOf: folder.appendingPathComponent("Plant.cpp"), encoding: .utf8)
            .contains(CppBundleWriter.generatorMarker))
        set.nodes.append(makeNode("ns=1;i=2", "1:Second", .object))
        let second = try CppBundleWriter.write(CppCodeGenerator().generate(from: set), to: folder)
        XCTAssertTrue(second.written.contains("Plant.cpp"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Plant.cpp.generated").path))
    }

    // Preview of large generated files

    func test_preview_keepsSmallFilesWhole() {
        let content = "line 1\nline 2\n"
        let preview = CppPreviewText(content)
        XCTAssertEqual(preview.text, content)
        XCTAssertFalse(preview.isTruncated)
    }

    func test_preview_cutsLargeFilesAtACompleteLine() {
        let content = (1...50).map { "line \($0)" }.joined(separator: "\n")
        let byLines = CppPreviewText(content, maxLines: 10, maxCharacters: 10_000)
        XCTAssertTrue(byLines.isTruncated)
        XCTAssertEqual(byLines.text.split(separator: "\n").count, 10)
        XCTAssertTrue(byLines.text.hasSuffix("line 10\n"))

        let byCharacters = CppPreviewText(content, maxLines: 1000, maxCharacters: 30)
        XCTAssertTrue(byCharacters.isTruncated)
        XCTAssertLessThanOrEqual(byCharacters.text.count, 30)
        XCTAssertTrue(byCharacters.text.hasSuffix("\n"), "Cut after the last complete line")

        let oneLongLine = String(repeating: "x", count: 100)
        let cut = CppPreviewText(oneLongLine, maxLines: 10, maxCharacters: 40)
        XCTAssertTrue(cut.isTruncated)
        XCTAssertEqual(cut.text.count, 40)
    }
}
