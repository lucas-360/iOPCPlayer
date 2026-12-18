//
//  DesignSystem.swift
//  OPC_player
//
//  Shared design system with consistent tokens, components, and styles
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI
import Charts

// Design Tokens

enum DesignTokens {
    // Spacing
    enum Spacing {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 24
    }

    // Corner Radius - slightly increased for modern feel
    enum Radius {
        static let sm: CGFloat = 6
        static let md: CGFloat = 10
        static let lg: CGFloat = 14
    }

    // Animation - refined for smoother feel
    enum Animation {
        static let fast: SwiftUI.Animation = .easeInOut(duration: 0.15)
        static let normal: SwiftUI.Animation = .easeInOut(duration: 0.25)
        static let spring: SwiftUI.Animation = .spring(response: 0.35, dampingFraction: 0.75)
        static let snappy: SwiftUI.Animation = .snappy(duration: 0.2)
    }
}

// Liquid Glass helpers
//
// `liquidGlassBackground` is the single point of change for the app's glass
// treatment: small floating surfaces get the real `.glassEffect()`, structural
// full-bleed chrome gets the flat system material.

/// Hierarchy of background surfaces in the app.
enum GlassLayer {
    case sidebar    // thin
    case card       // regular
    case toolbar    // bar
    case elevated   // thick
    case overlay    // ultraThin

    /// Flat system material for this layer (structural chrome and plain fills).
    var material: Material {
        switch self {
        case .sidebar:  return .thin
        case .card:     return .regular
        case .toolbar:  return .bar
        case .elevated: return .thick
        case .overlay:  return .ultraThin
        }
    }

    /// The Liquid Glass style for this layer. `clear` reads as the most
    /// translucent (overlays/HUDs), `regular` for structural surfaces.
    var glass: Glass {
        switch self {
        case .overlay:  return .clear
        default:        return .regular
        }
    }

    /// Structural full-bleed chrome (toolbars/status bars) that should use the
    /// flat `.bar` material instead of a stacked `.glassEffect` (avoids the
    /// glass-on-glass anti-pattern over the window's behind-window vibrancy).
    var usesFlatChrome: Bool {
        switch self {
        case .toolbar, .elevated: return true
        case .sidebar, .card, .overlay: return false
        }
    }
}

extension View {
    /// Apply a Liquid-Glass background for the given layer. Centralised so
    /// every call site inherits the same treatment.
    @ViewBuilder
    func liquidGlassBackground(
        _ layer: GlassLayer = .card,
        in shape: some Shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md),
        tint: Color? = nil
    ) -> some View {
        if layer.usesFlatChrome {
            // Full-bleed bars sit over the window's behind-window vibrancy; a
            // second .glassEffect there is "glass on glass" (washes out, hurts
            // contrast), so they use the flat chrome material instead.
            self.background(layer.material, in: shape)
        } else {
            self.glassEffect(layer.glass.tint(tint), in: shape)
        }
    }
}

// Semantic Colors

extension Color {
    // Status Colors
    static let statusConnected = Color.green
    static let statusConnecting = Color.orange
    static let statusDisconnected = Color.secondary
    static let statusError = Color.red
    static let statusWarning = Color.accessibleYellow

    // Node Class Colors
    static let nodeVariable = Color.green
    static let nodeMethod = Color.orange

    // Security Colors
    static let securityNone = Color.orange
    static let securitySign = Color.accessibleYellow
    static let securitySignEncrypt = Color.green

    static let separator = Color.primary.opacity(0.08)

    /// Yellow that stays legible as text/symbol colour: system yellow in Dark
    /// Mode, a darker amber in Light Mode (plain yellow fails contrast there).
    static let accessibleYellow = Color(nsColor: NSColor(name: nil, dynamicProvider: accessibleYellowProvider))

    /// Solid background for filled badges carrying white text; darkened so
    /// light hues (green, orange, yellow) keep readable contrast.
    static func filledBadgeBackground(_ color: Color) -> Color {
        color.mix(with: .black, by: 0.4)
    }

    /// Semantic colour for an OPC UA event/alarm severity (UA Part 5: 1…1000).
    /// Single source of truth so every severity indicator stays consistent
    /// instead of each call site hard-coding its own green/red scale.
    static func eventSeverity(_ severity: Int) -> Color {
        switch severity {
        case ..<300:    return .statusDisconnected  // trace / low
        case 300..<500: return .blue                // info
        case 500..<700: return .statusWarning       // medium
        case 700..<900: return .statusConnecting    // high
        default:        return .statusError         // critical
        }
    }
}

/// Appearance-dependent yellow for `Color.accessibleYellow`. Nonisolated because
/// AppKit may resolve dynamic colours off the main thread.
private nonisolated func accessibleYellowProvider(_ appearance: NSAppearance) -> NSColor {
    if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
        return .systemYellow
    }
    return NSColor(srgbRed: 0.58, green: 0.38, blue: 0.0, alpha: 1.0)
}

// Typography Extensions

extension Font {
    static let sectionHeader = Font.system(size: 11, weight: .semibold, design: .default)
    static let badgeText = Font.system(size: 9, weight: .semibold)
    static let toolbarIcon = Font.system(size: 14)
}

// Reusable Components

/// A consistent section header used throughout the app
struct SectionHeader: View {
    // LocalizedStringKey so section titles localize via the catalog;
    // .textCase(.uppercase) handles the casing (don't pre-uppercase a String).
    let title: LocalizedStringKey
    let icon: String?
    var action: (() -> Void)?
    var actionIcon: String?
    /// VoiceOver name of the icon-only action button.
    var actionLabel: LocalizedStringKey?

    init(_ title: LocalizedStringKey, icon: String? = nil, action: (() -> Void)? = nil,
         actionIcon: String? = nil, actionLabel: LocalizedStringKey? = nil) {
        self.title = title
        self.icon = icon
        self.action = action
        self.actionIcon = actionIcon
        self.actionLabel = actionLabel
    }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            if let icon = icon {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
            }

            Text(title)
                .font(.sectionHeader)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .tracking(0.5)

