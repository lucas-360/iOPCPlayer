//
//  ProfessionalEditorSheets.swift
//  OPC_player
//
//  Sheet views for the Professional NodeSet Editor
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct NewProjectSheet: View {
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var name = "MyNodeSet"
    @State private var namespaceUri = "http://example.org/UA/MyNamespace/"
    @State private var version = "1.0.0"

    var body: some View {
        VStack(spacing: 20) {
            Text("Create New Project")
                .font(.title2)
                .fontWeight(.bold)

            Form {
                TextField("Project Name", text: $name)
                TextField("Namespace URI", text: $namespaceUri)
                TextField("Version", text: $version)
            }
            .formStyle(.grouped)
            .frame(width: 400)

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Create") {
                    // The discard question was asked before the sheet opened.
                    viewModel.createProject(name: name, namespaceUri: namespaceUri, version: version,
                                            discardingChanges: true)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                          || namespaceUri.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding()
        .frame(minWidth: 500, minHeight: 300)
    }
}

struct AdvancedExportSheet: View {
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var isExporting = false
    @State private var resultMessage: String?
    /// Findings of the last export (validation errors and export warnings).
    @State private var issues: [NodeSetExportResult.ExportWarning] = []
    @State private var pendingErrorExport: PendingExport?
    /// Embed the modeled elements so the file reopens losslessly.
    @AppStorage("nodeSetExport.embedProject") private var embedProject = true

    private struct PendingExport {
        let xml: String
        let url: URL
        let project: NodeSetProject
        let state: NodeSetProjectSnapshot
        let errors: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Export NodeSet")
                .font(.title2)
                .fontWeight(.bold)

            Text("Write the current model to a spec-conformant UANodeSet2.xml file.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Toggle("Include project data (reopens with all modeled elements)", isOn: $embedProject)
                .help("Structures, events, alarms, state machines, programs and interfaces are stored in the file's Extensions; other tools ignore them.")

            if let msg = resultMessage {
                Label(msg, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.callout)
            }

            if !issues.isEmpty {
                List(issues) { issue in
                    ExportIssueRow(issue: issue)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if let nodeId = issue.nodeId, viewModel.select(nodeId: nodeId) { dismiss() }
                        }
                }
                .frame(minHeight: 120)
            }

            Spacer()

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    exportXML()
                } label: {
                    if isExporting {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Exporting…") }
                    } else {
                        Text("Export to File…")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isExporting || viewModel.currentProject == nil)
            }
        }
        .padding()
        .frame(minWidth: 500, minHeight: 300)
        .confirmationDialog(
            "The NodeSet has errors",
            isPresented: Binding(get: { pendingErrorExport != nil }, set: { if !$0 { pendingErrorExport = nil } }),
            titleVisibility: .visible
        ) {
            Button("Export Anyway", role: .destructive) {
                if let pending = pendingErrorExport { write(pending) }
                pendingErrorExport = nil
            }
            Button("Cancel", role: .cancel) { pendingErrorExport = nil }
        } message: {
            Text("Tools such as the open62541 nodeset compiler will probably reject this file. See the list for details.")
        }
    }

    private func exportXML() {
        // Save dialog first, then build the XML off the main actor.
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.xml]
        panel.nameFieldStringValue = "\(viewModel.documentName).NodeSet2.xml"
        guard panel.runModal() == .OK, let url = panel.url,
              let project = viewModel.currentProject else { return }
        let state = project.snapshot()
        isExporting = true
        resultMessage = nil
        let embed = embedProject
        Task { @MainActor in
            defer { isExporting = false }
            // Let the spinner appear before the project is converted.
            await Task.yield()
            do {
                guard let result = try await viewModel.exportToXML(embeddingModel: embed) else { return }
                issues = result.warnings.filter { $0.severity != .info }
                let pending = PendingExport(xml: result.xml, url: url, project: project, state: state,
                                            errors: result.warnings.filter { $0.severity == .error }.count)
                if result.hasErrors {
                    pendingErrorExport = pending
                } else {
                    write(pending)
                }
            } catch is CancellationError {
                return
            } catch {
                viewModel.errorMessage = error.localizedDescription
                viewModel.showError = true
            }
        }
    }

    private func write(_ export: PendingExport) {
        do {
            try NodeSetDocumentGuard.write(export.xml, to: export.url)
            resultMessage = String(localized: "Saved to \(export.url.lastPathComponent)")
            // With the project data the file is a full save of the project.
            // Not when the project was replaced meanwhile (markSaved checks).
            if embedProject { viewModel.markSaved(export.state, of: export.project, url: export.url) }
        } catch {
            resultMessage = nil
            viewModel.errorMessage = error.localizedDescription
            viewModel.showError = true
        }
    }
}

