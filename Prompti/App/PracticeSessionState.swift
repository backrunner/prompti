import Foundation
import Observation
import SwiftData

@MainActor
@Observable
final class PracticeSessionState {
    let id = UUID()
    private(set) var records: [QuestionRecord]
    let requestedCount: Int
    let request: TrainingRequest?
    /// Snapshot of the provider chosen when the set started; a retry may pick
    /// up a repaired configuration.
    var configuration: ProviderConfiguration?
    private(set) var isFilling = false
    private(set) var fillError: Error?
    /// Furthest pipeline stage reached by the current fill. Review rejections
    /// may send work back to generation internally, but this never regresses so
    /// the UI can show steady forward progress.
    private(set) var furthestStage: QuestionGenerationStage?
    private(set) var fillStartedAt: Date?
    private(set) var hasStartedFill = false
    private(set) var activeWork: [UUID: QuestionGenerationStage] = [:]
    var generatingCount: Int { activeWork.values.filter { $0 == .generating }.count }
    var reviewingCount: Int { activeWork.values.filter { $0 == .reviewing }.count }
    var isPaused: Bool { hasStartedFill && hasRemaining && !isFilling && fillError == nil }

    private var fillTask: Task<Void, Never>?
    private var fillContext: ModelContext?
    private var operationID = UUID()

    init(records: [QuestionRecord], request: TrainingRequest? = nil, configuration: ProviderConfiguration? = nil) {
        self.records = records
        self.request = request
        self.configuration = configuration
        requestedCount = request?.count ?? records.count
    }

    var hasRemaining: Bool { records.count < requestedCount && request != nil }

    /// User-facing fill problem. When some questions are ready a shortfall is a
    /// retryable remainder, not the raw pipeline error.
    var fillMessage: String? {
        guard let fillError else { return nil }
        if case GenerationError.noApprovedQuestions = fillError, !records.isEmpty {
            return String(localized: "Automatic preparation has stopped. Retry to prepare the remaining questions.")
        }
        return fillError.localizedDescription
    }

    /// Entering practice after partial generation must not silently start a
    /// second budgeted job. A visible retry remains an explicit user action.
    func fillIfNeeded(using generation: QuestionGenerationService, context: ModelContext) {
        guard !hasStartedFill, fillError == nil else { return }
        fill(using: generation, context: context)
    }

    func fill(using generation: QuestionGenerationService, context: ModelContext) {
        guard hasRemaining, !isFilling, let request, let configuration else { return }
        let operation = UUID()
        operationID = operation
        isFilling = true
        hasStartedFill = true
        fillStartedAt = .now
        activeWork.removeAll()
        fillError = nil
        furthestStage = nil
        fillContext = context
        // At most one bounded generation job per start/retry; its batches run
        // concurrently inside the service. No endless retry loop.
        let deadline = ContinuousClock.now.advanced(by: QuestionGenerationService.jobDuration(for: requestedCount - records.count))
        fillTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if operationID == operation {
                    isFilling = false
                    activeWork.removeAll()
                    fillTask = nil
                    fillContext = nil
                }
            }
            do {
                var batch = request
                batch.count = requestedCount - records.count
                batch.preparedSceneCounts = Dictionary(grouping: records, by: \.sceneID).mapValues(\.count)
                let existing = try context.fetch(FetchDescriptor<QuestionRecord>())
                let relevant = existing.filter { $0.destinationID == request.destination.id && $0.languageCode == request.language.code }
                    .sorted { $0.createdAt < $1.createdAt }
                let signatures = Set(relevant.map { $0.question.contentSignature })
                batch.previousQuestions = relevant.map(\.question)
                batch.previousPrompts = Array(relevant.suffix(30).map(\.prompt))
                batch.reportFocusHints = QuestionInventory.recentReportHints(
                    attempts: (try? context.fetch(FetchDescriptor<AttemptRecord>())) ?? [],
                    destinationID: request.destination.id,
                    languageCode: request.language.code
                )
                let activeRequest = batch
                // For remote/local-server fills of 4+ questions:
                // - When the user has 0 ready questions, use hybrid fast-first so question 1 arrives ASAP.
                // - When the user already has ready questions, pack remaining fills into 3-question batches.
                let strategy: BatchStrategy
                if !configuration.kind.isOnDevice && activeRequest.count >= 4 {
                    strategy = records.isEmpty ? .hybridFirstFast(batchSize: 3) : .fixedBatch(3)
                } else {
                    strategy = .single
                }
                _ = try await generation.generate(batch, configuration: configuration, jobID: id,
                    excluding: signatures, batchStrategy: strategy, deadline: deadline) { [weak self] event in
                    await self?.handleGenerationEvent(event, request: activeRequest, operation: operation)
                }
                try Task.checkCancellation()
                guard operationID == operation else { return }
                if hasRemaining {
                    fillError = GenerationError.noApprovedQuestions
                }
            } catch is CancellationError { }
            catch {
                guard operationID == operation else { return }
                fillError = error
            }
        }
    }

    private func handleGenerationEvent(_ event: QuestionGenerationEvent, request: TrainingRequest, operation: UUID) {
        guard operationID == operation else { return }
        switch event {
        case .activity(let id, let stage):
            activeWork[id] = stage
        case .stage(let stage):
            if stage == .reviewing { furthestStage = .reviewing }
            else if furthestStage == nil { furthestStage = .generating }
        case .approved(let questions):
            guard let context = fillContext else { return }
            do {
                let saved = try QuestionInventory.save(Array(questions.prefix(max(0, requestedCount - records.count))), request: request, context: context)
                let known = Set(records.map(\.id))
                records.append(contentsOf: saved.filter { !known.contains($0.id) })
            } catch {
                cancelFill()
                fillError = error
            }
        }
    }

    func cancelFill() {
        operationID = UUID()
        fillTask?.cancel()
        fillTask = nil
        fillContext = nil
        isFilling = false
        activeWork.removeAll()
    }
}

