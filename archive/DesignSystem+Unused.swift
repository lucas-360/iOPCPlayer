//
//  DesignSystem+Unused.swift
//  OPC_player (archive, not compiled)
//
//  Unused DesignSystem building blocks moved out of
//  OPC_player/Views/Common/DesignSystem.swift. This folder is outside the
//  synchronized source group, so nothing here is built. To restore a piece,
//  move it back into DesignSystem.swift.
//  Author: Lucas Abdulwahed
//

import SwiftUI
import Charts

// Unused design tokens

extension DesignTokens.Spacing {
    static let xxxl: CGFloat = 32
}

extension DesignTokens.Radius {
    static let xl: CGFloat = 18
    static let full: CGFloat = 9999
}

extension DesignTokens {
    // Icon Sizes
    enum IconSize {
        static let xs: CGFloat = 10
        static let sm: CGFloat = 12
        static let md: CGFloat = 14
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 24
    }

    // Semantic materials (never referenced; GlassLayer.material is used instead)
    enum Materials {
        static let card: some ShapeStyle = .regularMaterial
        static let toolbar: some ShapeStyle = .bar
        static let sidebar: some ShapeStyle = .thinMaterial
        static let elevated: some ShapeStyle = .thickMaterial
        static let overlay: some ShapeStyle = .ultraThinMaterial
    }
}

extension DesignTokens.Animation {
    static let slow: SwiftUI.Animation = .easeInOut(duration: 0.35)
    static let bouncy: SwiftUI.Animation = .spring(response: 0.4, dampingFraction: 0.65)
}

// Unused colours

extension Color {
    static let nodeObject = Color.blue
    static let nodeObjectType = Color.purple
    static let nodeVariableType = Color.teal
    static let nodeReferenceType = Color.indigo
    static let nodeDataType = Color.pink
    static let nodeView = Color.cyan

    static let surfacePrimary = Color(nsColor: .controlBackgroundColor)
    static let surfaceSecondary = Color(nsColor: .windowBackgroundColor)
    static let surfaceElevated = Color(nsColor: .underPageBackgroundColor)
}

// Unused fonts

extension Font {
    static let nodeTitle = Font.subheadline
    static let nodeSubtitle = Font.caption2
    static let statusBar = Font.caption
    static let monoDetail = Font.system(.caption, design: .monospaced)
}

// Unused components

/// Icon button with consistent styling
struct IconButton: View {
    let icon: String
    var size: DesignTokens.IconSize.Type = DesignTokens.IconSize.self
    var action: () -> Void
    var isDisabled: Bool = false
    var tooltip: String? = nil

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14))
        }
        .buttonStyle(.borderless)
        .disabled(isDisabled)
        .help(tooltip ?? "")
    }
}

/// Card container with consistent styling
struct CardView<Content: View>: View {
    let content: Content
    var padding: CGFloat = DesignTokens.Spacing.md
    var isSelected: Bool = false
    var onClick: (() -> Void)?

    init(
        isSelected: Bool = false,
        padding: CGFloat = DesignTokens.Spacing.md,
        onClick: (() -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.content = content()
        self.padding = padding
        self.isSelected = isSelected
        self.onClick = onClick
    }

    var body: some View {
        Group {
            if let onClick = onClick {
                Button(action: onClick) {
                    cardContent
                }
                .buttonStyle(.plain)
            } else {
                cardContent
            }
        }
    }

    private var cardContent: some View {
        content
            .padding(padding)
            .background {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                    .fill(isSelected ? Color.accentColor.opacity(0.08) : .clear)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
            }
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.5) : Color.primary.opacity(0.06), lineWidth: 1)
            )
    }
}

/// Loading state indicator
struct LoadingView: View {
    var message: String = "Loading…"

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.md) {
            ProgressView()
                .controlSize(.regular)

            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Info row for displaying key-value pairs with copy feedback
struct DetailInfoRow: View {
    let label: String
    let value: String
    var icon: String? = nil
    var valueColor: Color = .primary
    var canCopy: Bool = false

    @State private var showCopied = false

    var body: some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            if let icon = icon {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(width: 16)
            }

            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 100, alignment: .leading)

            Text(value)
                .font(.caption)
                .foregroundStyle(valueColor)
                .textSelection(.enabled)

            Spacer()

            if canCopy {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                    withAnimation(DesignTokens.Animation.fast) {
                        showCopied = true
                    }
                    // Reset the copy feedback via structured concurrency.
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        withAnimation(DesignTokens.Animation.fast) {
                            showCopied = false
                        }
                    }
                } label: {
                    Image(systemName: showCopied ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                        .foregroundStyle(showCopied ? .green : .secondary)
                }
                .buttonStyle(.plain)
                .help("Copy to clipboard")
                .contentTransition(.symbolEffect(.replace))
            }
        }
    }
}

/// Applies consistent card styling
struct CardModifier: ViewModifier {
    var isSelected: Bool = false
    var padding: CGFloat = DesignTokens.Spacing.md

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                    .fill(isSelected ? Color.accentColor.opacity(0.08) : .clear)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
            }
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.5) : Color.primary.opacity(0.06), lineWidth: 1)
            )
    }
}

extension View {
    func cardStyle(isSelected: Bool = false, padding: CGFloat = DesignTokens.Spacing.md) -> some View {
        modifier(CardModifier(isSelected: isSelected, padding: padding))
    }
}

