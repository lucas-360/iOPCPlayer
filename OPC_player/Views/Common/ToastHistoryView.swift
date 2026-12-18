//
//  ToastHistoryView.swift
//  OPC_player
//
//  Popover with the app's recent messages (toasts), also after they
//  disappeared; each can be copied
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

struct ToastHistoryView: View {
    private var toasts: ToastManager { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack {
                Text("Notification History")
                    .font(.headline)
                Spacer()
                Button("Clear") { toasts.clearHistory() }
                    .controlSize(.small)
                    .disabled(toasts.history.isEmpty)
            }

            if toasts.history.isEmpty {
                ContentUnavailableView("No Notifications", systemImage: "bell.slash",
                                       description: Text("Messages of this session appear here."))
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                List(toasts.history) { record in
                    ToastHistoryRow(record: record)
                }
                .listStyle(.plain)
                .frame(minHeight: 220, maxHeight: 420)
            }
        }
        .padding()
        .frame(width: 400)
        .onAppear { toasts.markHistoryRead() }
    }
}

private struct ToastHistoryRow: View {
    let record: ToastRecord

    var body: some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Image(systemName: record.type.icon)
                .foregroundStyle(record.type.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Text(record.title)
                        .font(.callout.weight(.medium))
                    if record.count > 1 {
                        Text(verbatim: "×\(record.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Text(record.date, style: .time)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                if let message = record.message, !message.isEmpty {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Copy") { ToastView.copy(record.copyText) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "\(record.type.accessibilityName): \(record.copyText)"))
        .accessibilityAction(named: Text("Copy")) { ToastView.copy(record.copyText) }
    }
}