            Spacer()

            if let action = action, let actionIcon = actionIcon {
                Button(action: action) {
                    Image(systemName: actionIcon)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(Text(actionLabel ?? title))
                .accessibilityLabel(Text(actionLabel ?? title))
            }
        }
    }
}

/// As wide as its content needs, at most `maxWidth`, and narrower (down to
/// `minWidth`) only when the row has no more room. Unlike a flexible frame
/// it never grows past the content, so a following button or badge sits
/// right after the text instead of behind a gap.
struct CappedWidthLayout: Layout {
    var minWidth: CGFloat = 0
    var maxWidth: CGFloat

    static func width(ideal: CGFloat, proposed: CGFloat?, minWidth: CGFloat, maxWidth: CGFloat) -> CGFloat {
        let capped = min(ideal, maxWidth)
        guard let proposed else { return capped }
        return max(min(capped, proposed), min(minWidth, capped))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(.unspecified)
        let width = Self.width(ideal: ideal.width, proposed: proposal.width, minWidth: minWidth, maxWidth: maxWidth)
        let size = child.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
        return CGSize(width: width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                    proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

/// Consistent badge component
struct Badge: View {
    private let text: Text
    var color: Color = .accentColor
    var style: BadgeStyle = .filled

    enum BadgeStyle {
        case filled, outlined, subtle
    }

    init(text: LocalizedStringKey, color: Color = .accentColor, style: BadgeStyle = .filled) {
        self.text = Text(text)
        self.color = color
        self.style = style
    }

    /// For runtime values (node names, data types, counts) that must not be localized.
    init(verbatim text: String, color: Color = .accentColor, style: BadgeStyle = .filled) {
        self.text = Text(verbatim: text)
        self.color = color
        self.style = style
    }

    var body: some View {
        text
            .font(.badgeText)
            // A count or type name never wraps into a tall capsule; a long
            // name in a narrow cell is shortened in the middle instead of
            // running past the cell.
            .lineLimit(1)
            .truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, DesignTokens.Spacing.xxs + 1)
            .background(background)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(borderColor, lineWidth: style == .outlined ? 1 : 0)
            )
    }

    private var foregroundColor: Color {
        switch style {
        case .filled: return .white
        case .outlined: return color
        case .subtle: return color
        }
    }

    private var background: Color {
        switch style {
        case .filled: return .filledBadgeBackground(color)
        case .outlined: return .clear
        case .subtle: return color.opacity(0.12)
        }
    }

    private var borderColor: Color {
        switch style {
        case .outlined: return color.opacity(0.5)
        default: return .clear
        }
    }
}

/// Traffic-light connection state without animation: green connected,
/// yellow connecting or reconnecting, red not connected or failed.
struct ConnectionLight: View {
    /// Light of a connection, including a stopped automatic reconnect.
    static func phase(of viewModel: MainViewModel) -> Phase {
        phase(for: viewModel.connectionState, reconnecting: viewModel.isReconnecting,
              reconnectStopped: AttentionRules.reconnectStopped(viewModel))
    }

    enum Phase { case connected, connecting, disconnected, failed }

    let phase: Phase
    var size: CGFloat = 10

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    /// `reconnectStopped`: down on a permanent error, not disconnected on purpose.
    static func phase(for state: OPCUAConnectionState, reconnecting: Bool, reconnectStopped: Bool = false) -> Phase {
        if reconnecting { return .connecting }
        switch state {
        case .connected: return .connected
        case .connecting: return .connecting
        case .disconnected: return reconnectStopped ? .failed : .disconnected
        case .error: return .failed
        }
    }

    var color: Color {
        switch phase {
        case .connected: return .green
        case .connecting: return .yellow
        case .disconnected, .failed: return .red
        }
    }

    var body: some View {
        Group {
            if differentiateWithoutColor {
                Image(systemName: symbolName)
                    .font(.system(size: size * 1.3, weight: .semibold))
                    .foregroundStyle(color)
            } else {
                Circle()
                    .fill(color.gradient)
                    .frame(width: size, height: size)
                    .overlay(Circle().strokeBorder(.black.opacity(0.15), lineWidth: 0.5))
            }
        }
        .accessibilityHidden(true)
    }

    private var symbolName: String {
        switch phase {
        case .connected: return "checkmark.circle.fill"
        case .connecting: return "ellipsis.circle.fill"
        case .disconnected: return "minus.circle.fill"
        case .failed: return "xmark.circle.fill"
        }
    }
}

/// Status indicator dot with refined pulse animation. Shows a distinct symbol
/// when "Differentiate without colour" is on and skips the pulse under
/// "Reduce motion".
struct StatusDot: View {
    let status: StatusType
    var size: CGFloat = 8
    var showPulse: Bool = false
    /// Overrides the default VoiceOver name (e.g. "Enabled" for monitored items).
    var accessibilityName: LocalizedStringKey? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    enum StatusType {
        case connected, connecting, disconnected, error, warning

        var color: Color {
            switch self {
            case .connected: return .statusConnected
            case .connecting: return .statusConnecting
            case .disconnected: return .statusDisconnected
            case .error: return .statusError
            case .warning: return .statusWarning
            }
        }

        /// Shape-coded symbol so the state doesn't rely on colour alone.
        var symbolName: String {
            switch self {
            case .connected: return "checkmark.circle.fill"
            case .connecting: return "ellipsis.circle.fill"
            case .disconnected: return "minus.circle"
            case .error: return "xmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            }
        }

        var accessibilityName: LocalizedStringKey {
            switch self {
            case .connected: return "Connected"
            case .connecting: return "Connecting…"
            case .disconnected: return "Disconnected"
            case .error: return "Error"
            case .warning: return "Warning"
            }
        }
    }

    @State private var isPulsing = false

    var body: some View {
        ZStack {
            if showPulse && status == .connecting && !reduceMotion {
                Circle()
                    .fill(status.color.opacity(0.3))
                    .frame(width: size * 2.5, height: size * 2.5)
                    .scaleEffect(isPulsing ? 1.5 : 1)
                    .opacity(isPulsing ? 0 : 0.6)
                    .onAppear {
                        withAnimation(.easeOut(duration: 1.2).repeatForever(autoreverses: false)) {
                            isPulsing = true
                        }
                    }
            }

            if differentiateWithoutColor {
                Image(systemName: status.symbolName)
                    .font(.system(size: size * 1.5, weight: .semibold))
                    .foregroundStyle(status.color)
            } else {
                Circle()
                    .fill(status.color)
                    .frame(width: size, height: size)
                    .shadow(color: status.color.opacity(0.4), radius: size / 2, y: 0)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(Text(accessibilityName ?? status.accessibilityName))
    }
}

/// Polished empty state placeholder with animated icon
struct EmptyStateView: View {
    let icon: String
    let title: LocalizedStringKey
    // Localized via the catalog. All call sites pass static literals; there is
    // no dynamic message/actionTitle, so no verbatim overload is needed.
    var message: LocalizedStringKey? = nil
    var actionTitle: LocalizedStringKey? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.xl) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.06))
                    .frame(width: 100, height: 100)

