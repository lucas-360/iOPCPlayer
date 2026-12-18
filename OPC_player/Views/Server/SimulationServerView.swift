//
//  SimulationServerView.swift
//  OPC_player
//
//  Embedded OPC UA simulation server control panel. Load a modeled NodeSet,
//  start the server, then connect the app's own client against it to test.
//
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct SimulationServerView: View {
    @Environment(MainViewModel.self) private var viewModel
    @Environment(NavigationState.self) private var navigationState
    @Environment(ConnectionPool.self) private var pool
    @Bindable private var server = SimulationServerService.shared

    @State private var portText = String(SimulationServerService.shared.port)
    @State private var editorFingerprint: UInt64?
    @State private var showFileImporter = false
    @State private var showFailures = false
    @State private var confirmStart = false
    @State private var isDropTargeted = false

    private var hasModel: Bool {
        viewModel.hasActiveNodeSet
    }

    private var parsedPort: Int? {
        SimulationServerService.validatedPort(portText)
    }

    private struct EditorKey: Equatable {
        let name: String?
        let modifiedAt: Date?
        let nodeCount: Int
    }

    private var editorKey: EditorKey {
        let editable = viewModel.activeEditableNodeSet
        return EditorKey(name: viewModel.activeNodeSetName, modifiedAt: editable?.modifiedAt,
                         nodeCount: editable?.nodes.count ?? 0)
    }

    private var modelStatus: SimModelStatus {
        SimulationServerService.modelStatus(loaded: server.loadedModel,
                                            editorName: hasModel ? viewModel.activeNodeSetName : nil,
                                            editorFingerprint: editorFingerprint)
    }

    var body: some View {
        VStack(spacing: 0) {
            if server.isRunning {
                toolbar
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                    introCard
                    // One column at the minimum window size, two side by side
                    // on wide windows. Connecting follows the status while the
                    // server runs, so it is on the first screen.
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 420), spacing: DesignTokens.Spacing.lg, alignment: .top)],
                              alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                        Group {
                            statusCard
                            if server.isRunning { connectCard }
                            modelCard
                            actionsCard
                            SimulationSecurityCard(server: server)
                            SimulationDynamicsCard(server: server)
                            SimulationReverseConnectCard(server: server)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    SimulationServerLogCard(lines: server.serverLog)
                }
                .padding(DesignTokens.Spacing.lg)
                // Very long lines are hard to read on wide screens.
                .frame(maxWidth: 1100)
                .frame(maxWidth: .infinity)
            }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard !server.isBusy,
                      let url = urls.first(where: { $0.pathExtension.lowercased() == "xml" }) else { return false }
                Task { await loadFile(url) }
                return true
            } isTargeted: { isDropTargeted = $0 }
        }
        .task { await server.pollDiagnostics() }
        // The NodeSet Editor is a separate window: follow its edits (debounced)
        // so the badge and the start prompt see the current model.
        .task(id: editorKey) {
            if editorFingerprint != nil {
                try? await Task.sleep(for: .milliseconds(400))
                if Task.isCancelled { return }
            }
            await refreshEditorFingerprint()
        }
        .onAppear { portText = String(server.port) }
        .onChange(of: server.port) { _, newValue in
            // Clamping in start() or another window keeps the field in sync.
            if parsedPort != newValue { portText = String(newValue) }
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.xml]) { result in
            if case .success(let url) = result {
                Task { await loadFile(url) }
            }
        }
        .sheet(isPresented: $showFailures) {
            SimulationLoadFailuresSheet(failures: server.loadFailures, warnings: server.loadWarnings)
        }
    }

    // Toolbar

    /// Only the run state: the window already names the view, so the bar
    /// does not repeat the title.
    private var toolbar: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            Label("Running", systemImage: "circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
                .labelStyle(.titleAndIcon)
            if !server.remoteEndpointURLs.isEmpty {
                Label("Reachable in the local network", systemImage: "network")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .labelStyle(.titleAndIcon)
            }

            Spacer()
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.md)
        .background(.bar)
    }

    // Cards

    private var introCard: some View {
        GroupBox {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "lightbulb.fill")
                    .foregroundStyle(.yellow)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Test your model end-to-end")
                        .font(.subheadline.bold())
                    Text("Load the NodeSet you modeled in the editor into a live OPC UA server running inside this app, start it, then connect the built-in client to browse, read and subscribe. No external server required.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    // Names the button as it is labeled right now.
                    Text(server.isRunning
                         ? LocalizedStringKey("Use “Reload Demo” to load the built-in sample model again and restart the server. You can also drop a NodeSet XML file here.")
                         : LocalizedStringKey("New here? Use “Try Demo Now” to load a built-in sample model and start the server in one click. You can also drop a NodeSet XML file here."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        startDemo()
                    } label: {
                        Label(server.isRunning ? "Reload Demo" : "Try Demo Now", systemImage: "play.circle.fill")
                    }
                    // Prominent only to get started; once a model is loaded
                    // starting the server, and while running connecting the
                    // client, is the one prominent action.
                    .modifier(ProminentWhen(isProminent: demoIsPrimaryAction))
                    .controlSize(.large)
                    .disabled(server.isBusy)
                    .help("Loads the built-in sample model and starts the simulation server, ready to connect.")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }

    /// One prominent button at a time: the demo while the stopped server
    /// holds no model, otherwise Start Server (stopped) or Connect (running).
    private var demoIsPrimaryAction: Bool {
        !server.isRunning && server.loadedModel == nil
    }

    private struct ProminentWhen: ViewModifier {
        let isProminent: Bool

        func body(content: Content) -> some View {
            if isProminent {
                content.buttonStyle(.borderedProminent)
            } else {
                content.buttonStyle(.bordered)
            }
        }
    }

    private var statusCard: some View {
        GroupBox("Status") {
            VStack(alignment: .leading, spacing: 8) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    GridRow {
                        Text("State").foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            Circle()
                                .fill(server.isRunning ? Color.green : Color.secondary)
                                .frame(width: 8, height: 8)
                            Text(server.isRunning ? "Running" : "Stopped")
                        }
                    }
                    GridRow {
                        Text("Endpoint").foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            Text(server.endpointURL)
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            copyButton(server.endpointURL)
                        }
                    }
                    GridRow {
                        Text("Loaded nodes").foregroundStyle(.secondary)
                        loadedNodesText
                    }
                    if server.pausedVariableCount > 0 {
                        GridRow {
                            Text("Paused").foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                Text("\(server.pausedVariableCount) variables keep a value written by a client")
                                    .font(.caption)
                                Button("Resume") { Task { await server.resumeSimulation() } }
                                    .controlSize(.small)
                            }
                        }
                    }
                }

                if !server.loadWarnings.isEmpty {
                    ForEach(server.loadWarnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if let err = server.lastError {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(err, systemImage: "xmark.octagon")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                        if case .portInUse = server.startFailure {
                            Button {
                                Task { await server.startOnNextFreePort() }
                            } label: {
                                Label("Use Next Free Port", systemImage: "arrow.right.circle")
                            }
                            .disabled(server.isBusy)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }

                if server.isRunning, !server.namespaceArray.isEmpty {
                    DisclosureGroup("Namespaces (\(server.namespaceArray.count))") {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(server.namespaceArray.enumerated()), id: \.offset) { index, uri in
                                Text(verbatim: "ns=\(index)  \(uri)")
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption)
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private var loadedNodesText: some View {
        let rejected = server.failedNodeCount + server.failedReferenceCount
        HStack(spacing: 8) {
            if server.modelNodeCount > 0 && server.loadedNodeCount != server.modelNodeCount {
                Text("\(server.loadedNodeCount) of \(server.modelNodeCount)")
                    .monospacedDigit()
            } else {
                Text("\(server.loadedNodeCount)")
                    .monospacedDigit()
            }
            if rejected > 0 {
                Text("\(server.failedNodeCount) nodes, \(server.failedReferenceCount) references rejected")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Button("Details…") { showFailures = true }
                    .controlSize(.small)
            } else if !server.loadWarnings.isEmpty {
                Button("Details…") { showFailures = true }
                    .controlSize(.small)
            }
        }
    }

    private var modelCard: some View {
        GroupBox("Model") {
            VStack(alignment: .leading, spacing: 10) {
                if let loaded = server.loadedModel {
                    Label {
                        Text("In the server: \(loaded.name) (\(sourceName(loaded.source))), \(loaded.nodeCount) nodes, \(loaded.loadedAt.formatted(date: .omitted, time: .shortened))")
                    } icon: {
                        Image(systemName: "server.rack")
                    }
                    .font(.callout)
                } else {
                    Label("No model in the server yet.", systemImage: "tray")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                if hasModel {
                    let name = viewModel.activeNodeSetName ?? String(localized: "Untitled")
                    Label("In the editor: \(name)", systemImage: "cube.transparent")
                        .font(.callout)
                    modelStatusBadge
                } else {
                    Label("No model in the editor yet.", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    // ⌥⌘E opens the Professional Editor window; use its title.
                    Text("Open Window ▸ \(String(localized: "tab.professionalEditor")) (⌥⌘E), create or import a NodeSet, then come back here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if server.isLoading {
                    loadProgressView
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack { modelLoadButtons }
                        VStack(alignment: .leading) { modelLoadButtons }
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private var modelStatusBadge: some View {
        switch modelStatus {
        case .editorChanged:
            Label("The editor model changed since it was loaded. Reload to test the changes.", systemImage: "arrow.triangle.2.circlepath")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        case .otherModel:
            Label("The server holds a different model than the editor.", systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .current:
            Label("The server holds the current editor model.", systemImage: "checkmark.circle")
                .font(.caption)
                .foregroundStyle(.green)
        case .nothingLoaded:
            EmptyView()
        }
    }

    @ViewBuilder
    private var modelLoadButtons: some View {
        Button {
            Task { await loadCurrentModel() }
        } label: {
            Label(modelStatus == .nothingLoaded || modelStatus == .otherModel ? "Load Model into Server" : "Reload Model",
                  systemImage: "square.and.arrow.down")
        }
        .disabled(!hasModel || server.isBusy)
        .help("Loads the editor's model into the server, replacing what it holds. Connected clients lose their monitored items.")

        Button {
            showFileImporter = true
        } label: {
            Label("Load from File…", systemImage: "doc")
        }
        .disabled(server.isBusy)

        if server.canReloadLastFile, let name = server.lastFileName {
            Button {
                Task { if await server.reloadLastFile() { announceLoad(source: name) } }
            } label: {
                Label("Reload “\(name)”", systemImage: "arrow.clockwise")
            }
            .disabled(server.isBusy)
        }

        Button {
            Task { await loadDemoModel() }
        } label: {
            Label("Load Demo Model", systemImage: "sparkles")
        }
        .disabled(server.isBusy)
        .help("Loads a built-in sample model so you can start the server and connect right away, no file needed.")
    }

    private var loadProgressView: some View {
        HStack(spacing: 10) {
            if let progress = server.loadProgress {
                ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                    .frame(maxWidth: 260)
                Text("\(Int(Double(progress.done) / Double(max(progress.total, 1)) * 100)) %")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
            Button("Cancel Load", role: .cancel) { server.cancelLoad() }
                .controlSize(.small)
        }
    }

    private var actionsCard: some View {
        GroupBox("Server") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Port")
                    TextField("Port", text: $portText, prompt: Text(verbatim: "4840"))
                        .labelsHidden()
                        .frame(width: 90)
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                        .disabled(server.isRunning || server.isBusy)
                        .onChange(of: portText) { _, newValue in
                            if let port = SimulationServerService.validatedPort(newValue), port != server.port {
                                server.port = port
                            }
                        }
                    if parsedPort == nil {
                        Text("1024–65535")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    Spacer()
                }

                HStack {
                    if server.isRunning {
                        Button(role: .destructive) {
                            Task { await server.stop() }
                        } label: {
                            Label(server.isLoading ? "Cancel and Stop" : "Stop Server", systemImage: "stop.fill")
                        }
                        .buttonStyle(.bordered)
                        // Stop stays available during a load: it cancels the load first.
                        .disabled(server.isBusy && !server.isLoading)
                    } else {
                        Button {
                            requestStart()
                        } label: {
                            Label("Start Server", systemImage: "play.fill")
                        }
                        .modifier(ProminentWhen(isProminent: !demoIsPrimaryAction))
                        .disabled(server.isBusy || parsedPort == nil || server.startBlocker != nil)
                        .help(server.startBlocker?.localizedMessage ?? "")
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .confirmationDialog("The server holds a different model than the editor", isPresented: $confirmStart) {
            Button("Load Editor Model and Start") {
                Task {
                    await loadCurrentModel()
                    await server.start()
                }
            }
            if let loaded = server.loadedModel {
                Button("Start with “\(loaded.name)”") { Task { await server.start() } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Choose which model the simulation server should run.")
        }
    }

    private var connectCard: some View {
        GroupBox("Connect & Test") {
            VStack(alignment: .leading, spacing: 10) {
                Text("The server is live. Connect the built-in client to test browsing, reading and subscriptions against your model. An existing connection to another server stays open.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    connectClient()
                } label: {
                    Label("Connect Client to this Server", systemImage: "bolt.horizontal.circle")
                }
                .buttonStyle(.borderedProminent)
                .disabled(server.isBusy)
            }
            .padding(.vertical, 4)
        }
    }

    private func copyButton(_ text: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        } label: {
            Image(systemName: "doc.on.doc")
        }
        .buttonStyle(.borderless)
        .help("Copy")
    }

    private func sourceName(_ source: SimLoadedModelInfo.Source) -> String {
        switch source {
        case .editor: return String(localized: "Editor")
        case .file: return String(localized: "File")
        case .demo: return String(localized: "Demo")
        }
    }

    // Actions

    private func refreshEditorFingerprint() async {
        guard let editable = viewModel.activeEditableNodeSet else {
            editorFingerprint = nil
            return
        }
        let snapshot = SimModelSnapshot(editable)
        editorFingerprint = await Task.detached(priority: .utility) { snapshot.fingerprint }.value
    }

    /// Start, asking first when the server holds something else than the editor.
    /// The fingerprint is recomputed first: not every edit bumps `modifiedAt`.
    private func requestStart() {
        Task {
            await refreshEditorFingerprint()
            startChecked()
        }
    }

    private func startChecked() {
        switch modelStatus {
        case .nothingLoaded:
            Task { await server.startLoadingIfNeeded(viewModel.activeEditableNodeSet, name: viewModel.activeNodeSetName) }
        case .otherModel, .editorChanged:
            if hasModel { confirmStart = true } else { Task { await server.start() } }
        case .current:
            Task { await server.start() }
        }
    }

    private func loadCurrentModel() async {
        guard let editable = viewModel.activeEditableNodeSet else { return }
        let name = viewModel.activeNodeSetName ?? editable.name
        if await server.load(editable, source: .editor, name: name) {
            announceLoad(source: name)
        }
        await refreshEditorFingerprint()
    }

    private func loadDemoModel() async {
        if await server.load(.demo(), source: .demo, name: String(localized: "Demo model")) {
            announceLoad(source: String(localized: "Demo model"))
        }
    }

    private func loadFile(_ url: URL) async {
        if await server.loadFile(at: url) {
            announceLoad(source: url.deletingPathExtension().lastPathComponent)
        }
    }

    /// One-click demo: load the built-in sample model and start the server so the
    /// user sees an immediate, unmistakable change of state. A
    /// busy port is replaced by the next free one.
    private func startDemo() {
        Task {
            guard await server.load(.demo(), source: .demo, name: String(localized: "Demo model")) else { return }
            if !server.isRunning {
                await server.start()
                if case .portInUse = server.startFailure {
                    await server.startOnNextFreePort()
                }
            }
            if server.isRunning {
                ToastManager.postSuccess(
                    String(localized: "Demo server running"),
                    message: String(localized: "Loaded \(server.loadedNodeCount) sample nodes. Endpoint \(server.endpointURL). Use “Connect Client to this Server” to browse it.")
                )
            } else {
                ToastManager.postError(
                    String(localized: "Could not start demo server"),
                    message: server.lastError ?? String(localized: "The simulation server failed to start.")
                )
            }
        }
    }

    private func announceLoad(source: String) {
        if server.loadedNodeCount > 0 {
            ToastManager.postSuccess(
                String(localized: "\(source) loaded"),
                message: server.isRunning
                    ? String(localized: "\(server.loadedNodeCount) nodes are live on the running server.")
                    : String(localized: "\(server.loadedNodeCount) nodes are ready. Click “Start Server” to run it.")
            )
        } else {
            ToastManager.postError(
                String(localized: "Nothing was loaded"),
                message: server.lastError ?? String(localized: "The model contained no nodes the server could load.")
            )
        }
    }

    /// Open (or show) a client connection to the simulation server without
    /// touching the active connection, which may be a live plant connection.
    private func connectClient() {
        let target = server.endpointURL
        if let existing = pool.connections.first(where: { connection in
            let vm = connection.viewModel
            return (vm.isConnected || vm.connectionState == .connecting || vm.isReconnecting)
                && SimulationServerView.isSameLocalEndpoint(vm.serverUrl, target)
        }) {
            pool.activate(existing.id, navigationState: navigationState)
            navigationState.selectedTab = .browser
            return
        }
        let active = pool.activeViewModel
        if active.isConnected || active.connectionState == .connecting || active.isReconnecting
            || active.isReconnectStopped || active.hasUsedServerUrl {
            // In the background: the dialog connects it, and it becomes
            // visible only after that connect succeeded.
            pool.addConnection(navigationState: navigationState, activate: false)
        }
        navigationState.openConnectionDialog(prefilledWith: target)
    }

    /// Same port on this machine (localhost, 127.0.0.1 or ::1).
    nonisolated static func isSameLocalEndpoint(_ lhs: String, _ rhs: String) -> Bool {
        func parts(_ url: String) -> (host: String, port: Int)? {
            guard let components = URLComponents(string: url), let host = components.host else { return nil }
            return (host.lowercased(), components.port ?? 4840)
        }
        guard let a = parts(lhs), let b = parts(rhs), a.port == b.port else { return false }
        let local: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]
        return a.host == b.host || (local.contains(a.host) && local.contains(b.host))
    }
}

#Preview {
    SimulationServerView()
        .environment(MainViewModel())
        .environment(NavigationState())
        .environment(ConnectionPool())
}
