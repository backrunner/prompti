import Foundation

/// Non-sensitive learning preferences synchronized across the user's iOS and
/// macOS devices via `NSUbiquitousKeyValueStore`. API keys, endpoints, and
/// credentials are strictly excluded and remain device-local in Keychain.
struct SyncedTripPreferences: Codable, Equatable, Sendable {
    var updatedAt: Date
    var destinationID: String
    var customDestination: Destination?
    var languageCode: String
    var explanationLanguage: ExplanationLanguage
    var difficulty: TrainingDifficulty
    var questionCount: Int
    var generationMode: GenerationMode
    var inventoryTarget: Int
    var speechRate: Float
    var autoSpeakPrompt: Bool
}

@MainActor
final class CloudSettingsSync {
    private static let payloadKey = "prompti.syncedTripPreferences.v1"
    private let store: NSUbiquitousKeyValueStore
    private let isEnabled: Bool
    private var observer: NSObjectProtocol?
    private var lastAppliedTimestamp: Date = .distantPast
    private var isApplyingRemote = false

    init(store: NSUbiquitousKeyValueStore = .default, enabled: Bool = true) {
        self.store = store
        self.isEnabled = enabled
    }

    func start(observing settings: AppSettings) {
        guard isEnabled else { return }
        store.synchronize()
        applyRemoteIfNewer(into: settings)
        observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: store,
            queue: .main
        ) { [weak self, weak settings] _ in
            Task { @MainActor [weak self, weak settings] in
                guard let self, let settings else { return }
                self.applyRemoteIfNewer(into: settings)
            }
        }
    }

    func stop() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
    }

    func push(_ settings: AppSettings, now: Date = .now) {
        guard isEnabled, !isApplyingRemote else { return }
        let snapshot = SyncedTripPreferences(
            updatedAt: now,
            destinationID: settings.destinationID,
            customDestination: settings.customDestination,
            languageCode: settings.languageCode,
            explanationLanguage: settings.explanationLanguage,
            difficulty: settings.difficulty,
            questionCount: settings.questionCount,
            generationMode: settings.generationMode,
            inventoryTarget: settings.inventoryTarget,
            speechRate: settings.speechRate,
            autoSpeakPrompt: settings.tts.autoSpeakPrompt
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        lastAppliedTimestamp = now
        store.set(data, forKey: Self.payloadKey)
        store.synchronize()
    }

    @discardableResult
    func applyRemoteIfNewer(into settings: AppSettings) -> Bool {
        guard isEnabled,
              let data = store.data(forKey: Self.payloadKey),
              let remote = try? JSONDecoder().decode(SyncedTripPreferences.self, from: data),
              remote.updatedAt > max(lastAppliedTimestamp, settings.preferencesUpdatedAt) else {
            return false
        }
        isApplyingRemote = true
        defer { isApplyingRemote = false }
        lastAppliedTimestamp = remote.updatedAt
        settings.applySyncedPreferences(remote)
        return true
    }

    /// Pure merge helper used by unit tests to verify last-write-wins semantics.
    static func shouldApply(remote: SyncedTripPreferences, localUpdatedAt: Date) -> Bool {
        remote.updatedAt > localUpdatedAt
    }
}
