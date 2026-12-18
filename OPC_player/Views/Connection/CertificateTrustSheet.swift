//
//  CertificateTrustSheet.swift
//  OPC_player
//
//  Trust-on-first-use prompt: shown when a server presents a certificate that
//  the user has not trusted yet. Trusting pins the certificate (open62541's
//  trust list); a later change of the certificate is then rejected. The sheet
//  explains expired / not yet valid certificates (which can't be trusted:
//  the secure channel rejects them without an override) and a changed
//  certificate of a known server before anything is trusted.
//
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import AppKit
import SwiftUI

struct CertificateTrustSheet: View {
    let info: CertificateDisplayInfo
    let serverUrl: String
    let onTrust: () -> Void
    let onReject: () -> Void
    /// ApplicationUri the endpoint announced (`OPCUAEndpoint.serverApplicationUri`),
    /// compared with the certificate.
    var endpointApplicationUri: String?

    @Environment(\.dismiss) private var dismiss
    @State private var previous: CertificateDisplayInfo?
    /// Issued by a certificate authority this Mac does not trust: pinning
    /// the certificate alone fails unless the server sends the CA along.
    @State private var missingAuthorityHint: String?
    /// Measured height of `details`; nil before the first layout.
    @State private var detailsHeight: CGFloat?
    private static let maxDetailsHeight: CGFloat = 460

    init(info: CertificateDisplayInfo, serverUrl: String,
         onTrust: @escaping () -> Void, onReject: @escaping () -> Void,
         endpointApplicationUri: String? = nil) {
        self.info = info
        self.serverUrl = serverUrl
        self.onTrust = onTrust
        self.onReject = onReject
        self.endpointApplicationUri = endpointApplicationUri
    }

    private var validity: CertificateTimeValidity { info.timeValidity() }
    /// Trusted before, but no longer accepted because of its dates.
    private var wasPinned: Bool { CertificateTrustStore.isPinned(info.der) }

    private var uriMismatch: Bool {
        guard let expected = endpointApplicationUri, !expected.isEmpty, let uri = info.applicationUri else { return false }
        return uri != expected
    }

