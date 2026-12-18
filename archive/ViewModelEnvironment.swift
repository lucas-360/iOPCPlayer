//
//  ViewModelEnvironment.swift
//  OPC_player
//
//  Environment keys for sub-ViewModels.
//  Allows views to depend on specific sub-VMs instead of the monolithic MainViewModel.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

import SwiftUI

// Environment Keys

private struct ConnectionVMKey: EnvironmentKey {
    static let defaultValue: ConnectionViewModel? = nil
}

private struct BrowseVMKey: EnvironmentKey {
    static let defaultValue: BrowseViewModel? = nil
}

private struct FavoritesVMKey: EnvironmentKey {
    static let defaultValue: FavoritesViewModel? = nil
}

private struct AttributeVMKey: EnvironmentKey {
    static let defaultValue: AttributeViewModel? = nil
}

private struct MethodVMKey: EnvironmentKey {
    static let defaultValue: MethodViewModel? = nil
}

private struct SubscriptionVMKey: EnvironmentKey {
    static let defaultValue: SubscriptionViewModel? = nil
}

// EnvironmentValues Extensions

extension EnvironmentValues {
    var connectionVM: ConnectionViewModel? {
        get { self[ConnectionVMKey.self] }
        set { self[ConnectionVMKey.self] = newValue }
    }

    var browseVM: BrowseViewModel? {
        get { self[BrowseVMKey.self] }
        set { self[BrowseVMKey.self] = newValue }
    }

    var favoritesVM: FavoritesViewModel? {
        get { self[FavoritesVMKey.self] }
        set { self[FavoritesVMKey.self] = newValue }
    }

    var attributeVM: AttributeViewModel? {
        get { self[AttributeVMKey.self] }
        set { self[AttributeVMKey.self] = newValue }
    }

    var methodVM: MethodViewModel? {
        get { self[MethodVMKey.self] }
        set { self[MethodVMKey.self] = newValue }
    }

    var subscriptionVM: SubscriptionViewModel? {
        get { self[SubscriptionVMKey.self] }
        set { self[SubscriptionVMKey.self] = newValue }
    }
}

// View Extension for injecting sub-VMs

extension View {
    /// Injects all sub-ViewModels from a MainViewModel into the environment.
    /// Use this at the root view level alongside .environment(mainViewModel).
    func injectSubViewModels(from mainVM: MainViewModel) -> some View {
        self
            .environment(\.connectionVM, mainVM.connectionVM)
            .environment(\.browseVM, mainVM.browseVM)
            .environment(\.favoritesVM, mainVM.favoritesVM)
            .environment(\.attributeVM, mainVM.attributeVM)
            .environment(\.methodVM, mainVM.methodVM)
            .environment(\.subscriptionVM, mainVM.subscriptionVM)
    }
}