/// Applies toolbar background
struct ToolbarBackgroundModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, DesignTokens.Spacing.xs)
            .background(.regularMaterial)
    }
}

extension View {
    func toolbarBackground() -> some View {
        modifier(ToolbarBackgroundModifier())
    }
}

/// Subtle hover highlight modifier for interactive elements
struct HoverHighlightModifier: ViewModifier {
    var cornerRadius: CGFloat = DesignTokens.Radius.sm
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(isHovered ? Color.primary.opacity(0.04) : Color.clear)
            )
            .onHover { hovering in
                withAnimation(DesignTokens.Animation.fast) {
                    isHovered = hovering
                }
            }
    }
}

extension View {
    func hoverHighlight(cornerRadius: CGFloat = DesignTokens.Radius.sm) -> some View {
        modifier(HoverHighlightModifier(cornerRadius: cornerRadius))
    }
}

/// Live value display with formatting
struct LiveValueDisplay: View {
    let value: String
    let dataType: String
    var quality: DataQualityIndicator.Quality = .good
    var trend: TrendIndicatorView.Trend? = nil
    var fontSize: Font = .title2

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Text(value)
                .font(fontSize)
                .fontWeight(.semibold)
                .foregroundStyle(quality == .good ? .primary : quality.color)
                .monospacedDigit()
                .contentTransition(.numericText())

            if let trend = trend {
                TrendIndicatorView(trend: trend)
            }

            Badge(verbatim: dataType, color: .blue, style: .subtle)
        }
    }
}

/// Breadcrumb item representing a node in the path
struct BreadcrumbItem: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let nodeId: String?
    let icon: String?

    static func == (lhs: BreadcrumbItem, rhs: BreadcrumbItem) -> Bool {
        lhs.id == rhs.id && lhs.nodeId == rhs.nodeId
    }
}

/// Navigation breadcrumbs view showing current node path
struct BreadcrumbsView: View {
    let items: [BreadcrumbItem]
    let onItemTap: (BreadcrumbItem) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DesignTokens.Spacing.xxs) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    HStack(spacing: DesignTokens.Spacing.xxs) {
                        if index > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.quaternary)
                                .accessibilityHidden(true)
                        }

                        Button {
                            onItemTap(item)
                        } label: {
                            HStack(spacing: DesignTokens.Spacing.xs) {
                                if let icon = item.icon {
                                    Image(systemName: icon)
                                        .font(.system(size: 10))
                                }

                                Text(item.title)
                                    .font(.system(size: 11, weight: index == items.count - 1 ? .medium : .regular))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, DesignTokens.Spacing.sm)
                            .padding(.vertical, DesignTokens.Spacing.xs)
                            .background(
                                index == items.count - 1
                                    ? Color.accentColor.opacity(0.12)
                                    : Color.secondary.opacity(0.06)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.sm))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(index == items.count - 1 ? .primary : .secondary)
                        .accessibilityLabel("Navigate to \(item.title)")
                    }
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.sm)
        }
        .frame(height: 28)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Breadcrumb navigation")
    }
}

/// Accessible icon button with proper labeling
struct AccessibleIconButton: View {
    let icon: String
    let label: String
    let action: () -> Void
    var isDisabled: Bool = false
    var keyboardShortcut: KeyboardShortcut? = nil

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14))
        }
        .buttonStyle(.borderless)
        .disabled(isDisabled)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isButton)
        .if(keyboardShortcut != nil) { view in
            view.keyboardShortcut(keyboardShortcut!)
        }
    }
}

/// Accessible navigation link
struct AccessibleNavigationItem<Content: View>: View {
    let label: String
    let icon: String
    let isSelected: Bool
    let content: () -> Content
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: icon)
                    .font(.system(size: 14))
                    .frame(width: 20)
                    .accessibilityHidden(true)

                content()

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

/// Focus ring modifier for keyboard navigation
struct FocusRingModifier: ViewModifier {
    let isFocused: Bool

    func body(content: Content) -> some View {
        content
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md)
                    .strokeBorder(Color.accentColor, lineWidth: isFocused ? 2 : 0)
            )
            .animation(DesignTokens.Animation.fast, value: isFocused)
    }
}

extension View {
    func focusRing(_ isFocused: Bool) -> some View {
        modifier(FocusRingModifier(isFocused: isFocused))
    }

    @ViewBuilder
    func `if`<Transform: View>(_ condition: Bool, transform: (Self) -> Transform) -> some View {
        if condition {
            transform(self)
        } else {
            self
        }
    }
}

// From OPC_player/Views/History/DataHistoryView.swift (never used)

struct DataTrendChartView: View {
    let dataPoints: [StoredDataChange]

    var body: some View {
        Chart {
            ForEach(dataPoints) { point in
                if let value = Double(point.value ?? "") {
                    LineMark(
                        x: .value("Time", parseTimestamp(point.timestamp)),
                        y: .value("Value", value)
                    )
                    .foregroundStyle(.blue)
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic) { _ in
                AxisGridLine()
                AxisValueLabel(format: .dateTime.hour().minute())
            }
        }
    }

    private func parseTimestamp(_ timestamp: String) -> Date {
        ISO8601DateFormatter().date(from: timestamp) ?? Date()
    }
}
