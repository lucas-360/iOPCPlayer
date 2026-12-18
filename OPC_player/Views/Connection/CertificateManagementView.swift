//
//  CertificateManagementView.swift
//  OPC_player
//
//  Certificates: the app's own client certificate (details, fingerprints,
//  export for server administrators, renew, import) and the trusted server
//  certificates (validity, import, revoke).
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct CertificateManagementView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Tab = .client

    enum Tab: Hashable { case client, trusted }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "lock.shield")
                    .font(.title)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("Certificates")
                    .font(.title2.bold())
                Spacer()
                Picker("Section", selection: $tab) {
                    Text("Client Certificate").tag(Tab.client)
                    Text("Trusted Servers").tag(Tab.trusted)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Divider()
            switch tab {
            case .client: ClientCertificateSection()
            case .trusted: TrustedServerCertificatesSection()
            }
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 520)
    }
}

// Client certificate

struct ClientCertificateSection: View {
    @State private var info: CertificateDisplayInfo?
    @State private var status: ClientCertificateStatus = .missing
    @State private var isWorking = false
    @State private var confirmRenew = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Servers check this certificate when you connect with Sign or Sign & Encrypt. Many servers (e.g. Siemens S7-1500, KEPServerEX) place it under \"Rejected\" first: export it and have it trusted on the server.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            statusBanner

            if let info {
                GroupBox {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                        row("Subject", info.commonName)
                        if let uri = info.applicationUri { row("Application URI", uri) }
                        row("Issuer", info.isSelfSigned ? String(localized: "Self-signed") : info.issuer)
                        if let nb = info.notBefore { row("Valid from", nb.formatted(date: .abbreviated, time: .shortened)) }
                        if let na = info.notAfter {
                            row("Valid until", "\(na.formatted(date: .abbreviated, time: .shortened)) (\(na.formatted(.relative(presentation: .named))))")
                        }
                        if let bits = info.keySizeBits { row("Key", String(localized: "RSA \(bits) bit")) }
                        if !info.serialNumber.isEmpty { row("Serial number", info.serialNumber, monospaced: true) }
                        fingerprint("SHA-256", info.thumbprintGrouped)
                        fingerprint("SHA-1", info.sha1Grouped)
                    }
                    .padding(6)
                }
            }

            HStack {
                if info == nil {
                    Button("Create Certificate") { run { CertificateTrustStore.provisionClientCertificate() } }
                        .buttonStyle(.borderedProminent)
                } else {
                    Menu("Export…") {
                        Button("DER (.der)") { export(.der) }
                        Button("PEM (.pem)") { export(.pem) }
                    }
                    .fixedSize()
                    .help("Save the certificate (never the private key) for the server administrator")
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: CertificateTrustStore.ownCertPath)])
                    }
                    Button("Renew…") { confirmRenew = true }
                }
                Button("Import…") { importPair() }
                    .help("Use a certificate and private key issued by your company instead")
                Spacer()
                if isWorking { ProgressView().controlSize(.small) }
            }
            .disabled(isWorking)
            Spacer()
        }
        .onAppear(perform: reload)
        .confirmationDialog("Renew the client certificate?", isPresented: $confirmRenew, titleVisibility: .visible) {
            Button("Renew", role: .destructive) { run { CertificateTrustStore.renewClientCertificate() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A new key pair is created; the current one is archived. Every server that trusted the current certificate must trust the new one. Open connections keep the current certificate until they reconnect.")
        }
    }

    @ViewBuilder
    private var statusBanner: some View {
        switch status {
        case .missing:
            Label("No client certificate yet. It is created on the first secure connection, or now.", systemImage: "info.circle")
                .foregroundStyle(.secondary)
        case .unusable:
            Label("The client certificate files are damaged. Create or import a new certificate.", systemImage: "xmark.seal.fill")
                .foregroundStyle(.red)
        case .valid:
            Label("Valid", systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
        case .expiringSoon(let date):
            Label("Expires \(date.formatted(.relative(presentation: .named))). Renew it and give the new certificate to the server administrators in time.",
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        case .expired(let date):
            Label("Expired on \(date.formatted(date: .abbreviated, time: .omitted)). Secure connections fail until it is renewed.",
                  systemImage: "xmark.seal.fill")
                .foregroundStyle(.red)
        }
    }

    private func reload() {
        info = CertificateTrustStore.ownCertificateInfo()
        status = CertificateTrustStore.clientCertificateStatus()
    }

    /// Key generation is slow crypto work: off the main actor.
    private func run(_ work: @escaping @Sendable () -> ClientCertificateProvisioning) {
        isWorking = true
        Task {
            let result = await Task.detached(priority: .userInitiated) { work() }.value
            isWorking = false
            reload()
            switch result {
            case .created:
                ToastManager.shared.success(String(localized: "Client certificate created"))
            case .renewed:
                ToastManager.shared.success(String(localized: "Client certificate renewed"),
                                            message: String(localized: "Export it and have it trusted on your servers."))
            case .failed(let message):
                ToastManager.shared.error(String(localized: "Client certificate"), message: message)
            case .existing:
                break
            }
        }
    }

    private func export(_ format: CertificateFileFormat) {
        guard let data = CertificateTrustStore.exportOwnCertificate(format: format) else { return }
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Client Certificate")
        panel.nameFieldStringValue = "iOPCPlayer-client.\(format.rawValue)"
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue) ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
            ToastManager.shared.success(String(localized: "Certificate exported"), message: url.lastPathComponent)
        } catch {
            ToastManager.shared.error(String(localized: "Export failed"), message: error.localizedDescription)
        }
    }

    private func importPair() {
        let certPanel = NSOpenPanel()
        certPanel.title = String(localized: "Choose the Client Certificate")
        certPanel.allowedContentTypes = [.x509Certificate, .data]
        guard certPanel.runModal() == .OK, let certURL = certPanel.url else { return }
        let keyPanel = NSOpenPanel()
        keyPanel.title = String(localized: "Choose Its Private Key")
        keyPanel.message = String(localized: "Unencrypted RSA key (PEM or DER) that belongs to the certificate.")
        keyPanel.allowedContentTypes = [.data]
        guard keyPanel.runModal() == .OK, let keyURL = keyPanel.url else { return }
        do {
            let imported = try CertificateTrustStore.importClientCertificate(certificate: certURL, privateKey: keyURL)
            ToastManager.shared.success(String(localized: "Client certificate imported"), message: imported.commonName)
        } catch {
            ToastManager.shared.error(String(localized: "Import failed"), message: error.localizedDescription)
        }
        reload()
    }

    private func row(_ label: LocalizedStringKey, _ value: String, monospaced: Bool = false) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.leading)
            Text(verbatim: value)
                .font(monospaced ? .caption.monospaced() : .body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func fingerprint(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(verbatim: label)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(verbatim: value)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy fingerprint")
                .accessibilityLabel(Text("Copy \(label) fingerprint"))
            }
        }
    }
}

