//
//  IntendedUseNotice.swift
//  OPC_player
//
//  Intended use: a test, diagnostics and benchmark tool, never part of a
//  control or safety function (no industrial certification). Shared by the
//  About window and the status bar so both always say the same.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

/// Title and text of the notice, without a background.
struct IntendedUseNoticeContent: View {
    var body: some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("Not for safety-critical control")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Text("iOPCPlayer is a tool for testing OPC UA connections, exploring servers and running benchmarks. It is not certified or approved for industrial use (for example to IEC 61508 or IEC 62443). Do not use it to operate, control or safeguard machines, plants or processes where a failure could harm people, damage equipment or stop production. On live plants, connect with a read-only profile.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Permanent status bar entry: as much of the label as fits, the full
/// notice in a popover on click.
struct SafetyStatusIndicator: View {
    @State private var showNotice = false

    var body: some View {
        Button {
            showNotice.toggle()
        } label: {
            // Full label, short label, then the symbol alone at narrow widths.
            ViewThatFits(in: .horizontal) {
                label(Text("Not for safety-critical control"))
                label(Text("Not safety-rated"))
                symbol
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // No layout priority: the server name and the read-only state come
        // first, the notice falls back to its short label or the symbol (the
        // full text is in the tooltip and the popover).
        .help(Text("Not for safety-critical control"))
        .accessibilityLabel(Text("Not for safety-critical control"))
        .accessibilityHint(Text("Shows the intended use of iOPCPlayer"))
        .popover(isPresented: $showNotice, arrowEdge: .top) {
            IntendedUseNoticeContent()
                .padding(DesignTokens.Spacing.lg)
                .frame(width: 380)
        }
    }

    private var symbol: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 10))
            .foregroundStyle(.orange)
    }

    private func label(_ text: Text) -> some View {
        HStack(spacing: 4) {
            symbol
            text
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
        }
    }
}
