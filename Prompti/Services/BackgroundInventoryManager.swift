import Foundation
import Observation
import SwiftData
#if os(iOS)
import BackgroundTasks
#endif

/// Coordinates proactive question inventory preparation across iOS and macOS:
/// - iOS: foreground low-watermark top-ups + opportunistic `BGProcessingTask`
///   scheduling so fresh questions are ready before the user opens a session.
/// - macOS: larger batch top-ups triggered automatically when iCloud syncs a new
///   trip preference from iPhone or periodically while Mac is plugged in.
@MainActor
@Observable
final class BackgroundInventoryManager {
    static let bgTaskIdentifier = "com.alkinum.prompti.inventory-prepare"

    private(set) var isPreparing = false
    private(set) var statusMessage: String?
    private var activeTask: Task<Int, Never>?
    private var activeContext: ModelContext?
    private var currentRunSaved = 0
    private var hasRegisteredBGTask = false

    #if os(iOS)
    func registerBackgroundTask(dependencies: AppDependencies) {
        guard !hasRegisteredBGTask else { return }
        hasRegisteredBGTask = true
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.bgTaskIdentifier, using: nil) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await dependencies.backgroundInventory.handleBackgroundProcessingTask(processingTask, dependencies: dependencies)
            }
        }
    }

    func scheduleBackgroundPreparationIfEnabled(settings: AppSettings) {
        guard settings.isPreGenerationEnabled else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.bgTaskIdentifier)
            return
        }
        let request = BGProcessingTaskRequest(identifier: Self.bgTaskIdentifier)
        request.requiresNetworkConnectivity = !settings.provider.kind.isOnDevice
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    private func handleBackgroundProcessingTask(_ task: BGProcessingTask, dependencies: AppDependencies) async {
        // Re-schedule next opportunistic window first.
        scheduleBackgroundPreparationIfEnabled(settings: dependencies.settings)
        task.expirationHandler = { [weak self] in
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
        let context = ModelContext(dependencies.modelContainer)
        let saved = await topUpIfNeeded(dependencies: dependencies, context: context, maxCountOverride: 6)
        task.setTaskCompleted(success: saved >= 0)
    }
    #endif

    func cancel() {
        activeTask?.cancel()
        activeTask = nil
        isPreparing = false
    }

    /// Tops up the active destination/language/difficulty inventory up to `settings.inventoryTarget`.
    /// Returns the number of newly saved approved questions (or `-1` on error/skip).
    @discardableResult
    func topUpIfNeeded(
        dependencies: AppDependencies,
        context: ModelContext,
        maxCountOverride: Int? = nil
    ) async -> Int {
        let settings = dependencies.settings
        guard settings.isPreGenerationEnabled, !isPreparing else { return 0 }
        let provider = settings.provider
        guard dependencies.inventoryConditions.allowsPreparation(
            wifiOnly: settings.preparationWiFiOnly,
            onDevice: provider.kind.isOnDevice || provider.kind == .localServer
        ) else { return 0 }
        guard !provider.kind.requiresAPIKey || dependencies.secureStore.readAPIKey(for: provider) != nil else { return 0 }
        if provider.kind == .mlxOnDevice {
            guard MLXModelManager.isSupportedOnThisPlatform,
                  dependencies.mlx.loadedModelID == provider.model else { return 0 }
        }

        let destination = settings.selectedDestination(in: dependencies.catalog)
        let language = destination.languages.first(where: { $0.code == settings.languageCode }) ?? destination.languages[0]

        let allQuestions = (try? context.fetch(FetchDescriptor<QuestionRecord>())) ?? []
        let allAttempts = (try? context.fetch(FetchDescriptor<AttemptRecord>())) ?? []
        let ready = QuestionInventory.available(
            allQuestions,
            attempts: allAttempts,
            destinationID: destination.id,
            languageCode: language.code,
            explanationLanguage: settings.explanationLanguage,
            difficulty: settings.difficulty
        )
        let shortfall = settings.inventoryTarget - ready.count
        guard shortfall > 0 else { return 0 }

        #if os(macOS)
        let defaultWaveCap = provider.kind.isOnDevice || provider.kind == .localServer ? 12 : 6
        #else
        let defaultWaveCap = 6
        #endif
        let desired = min(maxCountOverride ?? defaultWaveCap, shortfall)

        // Free on-device / local servers are not constrained by cloud API daily spend caps;
        // remote cloud providers strictly enforce the user's daily preparation limit.
        let isLocalFreeCompute = provider.kind.isOnDevice || provider.kind == .localServer
        let reservedCount: Int
        if isLocalFreeCompute {
            reservedCount = desired
        } else {
            reservedCount = settings.reservePreparationCount(desired)
        }
        guard reservedCount > 0 else {
            statusMessage = String(localized: "Advance preparation has reached today's limit. You can still start practice yourself.")
            return 0
        }

        isPreparing = true
        statusMessage = String(localized: "Preparing approved questions in the background…")
        defer { isPreparing = false }

        var request = TrainingRequest(
            destination: destination,
            language: language,
            explanationLanguage: settings.explanationLanguage,
            scenes: dependencies.catalog.suggestedScenes,
            customScene: nil,
            difficulty: settings.difficulty,
            kinds: [.multipleChoice, .cloze, .spoken],
            count: reservedCount,
            generationMode: settings.generationMode
        )
        let relevant = allQuestions
            .filter { $0.destinationID == destination.id && $0.languageCode == language.code }
            .sorted { $0.createdAt < $1.createdAt }
        request.previousQuestions = relevant.map(\.question)
        request.previousPrompts = Array(relevant.suffix(30).map(\.prompt))
        request.preparedSceneCounts = Dictionary(grouping: ready, by: \.sceneID).mapValues(\.count)
        request.reportFocusHints = QuestionInventory.recentReportHints(
            attempts: allAttempts,
            destinationID: destination.id,
            languageCode: language.code
        )
        let signatures = Set(relevant.map { $0.question.contentSignature })
        let strategy: BatchStrategy = provider.kind.isOnDevice ? .single : .fixedBatch(3)
        let activeRequest = request
        let reserveAttempt: (@Sendable () async -> Bool)?
        if isLocalFreeCompute {
            reserveAttempt = nil
        } else {
            reserveAttempt = { @Sendable in
                await MainActor.run { settings.reservePreparationCount(1) == 1 }
            }
        }
        activeContext = context
        defer { activeContext = nil }

        let runTask = Task<Int, Never> { @MainActor [weak self] in
            guard let self else { return 0 }
            self.currentRunSaved = 0
            let handleEvent: @Sendable (QuestionGenerationEvent) async throws -> Void = { event in
                guard case .approved(let approved) = event else { return }
                try await MainActor.run {
                    try self.saveApproved(approved, request: activeRequest, dependencies: dependencies)
                }
            }
            do {
                _ = try await dependencies.generation.generate(
                    activeRequest,
                    configuration: provider,
                    excluding: signatures,
                    batchStrategy: strategy,
                    reserveAdditionalAttempt: reserveAttempt,
                    events: handleEvent
                )
                try Task.checkCancellation()
                self.statusMessage = String(localized: "Your approved question tray has been topped up.")
                return self.currentRunSaved
            } catch is CancellationError {
                return self.currentRunSaved
            } catch {
                self.activeContext?.rollback()
                self.statusMessage = String(localized: "Advance preparation paused: \(error.localizedDescription)")
                return -1
            }
        }
        activeTask = runTask
        let savedTotal = await withTaskCancellationHandler {
            await runTask.value
        } onCancel: {
            runTask.cancel()
        }
        activeTask = nil
        return savedTotal
    }

    private func saveApproved(
        _ approved: [GeneratedQuestion],
        request: TrainingRequest,
        dependencies: AppDependencies
    ) throws {
        try Task.checkCancellation()
        guard let context = activeContext else { return }
        let saved = try QuestionInventory.save(approved, request: request, context: context)
        currentRunSaved += saved.count
        if !saved.isEmpty { dependencies.persistence.noteSave() }
    }
}
