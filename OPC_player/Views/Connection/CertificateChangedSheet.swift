//
//  CertificateChangedSheet.swift
//  OPC_player
//
//  Shown when a server that was trusted before presents a different
//  certificate. Unlike the first-contact prompt this is a warning: Cancel is
//  the default, and replacing the pinned certificate needs a second
//  confirmation. A new certificate outside its validity period can't be
//  accepted at all (the secure channel rejects it without an override); the
//  sheet then only explains what helps.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct CertificateChangedSheet: View {
    let previous: CertificateDisplayInfo
    let presented: CertificateDisplayInfo
    let serverUrl: String
    /// The user confirmed twice: replace the old pin and connect.
    let onReplace: () -> Void
    let onCancel: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var confirmReplace = false

    private var presentedValidity: CertificateTimeValidity { presented.timeValidity() }
    private var canReplace: Bool { presentedValidity.isValid }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("The server certificate has changed")
                        .font(.headline)
                    Text(verbatim: serverUrl)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            Text("This server presented a different certificate than the one you trusted before. That is expected after the operator renewed the certificate. If nobody did, someone may be intercepting the connection and could read your password.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))

            certificateBox("Previously trusted", previous)
            certificateBox("Presented now", presented)

            if let datesWarning = ConnectionTrust.timeInvalidExplanation(presentedValidity) {
                Label {
                    Text(datesWarning)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "calendar.badge.exclamationmark")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                }
                .font(.callout)
            }

            Text("Compare the new SHA-256 fingerprint with the server operator before you replace the trusted certificate.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Replace Trusted Certificate…", role: .destructive) {
                    confirmReplace = true
                }
                .disabled(!canReplace)
                .help(canReplace
                      ? Text("Trust the new certificate instead of the old one")
                      : Text("A certificate outside its validity period can't be used for a secure connection."))
                Spacer()
                // Return cancels: replacing must be a deliberate click, away
                // from the default button place at the right edge.
                Button("Cancel") { cancel() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        .background {
            // Esc cancels as well.
            Button("Cancel") { cancel() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .confirmationDialog("Replace the trusted certificate of this server?",
                            isPresented: $confirmReplace, titleVisibility: .visible) {
            Button("Replace and Connect", role: .destructive) {
                // Re-checked: the dates may have run out while the sheet was open.
                if presentedValidity.isValid { onReplace() } else { onCancel() }
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            // Whether the old certificate leaves the trust list depends on
            // other servers using it, so the text only promises the new pin.
            Text("Only the new certificate (SHA-256 \(String(presented.thumbprintGrouped.prefix(23)))…) is accepted for this server from now on.")
        }
    }

    private func cancel() {
        onCancel()
        dismiss()
    }

    private func certificateBox(_ title: LocalizedStringKey, _ info: CertificateDisplayInfo) -> some View {
        GroupBox {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                row("Subject", info.commonName)
                if !info.issuer.isEmpty {
                    row("Issuer", info.isSelfSigned ? String(localized: "Self-signed") : info.issuer)
                }
                if let notBefore = info.notBefore, let notAfter = info.notAfter {
                    row("Valid", "\(notBefore.formatted(date: .abbreviated, time: .omitted)) – \(notAfter.formatted(date: .abbreviated, time: .omitted))",
                        highlight: !info.timeValidity().isValid)
                }
                GridRow {
                    Text(verbatim: "SHA-256")
                        .foregroundStyle(.secondary)
                    // Whole bytes per line: the text never wraps inside a pair.
                    CertificateFingerprintText(algorithm: "SHA-256", lines: info.thumbprintLines,
                                               grouped: info.thumbprintGrouped)
                }
            }
            .font(.callout)
            .padding(4)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(title).font(.subheadline.weight(.semibold))
        }
        .accessibilityElement(children: .combine)
    }

    private func row(_ label: LocalizedStringKey, _ value: String, highlight: Bool = false) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
            Text(value)
                .foregroundStyle(highlight ? Color.red : Color.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