// Trusted servers

struct TrustedServerCertificatesSection: View {
    @State private var certificates: [CertificateDisplayInfo] = []
    @State private var expanded: Set<String> = []
    @State private var pendingRevoke: CertificateDisplayInfo?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Trusting pins a certificate by its SHA-256 fingerprint. Imported CA certificates also trust every server certificate they issued.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Import Certificate…") { importCertificate() }
            }
            if certificates.isEmpty {
                ContentUnavailableView {
                    Label("No Trusted Certificates", systemImage: "checkmark.shield")
                } description: {
                    Text("When you connect to a server over Sign or Sign & Encrypt, you'll be asked to trust its certificate. Trusted certificates appear here.")
                }
                .frame(maxWidth: .infinity, minHeight: 220)
            } else {
                List {
                    ForEach(certificates) { cert in
                        trustedRow(cert)
                    }
                }
                .listStyle(.inset)
                .frame(minHeight: 260)
            }
            if certificates.contains(where: { !$0.timeValidity().isValid }) {
                Label("Certificates outside their validity period are never accepted for a secure connection. Renew the server certificate, or check the clocks of the server and this Mac.",
                      systemImage: "calendar.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Certificate revocation lists (CRL) are not checked yet.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .onAppear(perform: reload)
        .confirmationDialog("Revoke trust for this certificate?",
                            isPresented: Binding(get: { pendingRevoke != nil }, set: { if !$0 { pendingRevoke = nil } }),
                            titleVisibility: .visible, presenting: pendingRevoke) { cert in
            Button("Revoke Trust", role: .destructive) { revoke(cert) }
            Button("Cancel", role: .cancel) {}
        } message: { cert in
            Text(verbatim: cert.commonName)
        }
    }

    private func trustedRow(_ cert: CertificateDisplayInfo) -> some View {
        let validity = cert.timeValidity()
        let (icon, color, state) = Self.presentation(validity, ignoresTime: cert.ignoresTimeValidity)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon)
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(verbatim: cert.commonName)
                            .font(.body.weight(.medium))
                        if cert.isCertificateAuthority {
                            Badge(text: "CA", color: .blue, style: .subtle)
                        }
                    }
                    Text(state)
                        .font(.caption)
                        .foregroundStyle(color)
                    Text(verbatim: cert.thumbprintGrouped)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button {
                    if expanded.contains(cert.thumbprint) { expanded.remove(cert.thumbprint) } else { expanded.insert(cert.thumbprint) }
                } label: {
                    Image(systemName: expanded.contains(cert.thumbprint) ? "chevron.up" : "info.circle")
                }
                .buttonStyle(.borderless)
                .help("Details")
                .accessibilityLabel(Text("Details for \(cert.commonName)"))
                Button(role: .destructive) {
                    pendingRevoke = cert
                } label: {
                    Label("Revoke", systemImage: "trash")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("Remove trust for this certificate")
                .accessibilityLabel(Text("Revoke trust for \(cert.commonName)"))
            }
            if expanded.contains(cert.thumbprint) {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                    detail("Issuer", cert.isSelfSigned ? String(localized: "Self-signed") : cert.issuer)
                    if let uri = cert.applicationUri { detail("Application URI", uri) }
                    if !cert.hostNames.isEmpty { detail("Host names", cert.hostNames.joined(separator: ", ")) }
                    if let nb = cert.notBefore { detail("Valid from", nb.formatted(date: .abbreviated, time: .shortened)) }
                    if let na = cert.notAfter { detail("Valid until", na.formatted(date: .abbreviated, time: .shortened)) }
                    detail("SHA-1", cert.sha1Grouped)
                }
                .font(.caption)
                .padding(.leading, 30)
            }
        }
        .padding(.vertical, 2)
    }

    /// `ignoresTime` (a time override from 2.0 betas) changes nothing: the
    /// secure channel rejects certificates outside their validity period
    /// without an override, so the row must not claim they are accepted.
    static func presentation(_ validity: CertificateTimeValidity, ignoresTime: Bool) -> (String, Color, LocalizedStringKey) {
        switch validity {
        case .valid:
            return ("checkmark.seal.fill", .green, "Trusted")
        case .expired(let date):
            return ("xmark.seal.fill", .red, "Expired \(date.formatted(date: .abbreviated, time: .omitted)), no longer accepted")
        case .notYetValid(let date):
            return ("clock.badge.exclamationmark", .orange, "Not valid before \(date.formatted(date: .abbreviated, time: .omitted)), not accepted")
        }
    }

    private func detail(_ label: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(verbatim: value).textSelection(.enabled)
        }
    }

    private func reload() {
        certificates = CertificateTrustStore.trustedCertificates()
    }

    private func revoke(_ cert: CertificateDisplayInfo) {
        if !CertificateTrustStore.untrust(cert.der) {
            ToastManager.shared.error(String(localized: "Trust could not be revoked"),
                                      message: String(localized: "The certificate file could not be removed."))
        }
        reload()
    }

    private func importCertificate() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import Server or CA Certificate")
        panel.allowedContentTypes = [.x509Certificate, .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let imported = try CertificateTrustStore.importTrustedCertificate(from: url)
            ToastManager.shared.success(String(localized: "Certificate trusted"), message: imported.commonName)
        } catch .timeInvalid(let validity) {
            // Not offered "despite its dates": the channel would reject it anyway.
            ToastManager.shared.error(String(localized: "Import failed"),
                                      message: ConnectionTrust.timeInvalidExplanation(validity)
                                          ?? CertificateStoreError.timeInvalid(validity).localizedDescription)
        } catch {
            ToastManager.shared.error(String(localized: "Import failed"), message: error.localizedDescription)
        }
        reload()
    }
}