    /// DNS names and IP addresses both count; a certificate without any host
    /// entry is not flagged (many OPC UA servers only carry the URI).
    private var hostMismatch: Bool {
        guard !info.hostNames.isEmpty, let host = URLComponents(string: serverUrl)?.host else { return false }
        return !info.names(host: host)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: validity.isValid && previous == nil ? "lock.shield" : "exclamationmark.shield")
                    .font(.system(size: 28))
                    .foregroundStyle(validity.isValid && previous == nil ? .orange : .red)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                HelpLink(topic: .troubleshooting)
            }

            ScrollView {
                details
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { detailsHeight = $0 }
            }
            .frame(height: min(detailsHeight ?? Self.maxDetailsHeight, Self.maxDetailsHeight))
            .scrollBounceBehavior(.basedOnSize)

            Text("Verify the fingerprint with the server operator before trusting. Trusting pins this certificate. If it later changes, you are asked again.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button(role: .cancel) {
                    onReject()
                    dismiss()
                } label: {
                    Text("Don't Trust")
                }
                // Esc rejects. Deliberately the safe choice as the keyboard
                // default: trusting a certificate must be a conscious click,
                // not an accidental Return.
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    CertificateTrustStore.rememberServer(serverUrl, for: info.der)
                    onTrust()
                    dismiss()
                } label: {
                    Label("Trust & Connect", systemImage: "checkmark.shield")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!validity.isValid)
                .help(validity.isValid
                      ? Text("Trust this certificate and connect")
                      : Text("A certificate outside its validity period can't be used for a secure connection."))
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            previous = CertificateTrustStore.previouslyTrustedCertificate(forServer: serverUrl, presented: info.der)
        }
        .task {
            // The chain evaluation blocks; it never runs on the main thread.
            let der = info.der
            missingAuthorityHint = await Task.detached(priority: .userInitiated) {
                ConnectionTrust.missingAuthorityHint(for: der)
            }.value
        }
    }

    /// Warnings and certificate details. They scroll when they grow taller
    /// than the screen allows (a changed CA-signed certificate with
    /// mismatches and long translations), so the buttons stay reachable.
    private var details: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let previous {
                warning(color: .red, icon: "arrow.triangle.2.circlepath") {
                    Text("The server presented a different certificate than the one trusted before.")
                        .fontWeight(.semibold)
                    Text("This is expected after the server's certificate was renewed. If nobody renewed it, someone may be intercepting the connection. Compare the fingerprint with the server operator.")
                    Text("Previously trusted: \(previous.commonName), SHA-256 \(String(previous.thumbprintGrouped.prefix(23)))…")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }

            switch validity {
            case .valid:
                EmptyView()
            case .expired(let date):
                warning(color: .red, icon: "calendar.badge.exclamationmark") {
                    Text("Expired on \(date.formatted(date: .abbreviated, time: .shortened)) (\(date, format: .relative(presentation: .named))).")
                        .fontWeight(.semibold)
                    Text("This certificate can't be trusted: secure connections never accept a certificate outside its validity period, and there is no override. Ask the operator to renew the server certificate, or check the clocks of the server and this Mac.")
                }
            case .notYetValid(let date):
                warning(color: .orange, icon: "clock.badge.exclamationmark") {
                    Text("Only valid from \(date.formatted(date: .abbreviated, time: .shortened)).")
                        .fontWeight(.semibold)
                    Text("This certificate can't be trusted yet: secure connections never accept a certificate outside its validity period. The clock of the server (when it created the certificate) or of this Mac is probably wrong. Check both clocks, or renew the server certificate.")
                }
            }

            if let missingAuthorityHint {
                warning(color: .orange, icon: "building.columns") {
                    Text("Issued by a certificate authority")
                        .fontWeight(.semibold)
                    Text(missingAuthorityHint)
                }
            }

            if uriMismatch || hostMismatch {
                warning(color: .orange, icon: "exclamationmark.triangle") {
                    if uriMismatch {
                        Text("The ApplicationUri in the certificate (\(info.applicationUri ?? "")) differs from the one the server announces (\(endpointApplicationUri ?? "")). Strict clients reject this.")
                    }
                    if hostMismatch {
                        Text("The certificate does not name the host of \(serverUrl) (it names \(info.hostNames.joined(separator: ", "))).")
                    }
                }
            }

            GroupBox {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    detailRow("Server", serverUrl)
                    detailRow("Subject", info.commonName)
                    if !info.issuer.isEmpty {
                        detailRow("Issuer", info.isSelfSigned ? String(localized: "Self-signed") : info.issuer)
                    }
                    if let uri = info.applicationUri {
                        detailRow("Application URI", uri)
                    }
                    if let nb = info.notBefore {
                        detailRow("Valid from", nb.formatted(date: .abbreviated, time: .shortened),
                                  highlight: { if case .notYetValid = validity { return true } else { return false } }())
                    }
                    if let na = info.notAfter {
                        detailRow("Valid until", na.formatted(date: .abbreviated, time: .shortened),
                                  highlight: { if case .expired = validity { return true } else { return false } }())
                    }
                    if let bits = info.keySizeBits {
                        detailRow("Key", String(localized: "RSA \(bits) bit"))
                    }
                    fingerprintRow("SHA-256", info.thumbprintLines, spoken: info.thumbprintGrouped)
                    fingerprintRow("SHA-1", info.sha1Lines, spoken: info.sha1Grouped)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
    private var title: LocalizedStringKey {
        if previous != nil { return "The server certificate has changed" }
        switch validity {
        case .valid: return "Trust this server certificate?"
        case .expired: return wasPinned ? "The trusted certificate has expired" : "The server certificate has expired"
        case .notYetValid: return "The server certificate is not valid yet"
        }
    }

    private var subtitle: LocalizedStringKey {
        if wasPinned && !validity.isValid {
            return "You trusted this certificate before; it is no longer accepted because of its dates."
        }
        return "The server presented a certificate that is not yet trusted."
    }

    private func warning<Content: View>(color: Color, icon: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                content()
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private func detailRow(_ label: LocalizedStringKey, _ value: String, highlight: Bool = false) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.leading)
            Text(value)
                .foregroundStyle(highlight ? Color.red : Color.primary)
                .fontWeight(highlight ? .semibold : .regular)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func fingerprintRow(_ label: String, _ lines: String, spoken: String) -> some View {
        GridRow {
            Text(verbatim: label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.leading)
            CertificateFingerprintText(algorithm: label, lines: lines, grouped: spoken)
        }
    }
}

/// A fingerprint in lines of whole bytes, shown unwrapped, with a copy
/// button. Selecting the text copies the line break as well, so the button
/// puts the single-line form on the pasteboard for comparing by pasting;
/// VoiceOver reads the single-line form too.
struct CertificateFingerprintText: View {
    /// "SHA-256" or "SHA-1".
    let algorithm: String
    let lines: String
    let grouped: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: lines)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize()
                .accessibilityLabel(Text(verbatim: grouped))
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(grouped, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help("Copy fingerprint")
            .accessibilityLabel(Text("Copy \(algorithm) fingerprint"))
        }
    }
}
