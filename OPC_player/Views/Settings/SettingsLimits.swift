//
//  SettingsLimits.swift
//  OPC_player
//
//  Allowed ranges of the numeric settings and a field that enforces them
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

/// Ranges the consumers apply (MainViewModel.defaultConfiguration,
/// AppSettings.clampedPublishingInterval); Settings enforces the same ones
/// so what is shown is what is used.
enum SettingsLimits {
    nonisolated static let connectTimeout: ClosedRange<Double> = 1_000...120_000
    nonisolated static let requestTimeout: ClosedRange<Double> = 1_000...600_000
    nonisolated static let sessionTimeout: ClosedRange<Double> = 10_000...3_600_000
    nonisolated static let publishingInterval: ClosedRange<Double> = 50...10_000
    /// 0 = as fast as the server can sample.
    nonisolated static let samplingInterval: ClosedRange<Double> = 0...3_600_000
    nonisolated static let queueSize: ClosedRange<Int> = 1...100
    nonisolated static let recentChanges: ClosedRange<Int> = 10...1000

    /// Keys "Restore Defaults" resets (their defaults are in SettingsView).
    nonisolated static let resettableKeys = [
        "defaultServerUrl", "defaultPublishingInterval", "defaultSamplingInterval", "maxRecentChanges",
        "showTimestamps", "connectTimeout", "requestTimeout", "sessionTimeout", "defaultQueueSize",
        "preferredSecurityPolicy",
    ]

    /// Message for a value outside `range`; nil when it fits.
    nonisolated static func violation(_ value: Double, in range: ClosedRange<Double>, unit: String) -> String? {
        guard !range.contains(value) || !value.isFinite else { return nil }
        let low = range.lowerBound.formatted(.number.grouping(.automatic))
        let high = range.upperBound.formatted(.number.grouping(.automatic))
        return String(localized: "Allowed: \(low) to \(high) \(unit). The last valid value stays in use.")
    }

    /// Value moved into `range` (non-finite → lower bound).
    nonisolated static func clamped(_ value: Double, to range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return range.lowerBound }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}

/// Number field that only stores values inside `range` and says why
/// otherwise; the label is spoken by VoiceOver.
struct BoundedNumberField: View {
    let title: LocalizedStringKey
    @Binding var value: Double
    let range: ClosedRange<Double>
    var unit: String = "ms"

    @State private var draft: Double = 0

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            LabeledContent(title) {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    TextField(title, value: $draft, format: .number)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 110)
                        .onSubmit(commit)
                    Text(verbatim: unit)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            if let message = SettingsLimits.violation(draft, in: range, unit: unit) {
                Text(verbatim: message)
                    .font(.caption)
                    .foregroundStyle(Color.statusError)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .onAppear { draft = value }
        .onChange(of: value) { _, newValue in
            if newValue != draft { draft = newValue }
        }
        .onChange(of: draft) { _, _ in commit() }
    }

    /// Valid input is stored right away; invalid input is not stored.
    private func commit() {
        if range.contains(draft), draft.isFinite, draft != value { value = draft }
    }
}

/// Binding of an Int setting as Double for `BoundedNumberField`.
extension Binding where Value == Int {
    var asDouble: Binding<Double> {
        Binding<Double>(get: { Double(wrappedValue) },
                        set: { wrappedValue = Int(SettingsLimits.clamped($0, to: Double(Int.min / 2)...Double(Int.max / 2))) })
    }
}
