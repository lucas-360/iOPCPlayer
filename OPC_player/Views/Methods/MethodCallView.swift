//
//  MethodCallView.swift
//  OPC_player
//
//  View for calling OPC UA methods with input arguments
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct MethodCallView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(\.dismiss) private var dismiss
    /// When true, a title bar with close button is shown (used when presented as a sheet).
    var isSheet: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if isSheet {
                sheetHeader
                Divider()
            }

            // Only the method of the selected node; a method left over from
            // an earlier selection is never shown (or called).
            if let method = viewModel.methodVM.methodForSelection {
                // Inline usage sits inside the detail view's ScrollView already.
                if isSheet {
                    ScrollView {
                        form(method)
                            .padding(.trailing, DesignTokens.Spacing.sm)
                    }
                } else {
                    form(method)
                }
            } else if let node = viewModel.selectedNode, node.nodeClass == .method {
                loadingOrErrorView(node)
            } else {
                noMethodSelectedView
            }
        }
        .padding()
        .background(Color.secondary.opacity(0.05))
        .clipShape(.rect(cornerRadius: 8))
    }

    private func form(_ method: OPCUAMethodInfo) -> some View {
        MethodCallForm(method: method,
                       session: viewModel.methodVM.session,
                       service: viewModel.opcuaService,
                       context: viewModel.methodVM.contextName)
    }

    // Sheet Header

    private var sheetHeader: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            ZStack {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.sm)
                    .fill(Color.orange.opacity(0.12))
                    .frame(width: 36, height: 36)

                Image(systemName: "function")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.orange)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Call Method")
                    .font(.headline)
                if let method = viewModel.methodVM.methodForSelection {
                    Text(method.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button("Done") {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
    }

    // Loading/Error Views

    private func loadingOrErrorView(_ node: BrowseTreeNode) -> some View {
        HStack {
            Spacer()
            if let error = viewModel.methodVM.loadError(for: node.nodeId) {
                VStack(spacing: DesignTokens.Spacing.sm) {
                    Label("Failed to load method information", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Try Again") {
                        Task { await viewModel.browseVM.loadMethodInfo(for: node) }
                    }
                    .controlSize(.small)
                }
            } else if viewModel.methodVM.isLoading(node.nodeId) {
                ProgressView("Loading method info…")
            } else if let error = viewModel.browseVM.infoLoadError(for: node) {
                // The attribute read failed, so the arguments were never requested.
                VStack(spacing: DesignTokens.Spacing.sm) {
                    Label("Failed to load method information", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Try Again") {
                        Task { await viewModel.browseVM.loadMethodInfo(for: node) }
                    }
                    .controlSize(.small)
                }
            } else if viewModel.browseVM.isLoadingDetails(for: node) {
                // Attributes are still being read; the arguments follow.
                ProgressView("Loading method info…")
            } else {
                Button("Load Method Arguments") {
                    Task { await viewModel.browseVM.loadMethodInfo(for: node) }
                }
                .controlSize(.small)
                .help("Read the input and output arguments of this method")
            }
            Spacer()
        }
    }

    private var noMethodSelectedView: some View {
        HStack {
            Spacer()
            VStack(spacing: 8) {
                Image(systemName: "function")
                    .font(.title)
                    .foregroundStyle(.secondary)
                Text("Select a method node to call it")
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

#Preview("Embedded") {
    MethodCallView()
        .environment(MainViewModel())
}

#Preview("Sheet") {
    MethodCallView(isSheet: true)
        .environment(MainViewModel())
        .frame(minWidth: 520, minHeight: 420)
}