                Circle()
                    .fill(Color.accentColor.opacity(0.04))
                    .frame(width: 76, height: 76)

                // Static on purpose: an endless pulse kept the window
                // redrawing (energy use) while an empty state was visible.
                Image(systemName: icon)
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: DesignTokens.Spacing.sm) {
                Text(title)
                    .font(.title3)
                    .fontWeight(.semibold)

                if let message = message {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                        .lineSpacing(2)
                }
            }

            if let actionTitle = actionTitle, let action = action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Toolbar divider
struct ToolbarDivider: View {
    var height: CGFloat = 16

    var body: some View {
        Divider()
            .frame(height: height)
    }
}

/// Refined search field with subtle border and clear animation
struct SearchField: View {
    @Binding var text: String
    var placeholder: LocalizedStringKey = "Search…"
    var onSubmit: (() -> Void)?

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.tertiary)

            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .onSubmit {
                    onSubmit?()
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
    }
}

/// Chip/Tag component for filters with refined styling
struct Chip: View {
    private let labelText: Text
    var icon: String? = nil
    var color: Color = .accentColor
    var onRemove: (() -> Void)?

    init(label: LocalizedStringKey, icon: String? = nil, color: Color = .accentColor, onRemove: (() -> Void)? = nil) {
        self.labelText = Text(label)
        self.icon = icon
        self.color = color
        self.onRemove = onRemove
    }

    /// For runtime values (search terms, counts) that must not be localized.
    init(verbatim label: String, icon: String? = nil, color: Color = .accentColor, onRemove: (() -> Void)? = nil) {
        self.labelText = Text(verbatim: label)
        self.icon = icon
        self.color = color
        self.onRemove = onRemove
    }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            if let icon = icon {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .medium))
            }

            labelText
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)

            if let onRemove = onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                }
                .buttonStyle(.plain)
                .help(Text("Remove Filter"))
                .accessibilityLabel(Text("Remove Filter"))
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.sm + 2)
        .padding(.vertical, DesignTokens.Spacing.xs + 1)
        .background(color.opacity(0.12))
        .foregroundStyle(color)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(color.opacity(0.15), lineWidth: 0.5)
        )
    }
}

/// Expandable section with animated chevron rotation
struct ExpandableSection<Content: View>: View {
    let title: LocalizedStringKey
    var icon: String? = nil
    @Binding var isExpanded: Bool
    let content: Content

