//
//  WorkspaceBanner.swift
//  OPC_player
//
//  Non-modal banners of the workspace: "Restore last workspace (N items)?"
//  after a connect, the last session at launch and servers waiting for the
//  connection dialog. Plus dropping item list files onto a monitor.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import UniformTypeIdentifiers

extension View {
    /// The workspace banners at the bottom of the main window's detail
    /// column (the status bar lies below that column, the sidebar beside
    /// it). An overlay, not a safe-area inset: an inset would add its height
    /// to the column's minimum and grow the window with every banner.
    func workspaceBanners(pool: ConnectionPool, navigationState: NavigationState) -> some View {
        overlay(alignment: .bottom) {
            WorkspaceBannerStack(pool: pool, navigationState: navigationState)
        }
    }

    /// CSV/JSON item lists dropped here go into the Data Monitor of the
    /// shown connection (node drags keep going to the monitor's own targets).
    func workspaceItemListDrop(pool: ConnectionPool) -> some View {
        dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter { $0.isFileURL && WorkspaceItemListFile.accepts($0) }
            guard let file = files.first else { return false }
            Task { await WorkspaceItemListFile.importFile(at: file, into: pool.activeViewModel) }
            return true
        }
    }
}

/// Reading an item list file and importing it into a connection.
@MainActor
enum WorkspaceItemListFile {
    static let extensions: Set<String> = ["csv", "tsv", "txt", "json", WorkspaceFormat.fileExtension]

    static func accepts(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }

    static func importFile(at url: URL, into viewModel: MainViewModel) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= WorkspaceItemList.maxFileSize else {
                throw WorkspaceItemListError.tooLarge(WorkspaceItemList.maxEntries)
            }
            let data = try Data(contentsOf: url)
            let result = try WorkspaceItemList.parse(data)
            await WorkspaceStore.shared.importItems(result, into: viewModel)
        } catch {
            ToastManager.shared.error(String(localized: "Could not import \(url.lastPathComponent)"),
                                      message: error.localizedDescription)
        }
    }
}

/// Size limits of the banner stack in the main window's detail column.
nonisolated enum WorkspaceBannerMetrics {
    /// Room for two one-row banner cards (with their shadow margin); more
    /// cards, or the taller two-row cards of a narrow column, scroll. At the
    /// minimum window size the detail column is about 560 pt high, so the
    /// stack never covers more than a third of it.
    static let maxStackHeight: CGFloat = 160
    static let maxStackWidth: CGFloat = 636
    /// Narrower text column than this puts the buttons below the text.
    static let minTextWidth: CGFloat = 200
    /// Lines for the title and for the detail of a card.
    static let textLineLimit = 2
}

/// Offers of all connections (background ones name their server), the
/// last session and the dialog queue.
private struct WorkspaceBannerStack: View {
    let pool: ConnectionPool
    let navigationState: NavigationState
    private var store: WorkspaceStore { .shared }

    var body: some View {
        let offers = pool.connections.compactMap { connection in
            store.offers[connection.id].map { (connection, $0) }
        }
        let hasBanners = store.launchSession != nil || !offers.isEmpty || !store.dialogQueue.isEmpty
        VStack(spacing: 0) {
            if hasBanners {
                WorkspaceBannerColumn {
                    cards(offers)
                }
            }
        }
        .animation(DesignTokens.Animation.spring, value: offers.map(\.1.id))
        .onChange(of: navigationState.showConnectionSheet) { _, shown in
            if !shown { store.advanceDialogQueue() }
        }
    }

    @ViewBuilder
    private func cards(_ offers: [(ServerConnection, WorkspaceStore.Offer)]) -> some View {
        if let session = store.launchSession {
            launchSessionBanner(session)
        }
        ForEach(offers.prefix(3), id: \.1.id) { connection, offer in
            offerBanner(offer, connection: connection)
        }
        if !store.dialogQueue.isEmpty {
            dialogQueueBanner
        }
    }

