//
//  SimulationServerSettingsCards.swift
//  OPC_player
//
//  Security / network, simulation / PubSub and reverse connect settings of
//  the embedded simulation server.
//
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import AppKit

/// Switch at the card's trailing edge with the label filling the row, so
/// the switches of a card line up regardless of how long each label is.
struct CardSwitchToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        CardSwitchRow(configuration: configuration)
    }

    private struct CardSwitchRow: View {
        let configuration: ToggleStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            HStack(alignment: .top, spacing: 12) {
                configuration.label
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Dimmed like the label of a disabled system switch.
                    .opacity(isEnabled ? 1 : 0.5)
                    .accessibilityHidden(true)
                // The hidden label still names the switch for VoiceOver.
                Toggle(isOn: configuration.$isOn) { configuration.label }
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
        }
    }
}

/// Encryption, user login and the LAN opt-in. Applied on the next start.
struct SimulationSecurityCard: View {
    @Bindable var server: SimulationServerService

    private var remoteAllowed: Bool {
        server.enableEncryption && server.requireLogin && !server.loginPassword.isEmpty
    }

    var body: some View {
        GroupBox("Security & Network") {
            VStack(alignment: .leading, spacing: 10) {
                if server.isRunning {
                    Text("Changes apply the next time the server starts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle(isOn: $server.enableEncryption) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Encrypt connections", systemImage: "lock.shield")
                        Text("Offers Basic256Sha256, Aes128-Sha256-RsaOaep and Aes256-Sha256-RsaPss (Sign and Sign & Encrypt) with a self-signed server certificate, so you can test certificate trust and secure connections.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if server.enableEncryption {
                    Group {
                        Toggle("Also offer an unencrypted endpoint (SecurityPolicy None)", isOn: $server.allowNoneEndpoint)
                        Toggle(isOn: $server.acceptAllClientCertificates) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Accept every client certificate")
                                Text("Otherwise only this app's own client certificate is trusted.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.leading, 28)
                }

                Divider()

                Toggle(isOn: $server.requireLogin) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Require user login", systemImage: "person.badge.key")
                        Text("Anonymous sessions are refused; the client must log in with the user below. The password is kept in the Keychain.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if server.requireLogin {
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                        GridRow {
                            Text("User").font(.caption).foregroundStyle(.secondary)
                            TextField("User name", text: $server.loginUsername)
                                .textFieldStyle(.roundedBorder)
                                .frame(minWidth: 140, maxWidth: 240)
                        }
                        GridRow {
                            Text("Password").font(.caption).foregroundStyle(.secondary)
                            SecureField("Password", text: $server.loginPassword)
                                .textFieldStyle(.roundedBorder)
                                .frame(minWidth: 140, maxWidth: 240)
                        }
                    }
                    .padding(.leading, 28)
                    if server.loginPassword.isEmpty {
                        // Without a user the server would accept anonymous sessions again.
                        Label("Enter a password. The server does not start without one.", systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 28)
                    }
                    if !server.enableEncryption {
                        Label("Without encryption the password travels in clear text. That is acceptable on this Mac only.", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 28)
                    }
                }

                Divider()

                Toggle(isOn: $server.allowRemoteAccess) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Allow connections from the local network", systemImage: "network")
                        Text("By default the server only listens on this Mac. Allowing network access exposes the writable model to other computers, PLCs or gateways; it requires encryption and a user login, and macOS may ask to accept incoming connections.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .disabled(server.isRunning || (!remoteAllowed && !server.allowRemoteAccess))
                .onChange(of: remoteAllowed) { _, allowed in
                    if !allowed, server.allowRemoteAccess { server.allowRemoteAccess = false }
                }

                if !server.remoteEndpointURLs.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Reachable at").font(.caption).foregroundStyle(.secondary)
                        ForEach(server.remoteEndpointURLs, id: \.self) { url in
                            HStack(spacing: 6) {
                                Text(url)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(url, forType: .string)
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                }
                                .buttonStyle(.borderless)
                                .help("Copy")
                            }
                        }
                    }
                    .padding(.leading, 28)
                }

                if server.isRunning, !server.endpoints.isEmpty {
                    DisclosureGroup("Offered endpoints (\(server.endpoints.count))") {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(server.endpoints, id: \.self) { endpoint in
                                Text("\(endpoint.policyName) · \(endpoint.modeName) · \(endpoint.tokenNames)")
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption)
                }
            }
            .toggleStyle(CardSwitchToggleStyle())
            .disabled(server.isBusy)
            .padding(.vertical, 4)
        }
    }
}

/// Value / event simulation and PubSub.
struct SimulationDynamicsCard: View {
    @Bindable var server: SimulationServerService