    init(
        _ title: LocalizedStringKey,
        icon: String? = nil,
        isExpanded: Binding<Bool>,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.icon = icon
        self._isExpanded = isExpanded
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(DesignTokens.Animation.spring) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 12)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))

                    if let icon = icon {
                        Image(systemName: icon)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Text(title)
                        .font(.subheadline)
                        .fontWeight(.medium)

                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                content
                    .padding(.leading, DesignTokens.Spacing.xl)
                    .padding(.top, DesignTokens.Spacing.sm)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

// Keyboard Shortcuts

struct KeyboardShortcuts {
    static let goBack = KeyboardShortcut("[", modifiers: .command)
    static let goForward = KeyboardShortcut("]", modifiers: .command)
    static let refresh = KeyboardShortcut("r", modifiers: .command)
}

// Data Monitoring Components

/// Sparkline chart for displaying value trends in a compact form
struct SparklineView: View {
    let values: [Double]
    var color: Color = .accentColor
    var showCurrentValue: Bool = false
    var height: CGFloat = 30

    var body: some View {
        if values.count >= 2 {
            Chart {
                ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                    LineMark(
                        x: .value("Index", index),
                        y: .value("Value", value)
                    )
                    .interpolationMethod(.catmullRom)
                    .foregroundStyle(color.gradient)

                    AreaMark(
                        x: .value("Index", index),
                        y: .value("Value", value)
                    )
                    .interpolationMethod(.catmullRom)
                    .foregroundStyle(color.opacity(0.08).gradient)
                }
            }
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartLegend(.hidden)
            .frame(height: height)
        } else {
            // Placeholder when not enough data
            RoundedRectangle(cornerRadius: DesignTokens.Radius.sm)
                .fill(Color.secondary.opacity(0.06))
                .frame(height: height)
                .overlay(
                    Text("Collecting data…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                )
        }
    }
}

/// Trend indicator showing value direction
struct TrendIndicatorView: View {
    let trend: Trend
    var size: CGFloat = 12

    enum Trend: Equatable {
        case up
        case down
        case stable
        case unknown

        var icon: String {
            switch self {
            case .up: return "arrow.up.right"
            case .down: return "arrow.down.right"
            case .stable: return "arrow.right"
            case .unknown: return "minus"
            }
        }

        var color: Color {
            switch self {
            case .up: return .green
            case .down: return .red
            case .stable: return .secondary
            case .unknown: return .secondary
            }
        }

        var accessibilityName: LocalizedStringKey {
            switch self {
            case .up: return "Rising"
            case .down: return "Falling"
            case .stable: return "Stable"
            case .unknown: return "No trend"
            }
        }
    }

    var body: some View {
        Image(systemName: trend.icon)
            .font(.system(size: size, weight: .bold))
            .foregroundStyle(trend.color)
            .accessibilityLabel(Text(trend.accessibilityName))
    }

    static func calculate(from values: [Double]) -> Trend {
        guard values.count >= 2 else { return .unknown }
        let last = values.last!
        let previous = values[values.count - 2]
        let threshold = abs(previous) * 0.001 // 0.1% change threshold

        if last > previous + threshold {
            return .up
        } else if last < previous - threshold {
            return .down
        }
        return .stable
    }
}

/// Data quality indicator
struct DataQualityIndicator: View {
    let quality: Quality
    var showLabel: Bool = false

    enum Quality {
        case good
        case bad
        case uncertain

        var color: Color {
            switch self {
            case .good: return .green
            case .bad: return .red
            case .uncertain: return .orange
            }
        }

        var label: LocalizedStringKey {
            switch self {
            case .good: return "Good"
            case .bad: return "Bad"
            case .uncertain: return "Uncertain"
            }
        }

        var icon: String {
            switch self {
            case .good: return "checkmark.circle.fill"
            case .bad: return "xmark.circle.fill"
            case .uncertain: return "questionmark.circle.fill"
            }
        }
    }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xxs) {
            Image(systemName: quality.icon)
                .font(.caption2)
                .foregroundStyle(quality.color)

            if showLabel {
                Text(quality.label)
                    .font(.caption2)
                    .foregroundStyle(quality.color)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(Text(quality.label))
    }
}

/// Value history buffer for tracking monitored item values
struct ValueHistoryBuffer {
    private var values: [Double] = []
    private var timestamps: [Date] = []
    private let maxSize: Int

    init(maxSize: Int = 60) {
        self.maxSize = maxSize
    }

    mutating func append(_ value: Double, at timestamp: Date = Date()) {
        values.append(value)
        timestamps.append(timestamp)

        // Keep only the last maxSize values
        if values.count > maxSize {
            values.removeFirst()
            timestamps.removeFirst()
        }
    }

    var allValues: [Double] { values }
    var allTimestamps: [Date] { timestamps }
    var count: Int { values.count }
    var isEmpty: Bool { values.isEmpty }

    var latestValue: Double? { values.last }
    var minValue: Double? { values.min() }
    var maxValue: Double? { values.max() }
    var averageValue: Double? {
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    var trend: TrendIndicatorView.Trend {
        TrendIndicatorView.calculate(from: values)
    }
}

/// Statistics mini card
struct StatisticsMiniCard: View {
    let title: LocalizedStringKey
    let value: String
    var icon: String? = nil
    var color: Color = .secondary

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
            HStack(spacing: DesignTokens.Spacing.xxs) {
                if let icon = icon {
                    Image(systemName: icon)
                        .font(.caption2)
                        .foregroundStyle(color)
                }
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Text(value)
                .font(.caption)
                .fontWeight(.medium)
                .monospacedDigit()
        }
    }
}

// NodeSet Editor Components

/// Validated text field with inline validation
struct ValidatedTextField: View {
    let label: LocalizedStringKey
    @Binding var text: String
    let placeholder: LocalizedStringKey
    var validation: ((String) -> ValidationResult)?
    var helpText: LocalizedStringKey? = nil

    @State private var validationResult: ValidationResult = .valid

    struct ValidationResult: Equatable {
        let isValid: Bool
        let message: LocalizedStringKey?

        static let valid = ValidationResult(isValid: true, message: nil)

        static func invalid(_ message: LocalizedStringKey) -> ValidationResult {
            ValidationResult(isValid: false, message: message)
        }

        static func warning(_ message: LocalizedStringKey) -> ValidationResult {
            ValidationResult(isValid: true, message: message)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: DesignTokens.Spacing.sm) {
                TextField(placeholder, text: $text)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: text) { _, newValue in
                        if let validation = validation {
                            validationResult = validation(newValue)
                        }
                    }

                if !validationResult.isValid {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                } else if validationResult.message != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                } else if !text.isEmpty {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }

            if let message = validationResult.message {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(validationResult.isValid ? .orange : .red)
            } else if let helpText = helpText {
                Text(helpText)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

/// Node class badge with icon and color
struct NodeClassBadge: View {
    let nodeClass: EditableNodeClass
    var size: BadgeSize = .regular

    enum BadgeSize {
        case small, regular, large

        var iconSize: CGFloat {
            switch self {
            case .small: return 12
            case .regular: return 16
            case .large: return 24
            }
        }

        var fontSize: Font {
            switch self {
            case .small: return .caption2
            case .regular: return .caption
            case .large: return .subheadline
            }
        }
    }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Image(systemName: nodeClass.iconName)
                .font(.system(size: size.iconSize))
                .foregroundStyle(nodeClass.color)

            Text(nodeClass.rawValue)
                .font(size.fontSize)
                .fontWeight(.medium)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, DesignTokens.Spacing.xs)
        .background(nodeClass.color.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.sm))
    }
}

/// Validation banner for showing validation errors/warnings
struct ValidationBanner: View {
    let issues: [ValidationIssue]

    struct ValidationIssue: Identifiable {
        let id = UUID()
        let severity: Severity
        let message: String
        let field: String?

        enum Severity {
            case error, warning, info

            var color: Color {
                switch self {
                case .error: return .red
                case .warning: return .orange
                case .info: return .blue
                }
            }

            var icon: String {
                switch self {
                case .error: return "xmark.circle.fill"
                case .warning: return "exclamationmark.triangle.fill"
                case .info: return "info.circle.fill"
                }
            }
        }
    }

    var body: some View {
        if !issues.isEmpty {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                ForEach(issues) { issue in
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Image(systemName: issue.severity.icon)
                            .foregroundStyle(issue.severity.color)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(issue.message)
                                .font(.caption)

                            if let field = issue.field {
                                Text(field)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()
                    }
                    .padding(DesignTokens.Spacing.sm)
                    .background(issue.severity.color.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.sm))
                }
            }
            .padding(DesignTokens.Spacing.sm)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
        }
    }
}

