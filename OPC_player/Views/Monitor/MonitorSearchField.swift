//
//  MonitorSearchField.swift
//  OPC_player
//
//  Search field of the Data Monitor that can be focused from a menu command
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

/// SearchField look, plus focus on request: the Edit > Find command (⌘F)
/// calls `requestFocus()` while the Data Monitor is the active content.
struct MonitorSearchField: View {
    @Binding var text: String
    var placeholder: LocalizedStringKey = "Search"

    @FocusState private var isFocused: Bool

    /// Posted by `requestFocus()`; the visible monitor search field takes focus.
    static let focusRequest = Notification.Name("MonitorSearchField.focusRequest")

    static func requestFocus() {
        NotificationCenter.default.post(name: focusRequest, object: nil)
    }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .focused($isFocused)
                .accessibilityLabel(Text("Search Nodes"))
                .onExitCommand {
                    // Esc clears first, then leaves the field.
                    if text.isEmpty { isFocused = false } else { text = "" }
                }

            if !text.isEmpty {
                Button {
                    withAnimation(DesignTokens.Animation.fast) {
                        text = ""
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .transition(.scale.combined(with: .opacity))
                .help(Text("Clear Search"))
                .accessibilityLabel(Text("Clear Search"))
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.sm + 2)
        .padding(.vertical, DesignTokens.Spacing.sm)
        .background(.quaternary.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.sm))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.sm)
                .strokeBorder(Color.primary.opacity(0.04), lineWidth: 1)
        )
        .onReceive(NotificationCenter.default.publisher(for: Self.focusRequest)) { _ in
            isFocused = true
        }
    }
}
