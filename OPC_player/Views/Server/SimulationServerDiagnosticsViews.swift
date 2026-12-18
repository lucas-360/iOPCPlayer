//
//  SimulationServerDiagnosticsViews.swift
//  OPC_player
//
//  Rejected model elements and the server log of the embedded simulation
//  server, so load and startup problems can be understood in the app.
//
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit

/// Table of nodes / references the simulation server could not load.
struct SimulationLoadFailuresSheet: View {
    let failures: [SimServerLoadFailure]
    let warnings: [String]
    @Environment(\.dismiss) private var dismiss
    @State private var selection = Set<SimServerLoadFailure.ID>()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Rejected Model Elements")
                    .font(.headline)
                Spacer()
                Button {
                    copy(failures)
                } label: {
                    Label("Copy All", systemImage: "doc.on.doc")
                }
                .disabled(failures.isEmpty && warnings.isEmpty)
            }

            ForEach(warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if failures.isEmpty {
                ContentUnavailableView("Nothing was rejected", systemImage: "checkmark.circle")
            } else {
                Table(failures, selection: $selection) {
                    TableColumn("Kind") { f in
                        Text(f.isReference ? "Reference" : "Node")
                    }
                    .width(min: 60, ideal: 70, max: 90)
                    TableColumn("Node") { f in
                        Text(f.browseName.map { "\(f.nodeId)  \($0)" } ?? f.nodeId)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    .width(min: 140, ideal: 220)
                    TableColumn("Reference") { f in
                        Text(f.isReference ? "\(f.referenceType ?? "?") → \(f.target ?? "?")" : "")
                            .font(.caption.monospaced())
                    }
                    .width(min: 100, ideal: 200)
                    TableColumn("Reason") { f in
                        Text("\(f.message): \(OPCUAStatusCode(code: f.statusCode).explained)")
                            .font(.caption)
                            .help(OPCUAStatusCode(code: f.statusCode).explained)
                    }
                    .width(min: 200, ideal: 380)
                }
                .contextMenu(forSelectionType: SimServerLoadFailure.ID.self) { ids in
                    Button("Copy") { copy(failures.filter { ids.contains($0.id) }) }
                }
            }

            HStack {
                Text("\(failures.count) entries")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(minWidth: 640, idealWidth: 860, minHeight: 360, idealHeight: 520)
    }

    private func copy(_ items: [SimServerLoadFailure]) {
        let text = (warnings + items.map(\.line)).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// open62541's own log (sessions, secure channels, bind and model errors).
struct SimulationServerLogCard: View {
    let lines: [String]
    @State private var expanded = false

    var body: some View {
        GroupBox {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 6) {
                    if lines.isEmpty {
                        Text("No server messages yet.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 1) {
                                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                                        Text(line)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(color(for: line))
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .id(index)
                                    }
                                }
                            }
                            .frame(minHeight: 120, maxHeight: 260)
                            .onAppear { proxy.scrollTo(lines.count - 1, anchor: .bottom) }
                            // Not lines.count: once the ring is full the count stays constant.
                            .onChange(of: lines) { _, new in proxy.scrollTo(new.count - 1, anchor: .bottom) }
                        }
                        HStack {
                            Spacer()
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
                            } label: {
                                Label("Copy Log", systemImage: "doc.on.doc")
                            }
                            .controlSize(.small)
                        }
                    }
                }
                .padding(.top, 4)
            } label: {
                HStack {
                    Label("Server Log", systemImage: "text.alignleft")
                    if !lines.isEmpty {
                        Text("\(lines.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func color(for line: String) -> Color {
        if line.contains("error:") || line.contains("fatal:") { return .red }
        if line.contains("warning:") { return .orange }
        return .primary
    }
}