    private static let tickOptions: [Double] = [100, 250, 500, 1000, 2000, 5000, 10_000]

    var body: some View {
        GroupBox("Simulation") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $server.simulateValues) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Animate variable values", systemImage: "waveform.path.ecg")
                        Text("Drives scalar numeric and boolean variables: numbers swing around their initial value, integers count up, booleans toggle, enumerations cycle through their values. Properties, type declarations and variables a client wrote keep their value.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack {
                    Text("Update every").font(.caption).foregroundStyle(.secondary)
                    Picker("Update interval", selection: $server.simulationInterval) {
                        ForEach(Self.tickOptions, id: \.self) { ms in
                            Text(ms < 1000 ? "\(Int(ms)) ms" : "\(Int(ms / 1000)) s").tag(ms)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                }
                .padding(.leading, 28)

                Divider()

                Toggle(isOn: $server.simulateEvents) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Generate events and alarms", systemImage: "bell.badge")
                        Text("Fires an event every 3 seconds (varying severity; by default a BaseEvent on the Server object) and switches modeled alarm conditions between active and inactive, so event monitoring, acknowledge and confirm can be tested.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if server.simulateEvents && !(server.eventTypeChoices.isEmpty && server.eventSourceChoices.isEmpty) {
                    eventSelection
                }

                Divider()

                publisherSection

                Divider()

                subscriberSection
            }
            .toggleStyle(CardSwitchToggleStyle())
            .disabled(server.isBusy)
            .padding(.vertical, 4)
        }
    }

    /// Event type and source from the loaded model.
    private var eventSelection: some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                Text("Event type").font(.caption).foregroundStyle(.secondary)
                Picker("Event type", selection: $server.simEventType) {
                    Text(verbatim: "BaseEventType").tag("")
                    ForEach(server.eventTypeChoices) { choice in
                        Text(verbatim: choice.name).tag(choice.nodeId)
                    }
                }
                .labelsHidden()
                .frame(minWidth: 140, maxWidth: 260, alignment: .leading)
            }
            GridRow {
                Text("Source").font(.caption).foregroundStyle(.secondary)
                Picker("Event source", selection: $server.simEventSource) {
                    Text("Server object").tag("")
                    ForEach(server.eventSourceChoices) { choice in
                        Text(verbatim: choice.name).tag(choice.nodeId)
                    }
                }
                .labelsHidden()
                .frame(minWidth: 140, maxWidth: 260, alignment: .leading)
            }
        }
        .padding(.leading, 28)
    }

    private var publisherSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $server.publishViaPubSub) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Publish via PubSub (UADP)", systemImage: "dot.radiowaves.left.and.right")
                    Text("Publishes the animated variables as a UADP DataSet over UDP multicast so OPC UA PubSub subscribers receive them. Available while the server runs.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(!server.isRunning)

            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    Text("Interval").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        TextField("Publishing interval in milliseconds",
                                  value: $server.pubInterval, format: .number.grouping(.never),
                                  prompt: Text(verbatim: "1000"))
                            .labelsHidden()
                            .frame(width: 80)
                            .textFieldStyle(.roundedBorder)
                            .monospacedDigit()
                        Text("ms").font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                GridRow {
                    Text("Multicast").font(.caption).foregroundStyle(.secondary)
                    TextField("Publisher multicast URL", text: $server.pubMulticastUrl,
                              prompt: Text(verbatim: SimulationServerService.defaultMulticastUrl))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minWidth: 180, maxWidth: .infinity)
                }
            }
            .padding(.leading, 28)
            .disabled(server.publishViaPubSub)   // lock while publishing

            DisclosureGroup("Identifiers") {
                PubSubIdentifierFields(ids: $server.publisherIds)
            }
            .font(.caption)
            .padding(.leading, 28)
            .disabled(server.publishViaPubSub)
        }
    }

    private var subscriberSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $server.subscribeViaPubSub) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Subscribe via PubSub", systemImage: "arrow.triangle.2.circlepath")
                    Text("Receives a UADP DataSet and mirrors each field into a “PubSubSubscribed” folder browsable via the connected client. It comes from this app's own publisher (loopback) or from an external publisher.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(!server.isRunning)

            VStack(alignment: .leading, spacing: 6) {
                Picker("Source", selection: $server.subscribeExternal) {
                    Text("This app's publisher (loopback)").tag(false)
                    Text("External publisher").tag(true)
                }
                .pickerStyle(.radioGroup)
                .font(.caption)

                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    GridRow {
                        Text("Multicast").font(.caption).foregroundStyle(.secondary)
                        TextField("Subscriber multicast URL", text: $server.subMulticastUrl,
                                  prompt: Text(verbatim: SimulationServerService.defaultMulticastUrl))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minWidth: 180, maxWidth: .infinity)
                    }
                    if server.subscribeExternal {
                        GridRow {
                            Text("Fields").font(.caption).foregroundStyle(.secondary)
                            TextField("Fields", text: $server.subscriberFields,
                                      prompt: Text(verbatim: "Temperature:Float, Running:Boolean"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))
                                .frame(minWidth: 180, maxWidth: .infinity)
                        }
                    }
                }
                if server.subscribeExternal {
                    Text("Number, order and types of the fields must match the publisher's DataSet exactly.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    DisclosureGroup("Expected publisher identifiers") {
                        PubSubIdentifierFields(ids: $server.subscriberIds)
                    }
                    .font(.caption)
                }
            }
            .padding(.leading, 28)
            .disabled(server.subscribeViaPubSub)   // lock while subscribing

            if server.isSubscribing {
                Text("\(server.subscriberReceivedCount) DataSets received")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(server.subscriberReceivedCount > 0 ? .green : .secondary)
                    .padding(.leading, 28)
            }
        }
    }
}

