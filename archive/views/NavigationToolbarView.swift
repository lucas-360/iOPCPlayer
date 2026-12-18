//
//  NavigationToolbarView.swift
//  OPC_player
//
//  Navigation toolbar with back/forward, breadcrumbs, and quick actions
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct NavigationToolbarView: View {
    @Environment(MainViewModel.self) private var viewModel
    @State private var showClearFavoritesConfirmation = false

    var body: some View {
        VStack(spacing: 0) {
            // Main toolbar
            HStack(spacing: 12) {
                // Back/Forward buttons
                navigationButtons

                Divider()
                    .frame(height: 20)

                // Breadcrumb path
                breadcrumbPath

                Spacer()

                // Quick actions
                quickActions
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)

            Divider()
        }
        .confirmationDialog(
            "Delete all favorites?",
            isPresented: $showClearFavoritesConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear All Favorites", role: .destructive) {
                viewModel.clearAllFavorites()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(viewModel.favoriteNodes.count) favorites will be removed. This can't be undone.")
        }
    }

    // Navigation Buttons

    private var navigationButtons: some View {
        HStack(spacing: 4) {
            Button {
                Task { await viewModel.goBack() }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .medium))
            }
            .buttonStyle(.borderless)
            .disabled(!viewModel.canGoBack)
            .help("Go Back (⌘[)")
            .accessibilityLabel(Text("Go Back"))

            Button {
                Task { await viewModel.goForward() }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .medium))
            }
            .buttonStyle(.borderless)
            .disabled(!viewModel.canGoForward)
            .help("Go Forward (⌘])")
            .accessibilityLabel(Text("Go Forward"))

            // History menu
            Menu {
                if !viewModel.browseHistory.isEmpty {
                    // suffix(10) starts at `base`, so entry `offset` maps to base + offset.
                    let base = max(0, viewModel.browseHistory.count - 10)
                    ForEach(Array(viewModel.browseHistory.suffix(10).enumerated()), id: \.offset) { offset, node in
                        Button {
                            Task { await viewModel.goToHistory(at: base + offset) }
                        } label: {
                            Label(node.displayName, systemImage: node.nodeClass.iconName)
                        }
                    }
                } else {
                    Text("No history")
                        .foregroundStyle(.secondary)
                }
            } label: {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .frame(width: 24)
            .help("Browse History")
            .accessibilityLabel(Text("Browse History"))
        }
    }

    // Breadcrumb Path

    private var breadcrumbPath: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                if let node = viewModel.selectedNode {
                    let pathNodes = node.path
                    ForEach(Array(pathNodes.enumerated()), id: \.element.id) { index, pathNode in
                        if index > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }

                        Button {
                            Task { await viewModel.selectNode(pathNode) }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: pathNode.nodeClass.iconName)
                                    .font(.system(size: 11))
                                    .foregroundStyle(pathNode.nodeClass.iconColor)

                                Text(pathNode.displayName)
                                    .font(.system(size: 12))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(
                                index == pathNodes.count - 1
                                ? Color.accentColor.opacity(0.15)
                                : Color.secondary.opacity(0.1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    Text("Select a node")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // Quick Actions

    private var quickActions: some View {
        HStack(spacing: 8) {
            // Favorite toggle
            if let node = viewModel.selectedNode {
                Button {
                    viewModel.toggleFavorite(node)
                } label: {
                    Image(systemName: viewModel.isFavorite(node) ? "star.fill" : "star")
                        .foregroundStyle(viewModel.isFavorite(node) ? Color.accessibleYellow : Color.secondary)
                }
                .buttonStyle(.borderless)
                .help(viewModel.isFavorite(node) ? "Remove from Favorites" : "Add to Favorites")
                .accessibilityLabel(viewModel.isFavorite(node)
                    ? Text("Remove from Favorites") : Text("Add to Favorites"))
            }

            // Favorites menu
            Menu {
                if !viewModel.favoriteNodes.isEmpty {
                    ForEach(viewModel.favoriteNodes) { favorite in
                        Button {
                            Task { await viewModel.navigateToNode(favorite.nodeId) }
                        } label: {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(favorite.displayName)
                                    Text(favorite.path)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: favorite.nodeClass.iconName)
                            }
                        }
                    }

                    Divider()

                    Button(role: .destructive) {
                        showClearFavoritesConfirmation = true
                    } label: {
                        Label("Clear All Favorites…", systemImage: "trash")
                    }
                } else {
                    Text("No favorites")
                        .foregroundStyle(.secondary)
                }
            } label: {
                Image(systemName: "star.circle")
                    .font(.system(size: 14))
            }
            .menuStyle(.borderlessButton)
            .frame(width: 28)
            .help("Favorites")
            .accessibilityLabel(Text("Favorites"))

            // Recent nodes menu
            Menu {
                if !viewModel.recentNodes.isEmpty {
                    ForEach(viewModel.recentNodes.prefix(10)) { node in
                        Button {
                            Task { await viewModel.selectNode(node) }
                        } label: {
                            Label(node.displayName, systemImage: node.nodeClass.iconName)
                        }
                    }
                } else {
                    Text("No recent nodes")
                        .foregroundStyle(.secondary)
                }
            } label: {
                Image(systemName: "clock")
                    .font(.system(size: 14))
            }
            .menuStyle(.borderlessButton)
            .frame(width: 28)
            .help("Recent Nodes")
            .accessibilityLabel(Text("Recent Nodes"))

            Divider()
                .frame(height: 20)

            // Refresh
            Button {
                Task {
                    if let node = viewModel.selectedNode {
                        await viewModel.loadNodeInfo(for: node)
                        await viewModel.loadNodeReferences(for: node)
                    }
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 14))
            }
            .buttonStyle(.borderless)
            .disabled(viewModel.selectedNode == nil)
            .help("Refresh Node Info")
            .accessibilityLabel(Text("Refresh Node Info"))
        }
    }

}

#Preview {
    NavigationToolbarView()
        .environment(MainViewModel())
}