/// One validation / export finding with severity icon and NodeId.
struct ExportIssueRow: View {
    let issue: NodeSetExportResult.ExportWarning

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .accessibilityLabel(Text(severityLabel))
            VStack(alignment: .leading, spacing: 2) {
                Text(issue.message)
                    .font(.callout)
                HStack(spacing: 6) {
                    if let nodeId = issue.nodeId {
                        Text(verbatim: nodeId)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if !issue.field.isEmpty {
                        Text(verbatim: issue.field)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private var icon: String {
        switch issue.severity {
        case .error: return "xmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }

    private var color: Color {
        switch issue.severity {
        case .error: return .red
        case .warning: return .orange
        case .info: return .blue
        }
    }

    private var severityLabel: String {
        switch issue.severity {
        case .error: return String(localized: "Error")
        case .warning: return String(localized: "Warning")
        case .info: return String(localized: "Information")
        }
    }
}

/// Companion specifications are dependencies: the file's model becomes a
/// RequiredModel, its namespace is added, and its types become choosable,
/// but none of its nodes are copied into (or exported with) the project.
struct CompanionSpecificationSheet: View {
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            Text("Add Companion Specification")
                .font(.title2)
                .fontWeight(.bold)

            Text("Choose the specification's NodeSet2.xml file. Its types can then be used in the project; its nodes are not copied into the model.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            List(CompanionSpecification.commonSpecs) { spec in
                let added = viewModel.currentProject?.dependencies.first { $0.modelUri == spec.namespaceUri }
                HStack {
                    VStack(alignment: .leading) {
                        Text(spec.name)
                            .fontWeight(.medium)
                        Text(spec.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Text("v\(spec.version)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)

                    if added?.isLoaded == true {
                        Label("Added", systemImage: "checkmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Button(added == nil ? "Choose File…" : "Load File…") {
                            addFromFile(suggested: spec.fileName, expectedModelUri: spec.namespaceUri)
                        }
                        .help("Select \(spec.fileName)")
                    }
                }
            }
            .frame(height: 300)

            HStack {
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Other Specification File…") {
                    addFromFile(suggested: nil, expectedModelUri: nil)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(minWidth: 600, minHeight: 450)
        .disabled(viewModel.currentProject == nil)
    }

    private func addFromFile(suggested fileName: String?, expectedModelUri: String?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.xml]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if let fileName { panel.nameFieldStringValue = fileName }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { @MainActor in
            if let dependency = await viewModel.addDependency(from: url, expectedModelUri: expectedModelUri) {
                ToastManager.postSuccess(String(localized: "Specification Added"),
                                         message: String(localized: "\(dependency.catalog.count) types and nodes of \(dependency.name) can be used now."))
            }
        }
    }
}

struct AdvancedValidationSheet: View {
    @Bindable var viewModel: ProfessionalNodeSetEditorViewModel
    /// Called with the selected item after a row was clicked (to switch the category).
    var onSelect: (ProfessionalNodeSetEditorViewModel.SelectedItem) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            Text("Validation Results")
                .font(.title2)
                .fontWeight(.bold)

            if viewModel.validationErrors.isEmpty {
                ContentUnavailableView(
                    "No Issues Found",
                    systemImage: "checkmark.circle.fill",
                    description: Text("The model passed all validation checks")
                )
            } else {
                // A click selects the affected element in the editor.
                List(viewModel.validationErrors) { error in
                    ExportIssueRow(issue: error.issue)
                        .contentShape(Rectangle())
                        .onTapGesture { show(error.nodeId) }
                        .help("Show in the editor")
                }
            }

            HStack {
                let errors = viewModel.validationErrors.filter { $0.severity == .error }.count
                if errors > 0 {
                    Text("\(errors) errors")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(minWidth: 500, minHeight: 400)
        // Esc closes as well; Return stays on the visible Close button.
        .background { EscapeDismissButton { dismiss() } }
    }

    private func show(_ nodeId: String?) {
        guard let nodeId, viewModel.select(nodeId: nodeId), let item = viewModel.selectedItem else { return }
        onSelect(item)
        dismiss()
    }
}