/// Step indicator for wizard-style flows
struct WizardStepIndicator: View {
    let steps: [LocalizedStringKey]
    let currentStep: Int

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(spacing: DesignTokens.Spacing.xs) {
                    // Step number/checkmark
                    ZStack {
                        Circle()
                            .fill(stepColor(for: index))
                            .frame(width: 24, height: 24)

                        if index < currentStep {
                            Image(systemName: "checkmark")
                                .font(.caption)
                                .fontWeight(.bold)
                                .foregroundStyle(.white)
                        } else {
                            Text("\(index + 1)")
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundStyle(index == currentStep ? .white : .secondary)
                        }
                    }

                    Text(step)
                        .font(.caption)
                        .foregroundStyle(index <= currentStep ? .primary : .secondary)
                }

                if index < steps.count - 1 {
                    Rectangle()
                        .fill(index < currentStep ? Color.accentColor : Color.secondary.opacity(0.3))
                        .frame(height: 2)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, DesignTokens.Spacing.xs)
                }
            }
        }
        .padding(DesignTokens.Spacing.md)
    }

    private func stepColor(for index: Int) -> Color {
        if index < currentStep {
            return .green
        } else if index == currentStep {
            return .accentColor
        }
        return .secondary.opacity(0.3)
    }
}

/// Property section with header and content
struct PropertySection<Content: View>: View {
    let title: LocalizedStringKey
    var icon: String? = nil
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                if let icon = icon {
                    Image(systemName: icon)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text(title)
                    .font(.subheadline)
                    .fontWeight(.semibold)
            }

            content
        }
        .padding(DesignTokens.Spacing.md)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md))
    }
}

// Toast Notification System

/// Toast notification type
enum ToastType {
    case success
    case error
    case warning
    case info

    /// Kind name as used by `.showToast` and `.toastShown`.
    var kind: String {
        switch self {
        case .success: return "success"
        case .error: return "error"
        case .warning: return "warning"
        case .info: return "info"
        }
    }

    var icon: String {
        switch self {
        case .success: return "checkmark.circle.fill"
        case .error: return "xmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .success: return .green
        case .error: return .red
        case .warning: return .orange
        case .info: return .blue
        }
    }

    var backgroundColor: Color {
        switch self {
        case .success: return Color.green.opacity(0.12)
        case .error: return Color.red.opacity(0.12)
        case .warning: return Color.orange.opacity(0.12)
        case .info: return Color.blue.opacity(0.12)
        }
    }

    /// Localized kind name for VoiceOver.
    var accessibilityName: String {
        switch self {
        case .success: return String(localized: "Success")
        case .error: return String(localized: "Error")
        case .warning: return String(localized: "Warning")
        case .info: return String(localized: "Information")
        }
    }
}

/// Toast notification model
struct ToastNotification: Identifiable, Equatable {
    let id = UUID()
    let type: ToastType
    let title: String
    let message: String?
    let duration: Double
    let action: ToastAction?
    /// Identical toasts posted while this one is visible ("×3").
    var count = 1

    struct ToastAction: Equatable {
        let title: String
        let handler: () -> Void

        static func == (lhs: ToastAction, rhs: ToastAction) -> Bool {
            lhs.title == rhs.title
        }
    }

    init(type: ToastType, title: String, message: String? = nil, duration: Double = 4.0, action: ToastAction? = nil) {
        self.type = type
        self.title = title
        self.message = message
        self.duration = duration
        self.action = action
    }

    static func == (lhs: ToastNotification, rhs: ToastNotification) -> Bool {
        lhs.id == rhs.id && lhs.count == rhs.count
    }

    /// Same kind and text: collapsed into one toast instead of stacking.
    func isDuplicate(of other: ToastNotification) -> Bool {
        type == other.type && title == other.title && message == other.message && action == nil && other.action == nil
    }

    /// Spoken form used for the VoiceOver announcement and the toast's label.
    var accessibilityText: String {
        String(localized: "\(type.accessibilityName) notification: \(title). \(message ?? "")")
    }