@MainActor
enum QuestionInventory {
    static func save(_ questions: [GeneratedQuestion], request: TrainingRequest, context: ModelContext) throws -> [QuestionRecord] {
        let existing = try context.fetch(FetchDescriptor<QuestionRecord>())
        let relevant = existing.filter { $0.destinationID == request.destination.id && $0.languageCode == request.language.code }
            .sorted { $0.createdAt < $1.createdAt }
        var duplicates = QuestionDuplicateIndex(questions: relevant.map(\.question), languageCode: request.language.code)
        var ids = Set(existing.map(\.id))
        var saved: [QuestionRecord] = []
        do {
            for question in questions {
                var isNew = ids.insert(question.id).inserted && duplicates.insert(question)
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-prompti-demo") { isNew = true }
                #endif
                guard isNew else { continue }
                guard let scene = request.scenes.first(where: { $0.id == question.sceneID }) ?? request.scenes.first else { continue }
                let record = QuestionRecord(question: question, request: request, scene: scene)
                context.insert(record)
                saved.append(record)
            }
            try context.save()
            return saved
        } catch { context.rollback(); throw error }
    }

    static func available(_ questions: [QuestionRecord], attempts: [AttemptRecord], destinationID: String,
                          languageCode: String, explanationLanguage: ExplanationLanguage, difficulty: TrainingDifficulty,
                          sceneIDs: Set<String>? = nil, kinds: Set<QuestionKind>? = nil) -> [QuestionRecord] {
        let attempted = Set(attempts.map(\.questionID))
        let relevant = questions.filter { $0.destinationID == destinationID && $0.languageCode == languageCode }
        var duplicates = QuestionDuplicateIndex(questions: relevant.filter {
            $0.isQuarantined || $0.isArchived || attempted.contains($0.id)
        }.map(\.question), languageCode: languageCode)
        return questions.filter {
            !$0.isQuarantined && !$0.isArchived && !attempted.contains($0.id)
                && $0.destinationID == destinationID && $0.languageCode == languageCode
                && $0.explanationLanguageCode == explanationLanguage.rawValue && $0.difficultyRaw == difficulty.rawValue
                && (sceneIDs == nil || sceneIDs!.contains($0.sceneID))
                && (kinds == nil || kinds!.contains(QuestionKind(rawValue: $0.kindRaw) ?? .multipleChoice))
                && duplicates.insert($0.question)
        }
    }

    /// Converts recent learner report categories into safe, non-sensitive quality
    /// reminders so repeated pain points steer future generation away from them.
    static func recentReportHints(attempts: [AttemptRecord], destinationID: String, languageCode: String) -> [String] {
        let recent = attempts
            .filter { $0.result == .reported && $0.destinationID == destinationID && $0.languageCode == languageCode }
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(20)
        let counts = Dictionary(grouping: recent.compactMap { ReportReason(rawValue: $0.reasonRaw) }, by: { $0 }).mapValues(\.count)
        var hints: [String] = []
        if counts[.incorrectAnswer, default: 0] >= 2 {
            hints.append("double-check that exactly one answer is unambiguously correct and distractors are clearly wrong")
        }
        if counts[.unnaturalLanguage, default: 0] >= 2 {
            hints.append("prioritize idiomatic, everyday spoken phrasing and natural politeness over textbook translations")
        }
        if counts[.unrelatedToDestination, default: 0] >= 2 {
            hints.append("keep the exchange grounded in the selected destination and scene")
        }
        return hints
    }

    static func clearUnused(context: ModelContext) throws {
        let attempted = Set(try context.fetch(FetchDescriptor<AttemptRecord>()).map(\.questionID))
        do {
            for record in try context.fetch(FetchDescriptor<QuestionRecord>()) where !attempted.contains(record.id) {
                record.isArchived = true // Synced tombstone prevents stale devices from restoring the tray.
            }
            try context.save()
        } catch { context.rollback(); throw error }
    }
}
