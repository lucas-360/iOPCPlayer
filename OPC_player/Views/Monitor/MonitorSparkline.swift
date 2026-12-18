//
//  MonitorSparkline.swift
//  OPC_player
//
//  Lightweight sparkline, quality and monitoring-mode indicators for Data Monitor rows and cards
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

/// Sparkline drawn with one Path in a Canvas: no Swift Charts marks per
/// point, so hundreds of rows redraw cheaply. Hidden from VoiceOver; the
/// row or card announces `MonitorTrendSummary` instead.
struct MonitorSparkline: View {
    let values: [Double]
    var color: Color = .accentColor
    var height: CGFloat = 24

    var body: some View {
        Canvas { context, size in
            guard values.count >= 2, size.width > 0, size.height > 2 else { return }
            var low = values[0], high = values[0]
            for value in values {
                low = min(low, value)
                high = max(high, value)
            }
            let range = high - low
            let inset: CGFloat = 1.5
            let usable = size.height - inset * 2
            let step = size.width / CGFloat(values.count - 1)
            func point(_ index: Int) -> CGPoint {
                let fraction = range > 0 ? (values[index] - low) / range : 0.5
                return CGPoint(x: CGFloat(index) * step, y: inset + usable * (1 - CGFloat(fraction)))
            }
            var line = Path()
            line.move(to: point(0))
            for index in 1..<values.count { line.addLine(to: point(index)) }

            var area = line
            area.addLine(to: CGPoint(x: size.width, y: size.height))
            area.addLine(to: CGPoint(x: 0, y: size.height))
            area.closeSubpath()
            context.fill(area, with: .color(color.opacity(0.1)))
            context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// Spoken trend of an item: direction plus range of the shown samples.
enum MonitorTrendSummary {
    static func text(values: [Double], direction: MonitorTrendDirection) -> String {
        guard let low = values.min(), let high = values.max() else {
            return String(localized: "No trend data")
        }
        let format = FloatingPointFormatStyle<Double>.number.precision(.significantDigits(1...6))
        return String(localized: "Trend \(directionName(direction)), minimum \(low.formatted(format)), maximum \(high.formatted(format))")
    }

    static func directionName(_ direction: MonitorTrendDirection) -> String {
        switch direction {
        case .up:      return String(localized: "rising")
        case .down:    return String(localized: "falling")
        case .stable:  return String(localized: "stable")
        case .unknown: return String(localized: "unknown")
        }
    }
}

extension MonitorTrendDirection {
    /// For the shared TrendIndicatorView.
    var indicatorTrend: TrendIndicatorView.Trend {
        switch self {
        case .up:      return .up
        case .down:    return .down
        case .stable:  return .stable
        case .unknown: return .unknown
        }
    }
}

extension OPCUAStatusCode {
    /// Good, Uncertain (0x4…) or Bad (0x8…) for the quality indicator.
    var monitorQuality: DataQualityIndicator.Quality {
        if isGood { return .good }
        return isBad ? .bad : .uncertain
    }

    /// Text colour of a value with this status.
    var monitorValueColor: Color {
        if isGood { return .primary }
        return isBad ? .red : .orange
    }
}

/// Three-state monitoring mode dot (Reporting, Sampling, Disabled).
struct MonitoringModeDot: View {
    let mode: OPCMonitoringMode
    var size: CGFloat = 8

    var body: some View {
        StatusDot(status: Self.status(for: mode), size: size, accessibilityName: Self.label(for: mode))
            .help(Text(Self.label(for: mode)))
    }

    static func status(for mode: OPCMonitoringMode) -> StatusDot.StatusType {
        switch mode {
        case .reporting: return .connected
        case .sampling:  return .warning
        case .disabled:  return .disconnected
        @unknown default: return .disconnected
        }
    }

    static func label(for mode: OPCMonitoringMode) -> LocalizedStringKey {
        switch mode {
        case .reporting: return "Reporting"
        case .sampling:  return "Sampling"
        case .disabled:  return "Disabled"
        @unknown default: return "Disabled"
        }
    }

    static func name(for mode: OPCMonitoringMode) -> String {
        switch mode {
        case .reporting: return String(localized: "Reporting")
        case .sampling:  return String(localized: "Sampling")
        case .disabled:  return String(localized: "Disabled")
        @unknown default: return String(localized: "Disabled")
        }
    }
}