    /// Title and message as plain text for the pasteboard.
    var copyText: String {
        [title, message].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

/// A shown toast, kept in the notification history after it disappeared.
struct ToastRecord: Identifiable, Equatable {
    let id: UUID
    let type: ToastType
    let title: String
    let message: String?
    let date: Date
    var count: Int

    var copyText: String {
        [title, message].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

/// Toast notification manager - observable singleton. Toasts are app-wide:
/// they do not depend on the main window, and the history keeps them after
/// they disappeared (status bar ▸ notifications).
@MainActor @Observable
final class ToastManager {
    static let shared = ToastManager(observesNotifications: true)

    /// More would cover the window; the oldest gives way.
    static let maxVisible = 4
    static let historyLimit = 100

    private(set) var toasts: [ToastNotification] = []
    /// Newest first, capped at `historyLimit`.
    private(set) var history: [ToastRecord] = []
    /// Toasts added since the history was last opened.
    private(set) var unreadCount = 0
    @ObservationIgnored private var dismissTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var observer: (any NSObjectProtocol)?

    /// `observesNotifications`: the shared instance turns `.showToast`
    /// notifications (legacy posters) into toasts once for the whole app, so
    /// they neither depend on an open main window nor appear twice.
    init(observesNotifications: Bool = false) {
        guard observesNotifications else { return }
        observer = NotificationCenter.default.addObserver(forName: .showToast, object: nil, queue: .main) { note in
            let info = note.userInfo
            let type = info?["type"] as? String ?? "info"
            let title = info?["title"] as? String
            let message = info?["message"] as? String
            guard let title else { return }
            MainActor.assumeIsolated {
                ToastManager.shared.post(kind: type, title: title, message: message)
            }
        }
    }

    func show(_ toast: ToastNotification) {
        // Synchronous, so a caller can tell whether its work posted a problem.
        NotificationCenter.default.post(name: .toastShown, object: nil, userInfo: ["type": toast.type.kind])
        // A repeat of a visible toast only counts up and stays longer.
        if let index = toasts.firstIndex(where: { $0.isDuplicate(of: toast) }) {
            toasts[index].count += 1
            let existing = toasts[index]
            if let record = history.firstIndex(where: { $0.id == existing.id }) {
                history[record].count = existing.count
            }
            scheduleDismiss(existing)
            return
        }

        withAnimation(DesignTokens.Animation.spring) {
            toasts.append(toast)
            while toasts.count > Self.maxVisible, let oldest = toasts.first {
                dismissTasks.removeValue(forKey: oldest.id)?.cancel()
                toasts.removeFirst()
            }
        }
        history.insert(ToastRecord(id: toast.id, type: toast.type, title: toast.title, message: toast.message,
                                   date: Date(), count: 1), at: 0)
        if history.count > Self.historyLimit { history.removeLast(history.count - Self.historyLimit) }
        unreadCount += 1

        // Toasts appear outside the focus path; announce them for VoiceOver.
        AccessibilityNotification.Announcement(toast.accessibilityText).post()
        scheduleDismiss(toast)
    }

    private func scheduleDismiss(_ toast: ToastNotification) {
        dismissTasks[toast.id]?.cancel()
        let id = toast.id
        dismissTasks[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(toast.duration))
            guard !Task.isCancelled else { return }
            self?.dismiss(id)
        }
    }

    func dismiss(_ id: UUID) {
        dismissTasks[id]?.cancel()
        dismissTasks.removeValue(forKey: id)

        withAnimation(DesignTokens.Animation.spring) {
            toasts.removeAll { $0.id == id }
        }
    }

    /// Hovering keeps a toast up (reading a long error); leaving restarts its timer.
    func setHovering(_ hovering: Bool, for id: UUID) {
        guard let toast = toasts.first(where: { $0.id == id }) else { return }
        if hovering {
            dismissTasks.removeValue(forKey: id)?.cancel()
        } else {
            scheduleDismiss(toast)
        }
    }

    func markHistoryRead() {
        if unreadCount != 0 { unreadCount = 0 }
    }

    func clearHistory() {
        history = []
        unreadCount = 0
    }

    // Convenience methods
    func success(_ title: String, message: String? = nil) {
        show(ToastNotification(type: .success, title: title, message: message))
    }

    func error(_ title: String, message: String? = nil) {
        show(ToastNotification(type: .error, title: title, message: message, duration: 6.0))
    }

    func warning(_ title: String, message: String? = nil) {
        show(ToastNotification(type: .warning, title: title, message: message))
    }

    func info(_ title: String, message: String? = nil) {
        show(ToastNotification(type: .info, title: title, message: message))
    }

    /// Kind names of the legacy `.showToast` notification.
    func post(kind: String, title: String, message: String?) {
        switch kind {
        case "success": success(title, message: message)
        case "error": error(title, message: message)
        case "warning": warning(title, message: message)
        default: info(title, message: message)
        }
    }
}

// Toast helpers for callers outside views

extension Notification.Name {
    /// Legacy toast request (userInfo: type, title, message). Prefer
    /// `ToastManager.shared` or the `post*` helpers below.
    static let showToast = Notification.Name("showToast")
    /// Posted for every toast shown, repeats included (userInfo: type).
    static let toastShown = Notification.Name("toastShown")
}

extension ToastManager {
    /// Post a toast from anywhere on the main actor (no window needed).
    static func post(type: String, title: String, message: String? = nil) {
        shared.post(kind: type, title: title, message: message)
    }

    static func postSuccess(_ title: String, message: String? = nil) {
        shared.success(title, message: message)
    }

    static func postError(_ title: String, message: String? = nil) {
        shared.error(title, message: message)
    }

    static func postWarning(_ title: String, message: String? = nil) {
        shared.warning(title, message: message)
    }

    static func postInfo(_ title: String, message: String? = nil) {
        shared.info(title, message: message)
    }
}

/// Individual toast view with refined shadow and border
struct ToastView: View {
    let toast: ToastNotification
    let onDismiss: () -> Void
    var onHover: (Bool) -> Void = { _ in }

    @State private var isHovered = false
    @State private var isExpanded = false

    /// Long or multi-paragraph messages (e.g. the local network hint) need
    /// more than two lines; they can be expanded.
    private var isLong: Bool {
        guard let message = toast.message else { return false }
        return message.count > 90 || message.contains("\n")
    }

    var body: some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
            // Icon
            Image(systemName: toast.type.icon)
                .font(.title3)
                .foregroundStyle(toast.type.color)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Text(toast.title)
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .foregroundStyle(.primary)
                    if toast.count > 1 {
                        Text(verbatim: "×\(toast.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(Text("\(toast.count) times"))
                    }
                }

                if let message = toast.message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(isExpanded ? nil : 2)
                        .fixedSize(horizontal: false, vertical: isExpanded)
                        .textSelection(.enabled)
                }

                if isLong {
                    Button(isExpanded ? String(localized: "Show Less") : String(localized: "Show More")) {
                        isExpanded.toggle()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }

            Spacer(minLength: DesignTokens.Spacing.md)

            // Action button (if any)
            if let action = toast.action {
                Button(action.title) {
                    action.handler()
                    onDismiss()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            // Dismiss button
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .opacity(isHovered ? 1 : 0.5)
            .accessibilityLabel("Dismiss notification")
        }
        .padding(DesignTokens.Spacing.md)
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg)
                .fill(toast.type.backgroundColor)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg))
        }
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg)
                .strokeBorder(toast.type.color.opacity(0.15), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.06), radius: 16, x: 0, y: 6)
        .shadow(color: .black.opacity(0.03), radius: 4, x: 0, y: 2)
        .onHover { hovering in
            isHovered = hovering
            onHover(hovering)
        }
        .contextMenu {
            Button("Copy") { Self.copy(toast.copyText) }
            Button("Dismiss", action: onDismiss)
        }
        // Children stay reachable (dismiss, action); Escape dismisses.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: toast.accessibilityText))
        .accessibilityAction(.escape, onDismiss)
        .accessibilityAction(named: Text("Copy")) { Self.copy(toast.copyText) }
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Toast container overlay - add to root view
struct ToastContainerView: View {
    var toastManager = ToastManager.shared

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            ForEach(toastManager.toasts) { toast in
                ToastView(toast: toast, onDismiss: {
                    toastManager.dismiss(toast.id)
                }, onHover: { hovering in
                    toastManager.setHovering(hovering, for: toast.id)
                })
                .transition(.asymmetric(
                    insertion: .move(edge: .top).combined(with: .opacity).combined(with: .scale(scale: 0.95)),
                    removal: .move(edge: .trailing).combined(with: .opacity)
                ))
            }
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(maxWidth: 400)
        .animation(DesignTokens.Animation.spring, value: toastManager.toasts.count)
    }
}