    private func offerBanner(_ offer: WorkspaceStore.Offer, connection: ServerConnection) -> some View {
        let name = ServerNaming.displayName(for: connection.viewModel, in: pool)
        let title = String(localized: "Restore last workspace (\(offer.itemCount) items)?")
        let detail = String(localized: "\(name), saved \(offer.savedAt.formatted(date: .abbreviated, time: .shortened))")
        return WorkspaceBannerCard(icon: "square.stack.3d.up", title: title, detail: detail) {
            Button(String(localized: "Not Now")) { store.dismissOffer(offer.id) }
                .help(Text("Keep working without the saved items; your next changes replace the saved workspace"))
            Button(String(localized: "Restore")) { store.acceptOffer(offer.id) }
                .buttonStyle(.borderedProminent)
                .help(Text("Create the saved subscriptions, monitored items and the event monitor again"))
        }
    }

    private func launchSessionBanner(_ session: WorkspaceDocument) -> some View {
        let title = String(localized: "Restore the last session?")
        let detail = String(localized: "\(session.servers.count) servers, \(session.itemCount) items")
        return WorkspaceBannerCard(icon: "clock.arrow.circlepath", title: title, detail: detail) {
            Button(String(localized: "Dismiss")) { store.dismissLaunchSession() }
            Button(String(localized: "Connect")) { store.connectLaunchSession() }
                .help(Text("Connect to the servers of the last session and restore their items; servers that need a login or a certificate decision open the connection dialog"))
        }
    }

    private var dialogQueueBanner: some View {
        let title = String(localized: "\(store.dialogQueue.count) servers of the workspace wait for the connection dialog")
        return WorkspaceBannerCard(icon: "network", title: title,
                                   detail: String(localized: "Their items are restored after each connect.")) {
            Button(String(localized: "Skip All")) { store.cancelDialogQueue() }
            Button(String(localized: "Next Server")) { store.advanceDialogQueue() }
                .disabled(navigationState.showConnectionSheet)
        }
    }
}

/// The banner cards stacked at the bottom of the detail column.
struct WorkspaceBannerColumn<Cards: View>: View {
    @ViewBuilder let cards: () -> Cards

    var body: some View {
        // The last session, three offers and the dialog queue together
        // would cover most of a 640 pt window: beyond about two cards
        // the stack scrolls instead of growing.
        WorkspaceBannerHeightLimit(maxHeight: WorkspaceBannerMetrics.maxStackHeight) {
            ViewThatFits(in: .vertical) {
                column
                ScrollView(.vertical) {
                    column
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .frame(maxWidth: WorkspaceBannerMetrics.maxStackWidth)
        .padding(.horizontal, DesignTokens.Spacing.sm)
    }

    private var column: some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            cards()
        }
        // Room for the card shadows inside the scroll view's clip.
        .padding(DesignTokens.Spacing.sm)
    }
}

/// Offers its content at most `maxHeight` and is only as tall as the content
/// takes. A plain `frame(maxHeight:)` would grow to the limit inside the tall
/// detail column and float a single card above the bottom edge.
private struct WorkspaceBannerHeightLimit: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let height = min(proposal.height ?? maxHeight, maxHeight)
        return content.sizeThatFits(ProposedViewSize(width: proposal.width, height: height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// One banner row: icon, two lines of text, buttons.
struct WorkspaceBannerCard<Actions: View>: View {
    let icon: String
    let title: String
    let detail: String
    /// Lines per text: two keep a card compact, and the narrow two-row
    /// layout leaves enough width that the German titles still fit whole.
    var textLineLimit: Int? = WorkspaceBannerMetrics.textLineLimit
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        // The detail column is about 450 pt wide at the minimum window size
        // with the node tree: there the German texts and buttons do not fit
        // side by side, so the buttons move to their own row.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
                iconView
                texts
                    .frame(minWidth: WorkspaceBannerMetrics.minTextWidth, idealWidth: WorkspaceBannerMetrics.minTextWidth,
                           maxWidth: .infinity, alignment: .leading)
                buttons
            }
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
                    iconView
                    texts
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    buttons
                }
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.sm)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "\(title) \(detail)"))
    }

    private var iconView: some View {
        Image(systemName: icon)
            .font(.title3)
            .foregroundStyle(Color.accentColor)
            .accessibilityHidden(true)
    }

    private var texts: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title)
                .font(.callout.weight(.semibold))
                .lineLimit(textLineLimit)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(textLineLimit)
        }
    }

    private var buttons: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            actions()
        }
        .controlSize(.small)
        .fixedSize()
    }
}