/// Clients the running server dials (reverse connect). The list lives only
/// while the server runs.
struct SimulationReverseConnectCard: View {
    @Bindable var server: SimulationServerService
    @State private var urlText = SimulationServerService.defaultReverseConnectURL

    private var urlProblem: String? {
        SimulationServerService.reverseConnectProblem(in: urlText)
    }

    private var canAdd: Bool {
        server.isRunning && !server.isBusy && urlProblem == nil
    }

    var body: some View {
        GroupBox("Reverse Connect") {
            VStack(alignment: .leading, spacing: 10) {
                Text("The server dials a client that waits for it, e.g. iOPCPlayer's connection dialog in Reverse Connect mode on port 4844.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !server.isRunning {
                    Text("Available while the server runs. Stopping the server ends all reverse connections.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    TextField("Client URL", text: $urlText,
                              prompt: Text(verbatim: SimulationServerService.defaultReverseConnectURL))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minWidth: 160, maxWidth: .infinity)
                        .onSubmit(add)
                    Button(action: add) {
                        Label("Add", systemImage: "plus")
                    }
                    .fixedSize()
                    .disabled(!canAdd)
                    .help(addHelp)
                }
                // An empty field only disables Add; a typed URL says what is wrong.
                if let problem = urlProblem, !urlText.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = server.reverseConnectError {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !server.reverseConnectTargets.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(server.reverseConnectTargets) { target in
                            targetRow(target)
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var addHelp: String {
        if !server.isRunning { return String(localized: "Start the server first.") }
        return urlProblem ?? String(localized: "The server dials this client until you remove it or stop the server.")
    }

    private func targetRow(_ target: SimReverseConnectTarget) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: target.lastError == nil ? "arrow.up.forward.circle" : "exclamationmark.triangle")
                .foregroundStyle(target.lastError == nil ? Color.green : Color.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: target.url)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let error = target.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Button {
                Task { await server.removeReverseConnect(id: target.id) }
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .disabled(server.isBusy)
            .help("Stop dialing this client")
            .accessibilityLabel(Text("Remove \(target.url)"))
        }
    }

    private func add() {
        guard canAdd else { return }
        let url = urlText
        Task { await server.addReverseConnect(url: url) }
    }
}

/// PublisherId (type + value), WriterGroupId and DataSetWriterId.
private struct PubSubIdentifierFields: View {
    @Binding var ids: SimPubSubIdentifiers

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    Text("PublisherId").foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Picker("PublisherId type", selection: $ids.kind) {
                            ForEach(SimPublisherIdKind.allCases) { kind in
                                Text(verbatim: kind.title).tag(kind)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        TextField("PublisherId", text: $ids.publisherId)
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(minWidth: 80, maxWidth: 160)
                    }
                }
                GridRow {
                    Text("WriterGroupId").foregroundStyle(.secondary)
                    TextField("WriterGroupId", value: $ids.writerGroupId, format: .number.grouping(.never))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                }
                GridRow {
                    Text("DataSetWriterId").foregroundStyle(.secondary)
                    TextField("DataSetWriterId", value: $ids.dataSetWriterId, format: .number.grouping(.never))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                }
            }
            if let error = ids.validationError {
                Text(error)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.caption)
        .padding(.top, 4)
    }
}