/// View modifier to add toast support
/// Counts key windows that host toasts, so the main window can take over
/// when none is key (sheet, another app, or a window without toasts in front).
@MainActor
@Observable
final class ToastWindowTracker {
    static let shared = ToastWindowTracker()
    fileprivate(set) var keyHostCount = 0
    private init() {}
}

struct ToastModifier: ViewModifier {
    var isPrimaryWindow = false
    @Environment(\.controlActiveState) private var activeState
    /// Whether this window is currently counted as a key toast host.
    @State private var countedAsKey = false
    private var tracker: ToastWindowTracker { .shared }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topTrailing) {
                // Toasts are global; only one window shows them: the key window,
                // or the main window when no toast-hosting window is key.
                if activeState == .key || (isPrimaryWindow && tracker.keyHostCount == 0) {
                    ToastContainerView()
                }
            }
            .onAppear { syncKeyState(activeState == .key) }
            .onChange(of: activeState) { _, state in syncKeyState(state == .key) }
            .onDisappear { syncKeyState(false) }
    }

    private func syncKeyState(_ isKey: Bool) {
        guard isKey != countedAsKey else { return }
        countedAsKey = isKey
        tracker.keyHostCount = max(0, tracker.keyHostCount + (isKey ? 1 : -1))
    }
}

extension View {
    /// `primary`: the main window, which also shows toasts while inactive.
    func withToasts(primary: Bool = false) -> some View {
        modifier(ToastModifier(isPrimaryWindow: primary))
    }
}

// Type-Specific Input Components

/// OPC UA data type for input selection
enum OPCUAInputType: String, CaseIterable {
    case boolean = "Boolean"
    case sbyte = "SByte"
    case byte = "Byte"
    case int16 = "Int16"
    case int32 = "Int32"
    case int64 = "Int64"
    case uint16 = "UInt16"
    case uint32 = "UInt32"
    case uint64 = "UInt64"
    case float = "Float"
    case double = "Double"
    case string = "String"
    case dateTime = "DateTime"
    case byteString = "ByteString"

    var icon: String {
        switch self {
        case .boolean: return "switch.2"
        case .sbyte, .int16, .int32, .int64: return "number"
        case .byte, .uint16, .uint32, .uint64: return "number.circle"
        case .float, .double: return "number.square"
        case .string: return "textformat"
        case .dateTime: return "calendar"
        case .byteString: return "doc.text"
        }
    }

    /// Map a server-reported DataType string (e.g. `"Boolean"`, `"Int32"`,
    /// `"ns=0;i=6"`, `"i=11"`) to the matching input editor. Falls back to
    /// `.string` for unknown types so the user can still type something.
    static func from(dataTypeString raw: String) -> OPCUAInputType {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        // Try literal name first.
        if let direct = OPCUAInputType(rawValue: trimmed) {
            return direct
        }
        // Common ns=0 numeric data type IDs (UA Part 6).
        let numericMap: [String: OPCUAInputType] = [
            "1": .boolean, "i=1": .boolean, "ns=0;i=1": .boolean,
            "2": .sbyte,   "i=2": .sbyte,   "ns=0;i=2": .sbyte,
            "3": .byte,    "i=3": .byte,    "ns=0;i=3": .byte,
            "4": .int16,   "i=4": .int16,   "ns=0;i=4": .int16,
            "5": .uint16,  "i=5": .uint16,  "ns=0;i=5": .uint16,
            "6": .int32,   "i=6": .int32,   "ns=0;i=6": .int32,
            "7": .uint32,  "i=7": .uint32,  "ns=0;i=7": .uint32,
            "8": .int64,   "i=8": .int64,   "ns=0;i=8": .int64,
            "9": .uint64,  "i=9": .uint64,  "ns=0;i=9": .uint64,
            "10": .float,  "i=10": .float,  "ns=0;i=10": .float,
            "11": .double, "i=11": .double, "ns=0;i=11": .double,
            "12": .string, "i=12": .string, "ns=0;i=12": .string,
            "13": .dateTime, "i=13": .dateTime, "ns=0;i=13": .dateTime,
            "15": .byteString, "i=15": .byteString, "ns=0;i=15": .byteString
        ]
        if let mapped = numericMap[trimmed] {
            return mapped
        }
        // Lowercased fuzzy match for "SByte", "Byte", "Number" etc.
        switch trimmed.lowercased() {
        case "bool", "boolean":            return .boolean
        case "sbyte":                      return .sbyte
        case "byte":                       return .byte
        case "int16":                      return .int16
        case "uint16":                     return .uint16
        case "int32", "integer", "int":    return .int32
        case "uint32", "uinteger", "uint": return .uint32
        case "int64", "long":              return .int64
        case "uint64", "ulong":            return .uint64
        case "float", "single":            return .float
        case "double", "number":           return .double
        case "string", "localizedtext", "qualifiedname", "nodeid":
            return .string
        case "datetime", "date":           return .dateTime
        case "bytestring", "binary":       return .byteString
        default:                           return .string
        }
    }

