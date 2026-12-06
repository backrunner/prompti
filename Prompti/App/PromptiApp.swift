import CoreData
import CloudKit
import SwiftData
import SwiftUI

@main
struct PromptiApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var dependencies: AppDependencies

    init() {
        let deps = AppDependencies()
        _dependencies = State(initialValue: deps)
        #if os(iOS)
        deps.backgroundInventory.registerBackgroundTask(dependencies: deps)
        #endif
    }

    var body: some Scene {
        #if os(macOS)
        WindowGroup {
            rootSceneContent
        }
        .defaultSize(width: 1120, height: 760)

        Settings {
            NavigationStack {
                SettingsView()
            }
            .environment(dependencies)
            .modelContainer(dependencies.modelContainer)
            .tint(.promptAccent)
            .foregroundStyle(Color.promptText)
            .frame(minWidth: 540, minHeight: 620)
        }
        #else
        WindowGroup {
            rootSceneContent
        }
        #endif
    }

    private var rootSceneContent: some View {
        Group {
            if let message = dependencies.persistence.errorMessage {
                PromptiRecoveryView(symbol: "externaldrive.badge.exclamationmark", title: "Learning data unavailable",
                                    message: message, actionTitle: "Try again") {
                    Task { await dependencies.persistence.refresh(accountChanged: true) }
                }
            } else {
                RootView().id(dependencies.persistence.epoch)
                    .disabled(dependencies.persistence.isSwitching)
            }
        }
        .environment(dependencies)
        .modelContainer(dependencies.modelContainer)
        .tint(.promptAccent)
        .foregroundStyle(Color.promptText)
        .task { await dependencies.persistence.refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await dependencies.persistence.refresh() }
            }
            #if os(iOS)
            if phase == .background {
                dependencies.backgroundInventory.scheduleBackgroundPreparationIfEnabled(settings: dependencies.settings)
                // Release MLX GPU weights in background so iOS never jetsam-kills the app.
                Task { await dependencies.mlx.unload() }
            }
            #endif
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)) { _ in
            // When iPhone updates the synced trip plan, Mac can proactively top up the shared CloudKit tray.
            Task { @MainActor in
                let context = ModelContext(dependencies.modelContainer)
                await dependencies.backgroundInventory.topUpIfNeeded(dependencies: dependencies, context: context)
            }
        }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: .NSUbiquityIdentityDidChange)) { _ in
            Task { await dependencies.persistence.refresh(accountChanged: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in
            Task { await dependencies.persistence.refresh(accountChanged: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSPersistentCloudKitContainer.eventChangedNotification)) {
            dependencies.persistence.handleCloudEvent($0)
        }
        .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave)) { _ in
            dependencies.persistence.noteSave()
        }
    }
}
