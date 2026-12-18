//
//  MonitorNumberFormat.swift
//  OPC_player
//
//  One number format for live values and statistics in the Data Monitor,
//  dashboard, Subscriptions and Data Points, so the same value reads the
//  same everywhere (decimal comma in German, no decimals for integers)
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

enum MonitorNumberFormat {
    /// Float and Double values with the locale's decimal separator, up to
    /// four decimals and no thousands grouping (as integers are shown); very large or very small magnitudes in scientific notation.
    /// nil for every other type, which keeps its own rendering.
    static func floatingPoint(_ value: VariantValue, locale: Locale = .current) -> String? {
        let number: Double
        switch value {
        case .double(let double): number = double
        case .float(let float): number = Double(float)
        default: return nil
        }
        guard number.isFinite else { return nil }
        let magnitude = abs(number)
        if magnitude != 0, magnitude >= 1e15 || magnitude < 1e-4 {
            return number.formatted(.number.notation(.scientific).grouping(.never)
                .precision(.significantDigits(1...6)).locale(locale))
        }
        // No grouping, like integer values and statistics: 1234 next to 1234,5.
        return number.formatted(.number.grouping(.never).precision(.fractionLength(0...4)).locale(locale))
    }

    /// Text of a scalar value: floats formatted, everything else as the
    /// server sent it (integers without grouping, like the table).
    /// `describe` renders the other values, for example structures with
    /// the types of the value's own server.
    static func text(_ value: VariantValue, locale: Locale = .current,
                     describe: (VariantValue) -> String = { $0.description }) -> String {
        floatingPoint(value, locale: locale) ?? describe(value)
    }

    /// Integer data types, whose statistics need no decimals.
    static func isInteger(_ value: VariantValue?) -> Bool {
        switch value {
        case .sbyte?, .byte?, .int16?, .uint16?, .int32?, .uint32?, .int64?, .uint64?, .statusCode?, .enumeration?:
            return true
        default:
            return false
        }
    }

    /// Minimum and maximum mean something for numbers only: not for a
    /// Boolean (0/1) or text.
    static func showsStatistics(for value: VariantValue?) -> Bool {
        guard let value else { return false }
        if case .boolean = value { return false }
        if case .statusCode = value { return true }
        return value.numericValue != nil
    }

    /// A statistic (minimum, maximum, average) of samples of `value`'s type:
    /// whole numbers for integer types, otherwise the float format.
    static func statistic(_ number: Double, integer: Bool, locale: Locale = .current) -> String {
        if integer, number.isFinite, abs(number) < 1e15, number.rounded() == number {
            return number.formatted(.number.grouping(.never).precision(.fractionLength(0)).locale(locale))
        }
        return floatingPoint(.double(number), locale: locale) ?? String(number)
    }
}

/// A live value: floats in the shared number format with the raw value in
/// the tooltip, structures, arrays and everything else as before.
struct MonitorValueLabel: View {
    let value: VariantValue
    var font: Font = .body

    var body: some View {
        if let formatted = MonitorNumberFormat.floatingPoint(value) {
            Text(verbatim: formatted)
                .font(font)
                .lineLimit(1)
                .help(Text(verbatim: value.description))
        } else {
            StructuredValueLabel(value: value, font: font)
        }
    }
}