    /// OPC UA builtin type id (Part 6) used by `OPCUAValueParser`.
    var builtinTypeId: UInt8 {
        switch self {
        case .boolean: return 1
        case .sbyte: return 2
        case .byte: return 3
        case .int16: return 4
        case .uint16: return 5
        case .int32: return 6
        case .uint32: return 7
        case .int64: return 8
        case .uint64: return 9
        case .float: return 10
        case .double: return 11
        case .string: return 12
        case .dateTime: return 13
        case .byteString: return 15
        }
    }

    /// Range of the stepper; nil for types without one (UInt64 does not fit
    /// into the Int stepper binding, so it gets none).
    var stepperRange: ClosedRange<Int>? {
        switch self {
        case .sbyte: return Int(Int8.min)...Int(Int8.max)
        case .byte: return 0...Int(UInt8.max)
        case .int16: return Int(Int16.min)...Int(Int16.max)
        case .uint16: return 0...Int(UInt16.max)
        case .int32: return Int(Int32.min)...Int(Int32.max)
        case .uint32: return 0...Int(UInt32.max)
        case .int64: return Int.min...Int.max
        default: return nil
        }
    }

    /// Why `text` is not a valid value of this type; nil when it is (or empty).
    /// List input (several values separated by ";" "," or new lines) is
    /// checked as an array, since the same field edits array variables.
    func validationMessage(for text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, self != .string else { return nil }
        do {
            _ = try OPCUAValueParser.parse(trimmed, builtinType: builtinTypeId)
            return nil
        } catch {
            let looksLikeList = trimmed.contains(";") || trimmed.contains("\n")
                || (trimmed.contains(",") && self != .float && self != .double)
                || trimmed.hasPrefix("[")
            if looksLikeList, (try? OPCUAValueParser.parseArray(trimmed, builtinType: builtinTypeId)) != nil {
                return nil
            }
            return error.localizedDescription
        }
    }
}

/// Type-specific input field for method arguments
struct TypedInputField: View {
    let label: String
    let dataType: OPCUAInputType
    @Binding var stringValue: String
    var description: String? = nil

    @State private var boolValue: Bool = false
    @State private var dateValue: Date = Date()
    @State private var showDatePicker = false

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            // Label with type badge
            if !label.isEmpty {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Text(label)
                        .font(.caption)
                        .fontWeight(.medium)

                    Badge(verbatim: dataType.rawValue, color: .blue, style: .subtle)
                }
            }

            // Type-specific input
            inputField

            // Description
            if let description = description, !description.isEmpty {
                Text(description)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(label), type \(dataType.rawValue)")
    }

    @ViewBuilder
    private var inputField: some View {
        switch dataType {
        case .boolean:
            Toggle(isOn: $boolValue) {
                Text(boolValue ? "True" : "False")
                    .font(.caption)
            }
            .toggleStyle(.switch)
            .onChange(of: boolValue) { _, newValue in
                stringValue = newValue ? "true" : "false"
            }
            .onAppear {
                boolValue = stringValue.lowercased() == "true"
            }

        case .sbyte, .byte, .int16, .int32, .int64, .uint16, .uint32, .uint64:
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: dataType.icon)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                // No character filter: hex (0x, 16#), "_" separators and list
                // input are valid; the parser validates instead.
                TextField("Enter integer value", text: $stringValue)
                    .textFieldStyle(.roundedBorder)
                    .monospacedDigit()

                // Only for a parsable value: a click on invalid text must not
                // silently replace it with 0.
                if let range = dataType.stepperRange,
                   let current = Int(stringValue.trimmingCharacters(in: .whitespaces)),
                   range.contains(current) {
                    // Real title (hidden) so VoiceOver names the stepper.
                    Stepper("Value", value: Binding(
                        get: { current },
                        set: { stringValue = String($0) }
                    ), in: range)
                    .labelsHidden()
                }
            }
            validationHint

        case .float, .double:
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: dataType.icon)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                // Raw text: "12,5", exponents (1e-3) and NaN/Inf are parsed,
                // not stripped character by character.
                TextField("Enter decimal value", text: $stringValue)
                    .textFieldStyle(.roundedBorder)
                    .monospacedDigit()
            }
            validationHint

        case .dateTime:
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: dataType.icon)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                // Real title (hidden) so VoiceOver names the date picker.
                DatePicker(
                    "Value",
                    selection: $dateValue,
                    displayedComponents: [.date, .hourAndMinute]
                )
                .labelsHidden()
                .onChange(of: dateValue) { _, newValue in
                    let formatter = ISO8601DateFormatter()
                    stringValue = formatter.string(from: newValue)
                }
                .onAppear {
                    if let date = ISO8601DateFormatter().date(from: stringValue) {
                        dateValue = date
                    }
                }
            }

        case .string, .byteString:
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: dataType.icon)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextField("Enter text value", text: $stringValue)
                    .textFieldStyle(.roundedBorder)
            }
        }
    }

    /// Inline parser message for the typed text (nothing while it is valid).
    @ViewBuilder
    private var validationHint: some View {
        if let message = dataType.validationMessage(for: stringValue) {
            Label(message, systemImage: "exclamationmark.circle")
                .font(.caption2)
                .foregroundStyle(Color.statusError)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// Preview

#Preview("Design System Components") {
    VStack(spacing: 20) {
        // Badges
        HStack {
            Badge(text: "Connected", color: .green)
            Badge(text: "Variable", color: .nodeVariable, style: .subtle)
            Badge(text: "Method", color: .nodeMethod, style: .outlined)
        }

        // Status dots
        HStack(spacing: 20) {
            StatusDot(status: .connected)
            StatusDot(status: .connecting, showPulse: true)
            StatusDot(status: .disconnected)
            StatusDot(status: .error)
        }

        // Search field
        SearchField(text: .constant("test search"))

        // Chips
        HStack {
            Chip(label: "Variables", icon: "square.fill", color: .green) {}
            Chip(label: "Methods", icon: "function", color: .orange) {}
        }

        // Empty state
        EmptyStateView(
            icon: "server.rack",
            title: "Not Connected",
            message: "Connect to an OPC UA server to get started",
            actionTitle: "Connect"
        ) {}
    }
    .padding()
    .frame(minWidth: 400, minHeight: 500)
}
