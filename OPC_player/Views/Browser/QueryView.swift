//
//  QueryView.swift
//  OPC_player
//
//  OPC UA Query service (experimental): finds all instances of a type.
//  Many servers do not implement Query and return BadServiceUnsupported —
//  this is surfaced honestly to the user.
//
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct QueryView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(\.dismiss) private var dismiss

    @State private var typeId: String = "i=58"   // BaseObjectType
    @State private var includeSubtypes = true
    @State private var maxResults: Int = 1000
    @State private var running = false
    @State private var results: [OPCUANodeId] = []
    @State private var errorText: String?
    @State private var didRun = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "magnifyingglass.circle").foregroundStyle(.tint)
                Text("Query: Instances of Type").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }

            Text("Experimental: the OPC UA Query service is optional and many servers reject it with BadServiceUnsupported.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Form {
                LabeledContent("Type NodeId") {
                    TextField("Type NodeId", text: $typeId, prompt: Text("e.g. i=58 (BaseObjectType)"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
                Toggle("Include subtypes", isOn: $includeSubtypes)
                LabeledContent("Max results") {
                    Stepper(value: $maxResults, in: 10...10000, step: 10) {
                        Text("\(maxResults)").monospacedDigit()
                    }
                    .accessibilityLabel(Text("Max results"))
                    .accessibilityValue(Text(verbatim: "\(maxResults)"))
                }
                HStack {
                    Spacer()
                    Button(running ? "Querying…" : "Run Query") {
                        Task { await run() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(running || typeId.isEmpty || !viewModel.isConnected)
                }
            }
            .formStyle(.grouped)

            if let errorText {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.callout)
            } else if didRun {
                Text("\(results.count) instance(s)")
                    .font(.caption).foregroundStyle(.secondary)
                List(Array(results.enumerated()), id: \.offset) { _, nid in
                    Text(nid.toString())
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                }
                .frame(minHeight: 160)
            }

            Spacer()
        }
        .padding(20)
        .frame(minWidth: 560, minHeight: 540)
    }

    private func run() async {
        guard let parsed = OPCUANodeId.parse(typeId) else { errorText = String(localized: "Invalid NodeId"); return }
        running = true; errorText = nil; didRun = false
        do {
            results = try await viewModel.opcuaService.queryInstances(
                ofType: parsed, includeSubtypes: includeSubtypes, maxResults: UInt32(maxResults))
            didRun = true
        } catch {
            errorText = error.localizedDescription
        }
        running = false
    }
}
