//
//  MonitorLayout.swift
//  OPC_player
//
//  Persisted Data Monitor layout preferences: density, display mode and sort order
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

/// Layout density shared by the Data Monitor and the Node Browser tree.
enum MonitorDensity: String, CaseIterable, Identifiable {
    case standard
    case compact

    /// `@AppStorage` key; must match AppSettings.monitorDensity.
    static let storageKey = "monitorDensity"
    /// `@AppStorage` key; must match AppSettings.monitorCompactHidesSparklines.
    static let hidesSparklinesKey = "monitorCompactHidesSparklines"

    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .standard: return "Standard"
        case .compact:  return "Compact"
        }
    }

    var icon: String {
        switch self {
        case .standard: return "rectangle.expand.vertical"
        case .compact:  return "rectangle.compress.vertical"
        }
    }

    var isCompact: Bool { self == .compact }
}

/// Sort order of the monitored items (all display modes).
enum MonitorSortKey: String, CaseIterable, Identifiable {
    case added
    case name
    case nodeId
    case updated

    static let storageKey = "monitorSortKey"
    static let ascendingKey = "monitorSortAscending"

    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .added:   return "Order Added"
        case .name:    return "Name"
        case .nodeId:  return "Node ID"
        case .updated: return "Last Update"
        }
    }

    /// Sorted copy of `items`; `.added` keeps the subscription order.
    func sorted(_ items: [OPCUAMonitoredItem], ascending: Bool) -> [OPCUAMonitoredItem] {
        let ordered: [OPCUAMonitoredItem]
        switch self {
        case .added:
            ordered = items
        case .name:
            ordered = items.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        case .nodeId:
            ordered = items.sorted { $0.monitorNodeIdKey.localizedStandardCompare($1.monitorNodeIdKey) == .orderedAscending }
        case .updated:
            ordered = items.sorted { $0.monitorSortDate < $1.monitorSortDate }
        }
        return ascending ? ordered : ordered.reversed()
    }
}

extension OPCUAMonitoredItem {
    /// Node id string (sort and history key).
    nonisolated var monitorNodeIdKey: String { nodeId.toString() }

    /// Display name for sendable sort key paths.
    nonisolated var monitorSortName: String { displayName }

    /// Last update for sorting; items without a value sort first.
    nonisolated var monitorSortDate: Date { lastUpdateTime ?? .distantPast }
}

/// Monitor toolbar menu for density, sparklines and sort order.
struct MonitorLayoutMenu: View {
    @AppStorage(MonitorDensity.storageKey) private var density: MonitorDensity = .standard
    @AppStorage(MonitorDensity.hidesSparklinesKey) private var hidesSparklines = false
    @AppStorage(MonitorSortKey.storageKey) private var sortKey: MonitorSortKey = .added
    @AppStorage(MonitorSortKey.ascendingKey) private var sortAscending = true

    var body: some View {
        Menu {
            Picker("Density", selection: $density) {
                ForEach(MonitorDensity.allCases) { option in
                    Label(option.label, systemImage: option.icon).tag(option)
                }
            }
            .pickerStyle(.inline)

            Toggle("Hide Sparklines in Compact Layout", isOn: $hidesSparklines)

            Divider()

            Picker("Sort By", selection: $sortKey) {
                ForEach(MonitorSortKey.allCases) { key in
                    Text(key.label).tag(key)
                }
            }
            .pickerStyle(.inline)

            Picker("Order", selection: $sortAscending) {
                Text("Ascending").tag(true)
                Text("Descending").tag(false)
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: density.icon)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Layout and Sort Order")
        .accessibilityLabel(Text("Layout and Sort Order"))
        .accessibilityValue(Text(density.label))
    }
}
