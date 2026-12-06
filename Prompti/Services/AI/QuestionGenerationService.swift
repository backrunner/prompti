import Foundation

enum QuestionGenerationStage: Sendable {
    case generating
    case reviewing
}

/// Controls how pending slots are packed into provider calls.
/// - `single`: 1 question per call (lowest latency per item, default for tests/on-device).
/// - `hybridFirstFast`: slot 0 runs as a 1-question fast lane for instant session start,
///   while sibling/subsequent slots pack into batches of `batchSize` (2–4) to slash round trips.
/// - `fixedBatch`: every eligible wave packs up to `batchSize` questions per generate+review call
///   (ideal for macOS Question Studio and background inventory preparation).
enum BatchStrategy: Equatable, Sendable {
    case single
    case hybridFirstFast(batchSize: Int = 3)
    case fixedBatch(Int)

    var maxBatchSize: Int {
        switch self {
        case .single: 1
        case .hybridFirstFast(let size): max(1, min(4, size))
        case .fixedBatch(let size): max(1, min(4, size))
        }
    }
}

/// Incremental pipeline signals. `.stage` may move backwards internally when a
/// rejected question is regenerated; callers that display progress should keep the
/// furthest stage shown instead of regressing.
enum QuestionGenerationEvent: Sendable {
    case stage(QuestionGenerationStage)
    case approved([GeneratedQuestion])
    /// Active work keyed by attempt; nil removes a finished attempt.
    case activity(UUID, QuestionGenerationStage?)
}

actor QuestionGenerationService {
    typealias ProviderFactory = @Sendable (ProviderConfiguration, UUID) throws -> any QuestionProvider
    private let secureStore: SecureStore
    private let usageSink: UsageSink?
    private let providerFactory: ProviderFactory?
    private let reviewMode: @Sendable () async -> QuestionReviewMode
    private let fastReviewerFactory: (@Sendable (UUID) throws -> any FastQuestionReviewer)?
    #if canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(MLXHuggingFace) && canImport(HuggingFace) && canImport(Tokenizers)
    private let mlxRuntime: MLXRuntimeStore?
    #endif

    #if canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(MLXHuggingFace) && canImport(HuggingFace) && canImport(Tokenizers)
    init(secureStore: SecureStore, usageSink: UsageSink? = nil, providerFactory: ProviderFactory? = nil,
         reviewMode: @escaping @Sendable () async -> QuestionReviewMode = { .generationModel },
         fastReviewerFactory: (@Sendable (UUID) throws -> any FastQuestionReviewer)? = nil,
         mlxRuntime: MLXRuntimeStore? = nil) {
        self.secureStore = secureStore
        self.usageSink = usageSink
        self.providerFactory = providerFactory
        self.reviewMode = reviewMode
        self.fastReviewerFactory = fastReviewerFactory
        self.mlxRuntime = mlxRuntime
    }
    #else
    init(secureStore: SecureStore, usageSink: UsageSink? = nil, providerFactory: ProviderFactory? = nil,
         reviewMode: @escaping @Sendable () async -> QuestionReviewMode = { .generationModel },
         fastReviewerFactory: (@Sendable (UUID) throws -> any FastQuestionReviewer)? = nil) {
        self.secureStore = secureStore
        self.usageSink = usageSink
        self.providerFactory = providerFactory
        self.reviewMode = reviewMode
        self.fastReviewerFactory = fastReviewerFactory
    }
    #endif

    private enum GroupOutcome: Sendable {
        case outline([String])
        case batch(BatchResult)
    }

    private struct BatchResult: Sendable {
        var slot: Int
        var extraSlots: [Int] = []
        var requestedCount: Int = 1
        var batchID: UUID
        var questions: [GeneratedQuestion]
        var error: Error?
        var budgetExhausted = false
        var review: QuestionReviewProvenance? = nil
        var retryReason: String? = nil
        var diversityKeys: [String] = []
    }

    /// One reservation table per job, shared by parallel questions before review.
    /// Even simultaneous identical output is sent for paid review at most once.
    private actor CandidateFilter {
        var signatures: Set<String>
        var ids = Set<UUID>()
        var duplicates: QuestionDuplicateIndex

        init(signatures: Set<String>, history: [GeneratedQuestion], languageCode: String? = nil) {
            self.signatures = signatures
            duplicates = QuestionDuplicateIndex(questions: history, languageCode: languageCode, maxSameOpeningPerSession: 2)
        }

        func reserve(_ questions: [GeneratedQuestion]) -> (kept: [GeneratedQuestion], rejectionGuidance: String?) {
            var kept: [GeneratedQuestion] = []
            var firstGuidance: String?
            for question in questions {
                guard ids.insert(question.id).inserted,
                      signatures.insert(question.contentSignature).inserted else {
                    firstGuidance = firstGuidance ?? DuplicateRejectionReason.exactDuplicate.retryGuidance
                    continue
                }
                if let reason = duplicates.checkAndInsert(question) {
                    firstGuidance = firstGuidance ?? reason.retryGuidance
                    continue
                }
                kept.append(question)
            }
            return (kept, firstGuidance)
        }
    }

    private func provider(configuration: ProviderConfiguration, jobID: UUID) throws -> any QuestionProvider {
        if let providerFactory { return try providerFactory(configuration, jobID) }
        switch configuration.kind {
        case .apple:
            guard #available(iOS 26.0, macOS 26.0, *) else { throw GenerationError.modelUnavailable }
            return AppleQuestionProvider(usageSink: usageSink, jobID: jobID)
        case .mlxOnDevice:
            #if canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(MLXHuggingFace) && canImport(HuggingFace) && canImport(Tokenizers)
            guard let mlxRuntime else { throw GenerationError.modelUnavailable }
            return MLXQuestionProvider(modelID: configuration.model, runtime: mlxRuntime, usageSink: usageSink, jobID: jobID)
            #else
            throw GenerationError.unsupportedProvider
            #endif
        case .localServer:
            let key = secureStore.readAPIKey(for: configuration) ?? ""
            return RemoteAIClient(configuration: configuration, apiKey: key, usageSink: usageSink, jobID: jobID)
        default:
            guard let key = secureStore.readAPIKey(for: configuration), !key.isEmpty else { throw GenerationError.missingAPIKey }
            return RemoteAIClient(configuration: configuration, apiKey: key, usageSink: usageSink, jobID: jobID)
        }
    }

    func reviewScene(_ input: String, configuration: ProviderConfiguration) async throws -> SceneReview {
        let normalized = try ContentSafety.normalizeScene(input)
        let review = try await providerReviewScene(normalized, configuration: configuration)
        guard review.isAllowed else {
            throw GenerationError.unsafeContent(String(localized: "That situation is outside Prompti's travel-learning scope."))
        }
        return SceneReview(isAllowed: true, normalized: try ContentSafety.normalizeScene(review.normalized), reason: review.reason)
    }

    /// Each slot generates and reviews one question independently (or in small
    /// batches when `batchSize > 1`, e.g. for macOS Question Studio / background
    /// preparation). A rejected slot gets at most two fresh attempts with targeted
    /// failure guidance, within the same bounded job.
    func generate(
        _ request: TrainingRequest,
        configuration: ProviderConfiguration,
        jobID: UUID = UUID(),
        excluding signatures: Set<String> = [],
        allowsRegeneration: Bool = true,
        batchSize: Int = 1,
        batchStrategy: BatchStrategy? = nil,
        reserveAdditionalAttempt: (@Sendable () async -> Bool)? = nil,
        deadline: ContinuousClock.Instant? = nil,
        events: (@Sendable (QuestionGenerationEvent) async throws -> Void)? = nil
    ) async throws -> [GeneratedQuestion] {
        try Task.checkCancellation()
        guard (1...20).contains(request.count), !request.kinds.isEmpty, !request.scenes.isEmpty else {
            throw GenerationError.invalidScene(String(localized: "Choose at least one scene, one question style and 1–20 questions."))
        }

        try await events?(.stage(.generating))

        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-prompti-demo") {
            let activityID = UUID()
            try await events?(.activity(activityID, .generating))
            if ProcessInfo.processInfo.arguments.contains("-prompti-ui-slow-generation") {
                try await Task.sleep(for: .seconds(4))
            }
            if ProcessInfo.processInfo.arguments.contains("-prompti-ui-generation-error") {
                throw GenerationError.providerUnavailable
            }
            if ProcessInfo.processInfo.arguments.contains("-prompti-ui-fill-error"), request.count < 3 {
                throw GenerationError.providerUnavailable
            }
            try await events?(.activity(activityID, .reviewing))
            try await events?(.stage(.reviewing))
            if ProcessInfo.processInfo.arguments.contains("-prompti-ui-slow-generation") {
                try await Task.sleep(for: .seconds(1))
            }
            let generated = DemoQuestions.make(request: request)
            let result = ProcessInfo.processInfo.arguments.contains("-prompti-ui-partial-generation")
                ? Array(generated.prefix(max(1, request.count - 2)))
                : generated
            if ProcessInfo.processInfo.arguments.contains("-prompti-ui-auto-fill"), result.count > 1 {
                // Deliver an early batch so the session can open while the rest
                // keep generating in the background.
                try await events?(.approved(Array(result.prefix(1))))
                try await events?(.activity(activityID, .generating))
                try await Task.sleep(for: .seconds(ProcessInfo.processInfo.arguments.contains("-prompti-ui-waiting") ? 30 : 6))
                try await events?(.approved(Array(result.dropFirst(1))))
            } else {
                try await events?(.approved(result))
            }
            try await events?(.activity(activityID, nil))
            return result
        }
        #endif

        let selectedReviewMode = await reviewMode()
        try Task.checkCancellation()
        let reviewer: (any FastQuestionReviewer)?
        if selectedReviewMode == .typeSafeJev {
            if let fastReviewerFactory { reviewer = try fastReviewerFactory(jobID) }
            else {
                guard let key = secureStore.readReviewKey(), !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw TypeSafeReviewError.missingKey
                }
                reviewer = TypeSafeReviewClient(apiKey: key, usageSink: usageSink, jobID: jobID)
            }
        } else { reviewer = nil }
        let provider = try provider(configuration: configuration, jobID: jobID)
        // Remote cloud providers tolerate 3 parallel calls; local servers use 2;
        // on-device Apple/MLX models serialize to keep GPU/unified memory responsive.
        let concurrency: Int = switch configuration.kind {
        case .apple, .mlxOnDevice: 1
        case .localServer: 2
        default: 3
        }
        let effectiveStrategy: BatchStrategy
        if let batchStrategy {
            effectiveStrategy = batchStrategy
        } else if batchSize > 1 {
            effectiveStrategy = .fixedBatch(batchSize)
        } else {
            effectiveStrategy = .single
        }
        let clampedBatchSize = effectiveStrategy.maxBatchSize
        let reserveFirstFastLane: Bool = {
            if case .hybridFirstFast = effectiveStrategy { return true }
            return false
        }()
        let deadline = deadline ?? ContinuousClock.now.advanced(by: Self.jobDuration(for: request.count))
        // Forgiving mode deliberately asks for a small candidate cushion. The
        // final set is still capped at the requested count, so extra approved
        // candidates are never shown or persisted.
        let extraCandidates = allowsRegeneration && request.generationMode == .forgiving
            ? min(10, max(2, (request.count + 1) / 2)) : 0
        let generationTarget = request.count + extraCandidates
        let maxAttemptsPerQuestion = allowsRegeneration ? 3 : 1
        let candidateFilter = CandidateFilter(signatures: signatures, history: request.previousQuestions, languageCode: request.language.code)
        let sceneSlots = SceneGenerationPlan.slots(for: request)
        let kinds: [QuestionKind] = [.multipleChoice, .cloze, .spoken].filter { request.kinds.contains($0) }
        // Pre-assign mutually exclusive, history-aware micro-scenarios so parallel
        // chains never collide on the same travel cliché.
        var initialPlans = DiversityPlanner.plans(for: sceneSlots, kinds: kinds, previousQuestions: request.previousQuestions)
        let shouldOutline = configuration.kind != .apple
            && (request.count >= 4 || (request.customScene != nil && request.count >= 2))
        let initialOverused = DiversityPlanner.overusedConstraints(
            from: request.previousQuestions,
            languageCode: request.language.code
        )
        // For fixed batches / Studio waves, brainstorm all slot briefs in one shared
        // context window before fanning out. For hybrid first-fast sessions, overlap
        // outlining slots 1..<N behind slot 0 so Question #1 incurs zero extra delay.
        if shouldOutline, !reserveFirstFastLane {
            let briefs = await provider.planScenarioBriefs(
                for: request,
                slots: initialPlans,
                avoidOpenings: initialOverused.openings,
                avoidKeywords: initialOverused.keywords
            )
            for idx in 0..<min(initialPlans.count, briefs.count) {
                initialPlans[idx].creativeBrief = briefs[idx]
            }
        }
        let needsDeferredOutline = shouldOutline && reserveFirstFastLane && initialPlans.count > 1

        // All mutable scheduler state lives inside the group body so nothing is
        // sent across isolation domains while children are running.
        let approved: [GeneratedQuestion] = try await withThrowingTaskGroup(of: GroupOutcome.self) { group in
            var awaitingDeferredOutline = needsDeferredOutline
            var seen = signatures
            var duplicates = QuestionDuplicateIndex(
                questions: request.previousQuestions,
                languageCode: request.language.code,
                maxSameOpeningPerSession: 2
            )
            var approved: [GeneratedQuestion] = []
            var approvedIDs = Set<UUID>()
            var pending = Array(0..<generationTarget)
            var attempts = Array(repeating: 0, count: generationTarget)
            var slotScenes: [TravelScene?] = sceneSlots.map { $0 } + Array(repeating: nil, count: extraCandidates)
            var slotPlans: [SlotScenarioPlan?] = initialPlans.map { $0 } + Array(repeating: nil, count: extraCandidates)
            var slotRetryGuidance: [Int: String] = [:]
            var usedDiversityKeys = Set(request.previousQuestions.compactMap { $0.generation?.diversityKey } + initialPlans.map(\.diversityKey))
            var jobFactCounts: [String: Int] = [:]
            var remainingByScene = Dictionary(grouping: sceneSlots, by: \.id).mapValues(\.count)
            var activeByScene: [String: Int] = [:]
            var inFlightRequests = 0
            var inFlightQuestions = 0
            var firstError: Error?
            var terminalError = false
            func schedule() -> Bool {
                guard !Task.isCancelled, approved.count < request.count, !terminalError, !pending.isEmpty,
                      approved.count + inFlightQuestions < generationTarget,
                      ContinuousClock.now < deadline else { return false }
                // Successful peers may have filled a retry's scene already.
                pending.removeAll { slot in
                    guard let scene = slotScenes[slot] else { return false }
                    return remainingByScene[scene.id, default: 0] == 0
                }
                guard !pending.isEmpty else { return false }
                let slot = pending.removeFirst()
                // Flexible candidates compete only for unfilled scene quotas;
                // fast/easy scenes must never consume another scene's places.
                guard let scene = slotScenes[slot] ?? sceneSlots.filter({ remainingByScene[$0.id, default: 0] > 0 }).max(by: {
                    remainingByScene[$0.id, default: 0] - activeByScene[$0.id, default: 0]
                        < remainingByScene[$1.id, default: 0] - activeByScene[$1.id, default: 0]
                }) else { return false }
                slotScenes[slot] = scene
                let assignedKind = kinds[slot % kinds.count]
                let needsReservation = slot >= request.count || attempts[slot] > 0
                let plan: SlotScenarioPlan
                if attempts[slot] == 0, let preset = slotPlans[slot], preset.sceneID == scene.id {
                    plan = preset
                } else {
                    let fresh = DiversityPlanner.nextPlan(for: scene.id, kind: assignedKind, avoidingKeys: usedDiversityKeys)
                    usedDiversityKeys.insert(fresh.diversityKey)
                    slotPlans[slot] = fresh
                    plan = fresh
                }

                // Pack up to `clampedBatchSize` same-scene, same-kind pending slots into
                // one generate+review round-trip (keeping slot 0 as a 1-question fast lane
                // in `.hybridFirstFast` mode so the first question arrives immediately).
                var packedExtraSlots: [Int] = []
                let allowPackingThisSlot = clampedBatchSize > 1
                    && attempts[slot] == 0
                    && slot < request.count
                    && (!reserveFirstFastLane || slot > 0)
                if allowPackingThisSlot {
                    let remainingSceneNeed = remainingByScene[scene.id, default: 0] - activeByScene[scene.id, default: 0]
                    let remainingTotalHeadroom = max(0, generationTarget - (approved.count + inFlightQuestions) - 1)
                    let maxExtras = min(clampedBatchSize - 1, remainingSceneNeed - 1, remainingTotalHeadroom)
                    if maxExtras > 0 {
                        let extraSlots = pending.filter { candidate in
                            candidate < request.count && attempts[candidate] == 0
                                && slotScenes[candidate]?.id == scene.id
                                && kinds[candidate % kinds.count] == assignedKind
                        }.prefix(maxExtras)
                        if !extraSlots.isEmpty {
                            packedExtraSlots = Array(extraSlots)
                            let consumed = Set(packedExtraSlots)
                            pending.removeAll { consumed.contains($0) }
                        }
                    }
                }
                let requestedInBatch = 1 + packedExtraSlots.count
                var batchPlans: [SlotScenarioPlan] = [plan]
                for extraSlot in packedExtraSlots {
                    if let preset = slotPlans[extraSlot], preset.sceneID == scene.id {
                        batchPlans.append(preset)
                    } else {
                        let fresh = DiversityPlanner.nextPlan(for: scene.id, kind: assignedKind, avoidingKeys: usedDiversityKeys)
                        usedDiversityKeys.insert(fresh.diversityKey)
                        slotPlans[extraSlot] = fresh
                        batchPlans.append(fresh)
                    }
                }

                var batch = request
                batch.count = requestedInBatch
                batch.kinds = [assignedKind]
                batch.previousPrompts = Array((request.previousPrompts + approved.map(\.prompt)).suffix(12))
                batch.scenes = [scene]
                batch.slotSeed = plan
                batch.batchSeeds = requestedInBatch > 1 ? batchPlans : []
                batch.featuredFacts = DiversityPlanner.selectFeaturedFacts(
                    for: batch,
                    previousQuestions: request.previousQuestions + approved,
                    jobFactCounts: &jobFactCounts,
                    limit: 3
                )
                let overused = DiversityPlanner.overusedConstraints(
                    from: request.previousQuestions + approved,
                    languageCode: request.language.code
                )
                batch.avoidOpenings = overused.openings
                batch.avoidKeywords = overused.keywords
                // Escalate generation temperature slightly on retries to break mode collapse.
                batch.samplingTemperature = switch attempts[slot] {
                case 0: 0.85
                case 1: 0.95
                default: 1.0
                }
                var diversityHint = plan.hintText
                if attempts[slot] > 0 {
                    let fix = slotRetryGuidance[slot]
                        ?? "Recheck tourist role, structure, unique answer and all quality rules."
                    batch.retryGuidance = fix
                    diversityHint += "; Fresh replacement: " + fix
                }
                batch.diversityHint = diversityHint
                let active = batch
                let batchID = UUID()
                let capturedExtraSlots = packedExtraSlots
                let capturedKeys = batchPlans.map(\.diversityKey)
                attempts[slot] += 1
                for extra in packedExtraSlots { attempts[extra] += 1 }
                inFlightRequests += 1
                inFlightQuestions += requestedInBatch
                activeByScene[scene.id, default: 0] += requestedInBatch
                group.addTask {
                    if needsReservation, let reserveAdditionalAttempt, !(await reserveAdditionalAttempt()) {
                        return .batch(BatchResult(slot: slot, extraSlots: capturedExtraSlots, requestedCount: requestedInBatch,
                                                  batchID: batchID, questions: [], error: nil, budgetExhausted: true))
                    }
                    return .batch(await self.runBatch(active, slot: slot, extraSlots: capturedExtraSlots, batchID: batchID, provider: provider,
                        deadline: deadline, candidateFilter: candidateFilter, reviewer: reviewer,
                        configuration: configuration, diversityKeys: capturedKeys, events: events))
                }
                return true
            }
            if awaitingDeferredOutline {
                // Launch slot 0 immediately (zero extra latency for Question #1) and
                // run Stage-1 outlining as a sibling group task so slot 0's approved
                // event delivers the instant it completes, even if outlining is slower.
                _ = schedule()
                let tailPlans = Array(initialPlans.dropFirst())
                group.addTask {
                    .outline(await provider.planScenarioBriefs(
                        for: request,
                        slots: tailPlans,
                        avoidOpenings: initialOverused.openings,
                        avoidKeywords: initialOverused.keywords
                    ))
                }
            } else {
                while inFlightRequests < concurrency, schedule() { }
            }
            while let outcome = try await group.next() {
                let result: BatchResult
                switch outcome {
                case .outline(let briefs):
                    awaitingDeferredOutline = false
                    for (offset, brief) in briefs.enumerated() {
                        let targetSlot = offset + 1
                        if targetSlot < slotPlans.count {
                            slotPlans[targetSlot]?.creativeBrief = brief
                        }
                    }
                    while inFlightRequests < concurrency, schedule() { }
                    continue
                case .batch(let batchResult):
                    result = batchResult
                }
                inFlightRequests = max(0, inFlightRequests - 1)
                inFlightQuestions = max(0, inFlightQuestions - result.requestedCount)
                guard let assignedScene = slotScenes[result.slot] else { throw GenerationError.malformedResponse }
                activeByScene[assignedScene.id] = max(0, activeByScene[assignedScene.id, default: 0] - result.requestedCount)
                try Task.checkCancellation()
                try await events?(.activity(result.batchID, nil))
                var deliveredCount = 0
                if let error = result.error {
                    if let error = error as? TypeSafeReviewError {
                        group.cancelAll()
                        throw error
                    }
                    if firstError == nil { firstError = error }
                    if error is CancellationError { throw CancellationError() }
                    if !Self.canRegenerate(after: error) { terminalError = true }
                    slotRetryGuidance[result.slot] = "Return valid complete JSON matching the schema without truncation."
                } else {
                    if let retryReason = result.retryReason {
                        slotRetryGuidance[result.slot] = retryReason
                    }
                    var delivered: [GeneratedQuestion] = []
                    var remaining = remainingByScene[assignedScene.id, default: 0]
                    for (offset, var question) in result.questions.enumerated() where remaining > 0 {
                        guard approvedIDs.insert(question.id).inserted,
                              seen.insert(question.contentSignature).inserted,
                              duplicates.insert(question) else { continue }
                        let key = offset < result.diversityKeys.count ? result.diversityKeys[offset] : result.diversityKeys.first
                        question.sceneID = question.sceneID ?? assignedScene.id
                        question.generation = GenerationMetadata(jobID: jobID, batchID: result.batchID,
                            provider: configuration.kind.rawValue, model: configuration.model, createdAt: .now,
                            sourceFactIDs: question.sourceFactIDs ?? [], checks: QuestionReview.checks,
                            sourceFacts: zip(PromptBuilder.factIDs(for: request), PromptBuilder.facts(for: request)).compactMap {
                                (question.sourceFactIDs ?? []).contains($0.0) ? GenerationSourceFact(id: $0.0, text: $0.1) : nil
                            }, review: result.review, diversityKey: key)
                        approved.append(question)
                        delivered.append(question)
                        remaining -= 1
                        remainingByScene[assignedScene.id] = remaining
                    }
                    deliveredCount = delivered.count
                    if !delivered.isEmpty { try await events?(.approved(delivered)) }
                }
                try Task.checkCancellation()
                if approved.count == request.count {
                    group.cancelAll()
                    break
                }
                if deliveredCount < result.requestedCount, !terminalError, !result.budgetExhausted {
                    let allSlots = [result.slot] + result.extraSlots
                    let shortfallSlots = allSlots.dropFirst(deliveredCount)
                    for retrySlot in shortfallSlots.reversed() where attempts[retrySlot] < maxAttemptsPerQuestion {
                        if let reason = result.retryReason { slotRetryGuidance[retrySlot] = reason }
                        pending.insert(retrySlot, at: 0)
                    }
                }
                while !awaitingDeferredOutline && inFlightRequests < concurrency, schedule() { }
            }
            if approved.isEmpty {
                if ContinuousClock.now >= deadline { throw GenerationError.timedOut }
                if let firstError { throw firstError }
            }
            return approved
        }
        try Task.checkCancellation()
        guard !approved.isEmpty else { throw GenerationError.noApprovedQuestions }
        return approved
    }

    /// One question's (or small batch's) generate -> sanitize -> validate -> review chain.
    /// Errors and failure diagnostics are returned so sibling batches keep running and
    /// retries receive targeted guidance.
    private func runBatch(
        _ batch: TrainingRequest,
        slot: Int,
        extraSlots: [Int] = [],
        batchID: UUID,
        provider: any QuestionProvider,
        deadline: ContinuousClock.Instant,
        candidateFilter: CandidateFilter,
        reviewer: (any FastQuestionReviewer)?,
        configuration: ProviderConfiguration,
        diversityKeys: [String],
        events: (@Sendable (QuestionGenerationEvent) async throws -> Void)?
    ) async -> BatchResult {
        do {
            try Task.checkCancellation()
            try await events?(.activity(batchID, .generating))
            try await events?(.stage(.generating))
            let output = try await ProviderDeadline.run(until: min(deadline, .now.advanced(by: .seconds(120)))) {
                try await provider.generate(batch)
            }
            var firstFailure: String?
            var valid: [GeneratedQuestion] = []
            for raw in output.prefix(batch.count) {
                var question = ContentSafety.sanitize(raw)
                if let failure = ContentSafety.diagnose(question, request: batch) {
                    firstFailure = firstFailure ?? failure.retryInstruction
                    continue
                }
                guard question.sourceFactIDs != nil,
                      question.kind != .spoken || question.rubric != nil,
                      question.kind != .cloze || question.cloze != nil else {
                    firstFailure = firstFailure ?? "Include all required structured fields (sourceFactIDs, cloze, or spoken rubric)."
                    continue
                }
                question.sceneID = question.sceneID ?? batch.scenes.first?.id
                valid.append(question)
            }
            try Task.checkCancellation()
            let reservation = await candidateFilter.reserve(valid)
            let candidates = reservation.kept
            guard !candidates.isEmpty else {
                let reason = firstFailure ?? reservation.rejectionGuidance
                    ?? "Previous candidate duplicated an existing question. Write a completely different travel exchange and vocabulary."
                return BatchResult(slot: slot, extraSlots: extraSlots, requestedCount: batch.count, batchID: batchID,
                                   questions: [], error: nil, retryReason: reason, diversityKeys: diversityKeys)
            }
            try await events?(.activity(batchID, .reviewing))
            try await events?(.stage(.reviewing))
            let reviewed = try await ProviderDeadline.run(until: min(deadline, .now.advanced(by: .seconds(120)))) {
                try await Self.review(candidates, request: batch, provider: provider, reviewer: reviewer, configuration: configuration)
            }
            let decisions = reviewed.decisions
            try Task.checkCancellation()
            let ids = Set(candidates.map(\.id))
            guard !decisions.isEmpty,
                  Set(decisions.map(\.questionID)).count == decisions.count,
                  decisions.allSatisfy({ ids.contains($0.questionID) }) else {
                return BatchResult(slot: slot, extraSlots: extraSlots, requestedCount: batch.count, batchID: batchID,
                                   questions: [], error: GenerationError.malformedResponse)
            }
            let allowed = Set(decisions.filter(\.approved).map(\.questionID))
            let approvedQuestions = candidates.filter { allowed.contains($0.id) }
            let retryReason = approvedQuestions.count < batch.count ? Self.retryGuidance(from: decisions) : nil
            return BatchResult(slot: slot, extraSlots: extraSlots, requestedCount: batch.count, batchID: batchID,
                               questions: approvedQuestions, error: nil, review: reviewed.provenance,
                               retryReason: retryReason, diversityKeys: diversityKeys)
        } catch {
            return BatchResult(slot: slot, extraSlots: extraSlots, requestedCount: batch.count, batchID: batchID,
                               questions: [], error: error)
        }
    }

    /// Extracts safe, actionable retry guidance from rejected review decisions.
    /// Never forwards reviewer text when `safe == false` so unsafe phrasing is
    /// never echoed back into a subsequent prompt.
    private static func retryGuidance(from decisions: [QuestionReview]) -> String? {
        guard let rejected = decisions.first(where: { !$0.approved }) else { return nil }
        if !rejected.safe {
            return "Previous attempt failed safety review. Keep content strictly within safe, neutral everyday travel conversation."
        }
        var failedDimensions: [String] = []
        if !rejected.language { failedDimensions.append("language/context-note rules") }
        if !rejected.scene { failedDimensions.append("tourist role or scene match") }
        if !rejected.natural { failedDimensions.append("natural conversational phrasing or non-repetition") }
        if !rejected.answer { failedDimensions.append("single unambiguous answer and clear distractors") }
        if !rejected.difficulty { failedDimensions.append("difficulty length and complexity limits") }
        let summary = failedDimensions.isEmpty ? "quality checks" : failedDimensions.joined(separator: ", ")
        let cleanReason = rejected.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanReason.isEmpty, cleanReason.count <= 160, ContentSafety.isLocallySafe(cleanReason),
           !cleanReason.contains("```"), !cleanReason.contains("{") {
            return "Fix \(summary). Reviewer note: \(cleanReason)"
        }
        return "Fix \(summary). Recheck tourist role, unique answer, and difficulty constraints."
    }

    private static func review(_ questions: [GeneratedQuestion], request: TrainingRequest,
                               provider: any QuestionProvider, reviewer: (any FastQuestionReviewer)?,
                               configuration: ProviderConfiguration) async throws -> (decisions: [QuestionReview], provenance: QuestionReviewProvenance) {
        var provenance = QuestionReviewProvenance(provider: configuration.kind.rawValue, model: configuration.model)
        if let reviewer {
            if questions.count == 1, let question = questions.first {
                let assessment = try await reviewer.assess(question, request: request)
                try Task.checkCancellation()
                provenance.policyVersion = TypeSafeReviewClient.policyVersion
                provenance.jevModel = assessment.model
                provenance.probabilities = assessment.probabilities
                switch assessment.disposition {
                case .approve, .reject:
                    let approved = assessment.disposition == .approve
                    provenance.provider = "typesafe"
                    provenance.model = assessment.model
                    let decision = QuestionReview(questionID: question.id, safe: approved, language: approved,
                        scene: approved, natural: approved, answer: approved, difficulty: approved,
                        reason: approved ? "Jev review passed" : "Jev review rejected")
                    return ([decision], provenance)
                case .needsReview:
                    // Disclosed in Settings: only uncertain valid judgments escalate.
                    // Network/auth/schema failures never silently switch reviewers.
                    break
                }
            } else {
                // Multi-question batch with Jev: assess each item concurrently and
                // escalate only uncertain items to the generation model.
                var decisions: [QuestionReview] = []
                var escalated: [GeneratedQuestion] = []
                for question in questions {
                    let assessment = try await reviewer.assess(question, request: request)
                    try Task.checkCancellation()
                    provenance.policyVersion = TypeSafeReviewClient.policyVersion
                    provenance.jevModel = assessment.model
                    switch assessment.disposition {
                    case .approve, .reject:
                        let approved = assessment.disposition == .approve
                        decisions.append(QuestionReview(questionID: question.id, safe: approved, language: approved,
                            scene: approved, natural: approved, answer: approved, difficulty: approved,
                            reason: approved ? "Jev review passed" : "Jev review rejected"))
                    case .needsReview:
                        escalated.append(question)
                    }
                }
                if escalated.isEmpty {
                    provenance.provider = "typesafe"
                    provenance.model = provenance.jevModel ?? TypeSafeReviewClient.model
                    return (decisions, provenance)
                }
                let fallbackDecisions = try await provider.reviewQuestions(escalated, request: request)
                return (decisions + fallbackDecisions, provenance)
            }
        }
        try Task.checkCancellation()
        return (try await provider.reviewQuestions(questions, request: request), provenance)
    }

    func probeReview(apiKey: String) async throws {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-prompti-ui-jev-probe") {
            if ProcessInfo.processInfo.arguments.contains("-prompti-ui-jev-probe-failure") {
                try await Task.sleep(for: .seconds(3))
                throw TypeSafeReviewError.invalidKey
            }
            try await Task.sleep(for: .milliseconds(200))
            guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TypeSafeReviewError.missingKey }
            return
        }
        #endif
        try await TypeSafeReviewClient(apiKey: apiKey, usageSink: usageSink).probe()
    }

    static func jobDuration(for count: Int) -> Duration {
        .seconds(min(600, max(180, count * 30)))
    }

    private static func canRegenerate(after error: Error) -> Bool {
        if error is DecodingError { return true }
        guard let error = error as? GenerationError else { return false }
        switch error {
        case .malformedResponse, .truncatedOutput, .refused, .noApprovedQuestions,
             .timedOut, .providerUnavailable: return true
        default: return false
        }
    }

    func evaluateSpeech(_ question: GeneratedQuestion, transcript: String, confidence: Float?, languageCode: String,
                        explanationLanguage: ExplanationLanguage, configuration: ProviderConfiguration) async throws -> SpeechEvaluation {
        try Task.checkCancellation()
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              transcript.count <= 1000, confidence.map({ $0 >= 0.3 }) ?? true else {
            return SpeechAnswerEvaluator.evaluate(transcript: "", reference: question.correctAnswer, confidence: confidence)
        }
        guard ContentSafety.isLocallySafe(transcript) else { return unavailableSpeechFeedback() }
        do {
            let provider = try provider(configuration: configuration, jobID: UUID())
            let verdict = try await ProviderDeadline.run(until: .now.advanced(by: .seconds(45))) {
                try await provider.evaluateSpeech(question, transcript: transcript, languageCode: languageCode,
                                                  explanationLanguage: explanationLanguage)
            }
            try Task.checkCancellation()
            guard verdict.isValid else { return unavailableSpeechFeedback() }
            let title: String = switch verdict.result {
            case .correct: String(localized: "Meaning matched")
            case .incorrect: String(localized: "Check the meaning")
            default: String(localized: "Unable to judge")
            }
            return SpeechEvaluation(result: verdict.result, title: title, message: verdict.feedback)
        } catch is CancellationError { throw CancellationError() }
        catch { return unavailableSpeechFeedback() }
    }

    private func unavailableSpeechFeedback() -> SpeechEvaluation {
        SpeechEvaluation(result: .undetermined, title: String(localized: "Unable to judge"),
            message: String(localized: "Semantic feedback is unavailable. This attempt was not scored. Compare the sample answer or try again."))
    }

    func probe(configuration: ProviderConfiguration, apiKey candidateAPIKey: String? = nil) async throws -> StructuredOutputSupport {
        switch configuration.kind {
        case .apple:
            guard AppleModelCapability.status(for: "en") == .available else { throw GenerationError.modelUnavailable }
            return .supported
        case .mlxOnDevice:
            #if canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(MLXHuggingFace) && canImport(HuggingFace) && canImport(Tokenizers)
            guard let mlxRuntime else { throw GenerationError.modelUnavailable }
            return try await MLXQuestionProvider(modelID: configuration.model, runtime: mlxRuntime, usageSink: usageSink).probe()
            #else
            throw GenerationError.unsupportedProvider
            #endif
        case .localServer:
            let apiKey = candidateAPIKey ?? secureStore.readAPIKey(for: configuration) ?? ""
            return try await RemoteAIClient(configuration: configuration, apiKey: apiKey, usageSink: usageSink).probe()
        default:
            let apiKey = candidateAPIKey ?? secureStore.readAPIKey(for: configuration)
            guard let apiKey, !apiKey.isEmpty else { throw GenerationError.missingAPIKey }
            return try await RemoteAIClient(configuration: configuration, apiKey: apiKey, usageSink: usageSink).probe()
        }
    }

    private func providerReviewScene(_ scene: String, configuration: ProviderConfiguration) async throws -> SceneReview {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-prompti-demo") {
            return SceneReview(isAllowed: true, normalized: scene, reason: "Demo review")
        }
        #endif

        return try await provider(configuration: configuration, jobID: UUID()).reviewScene(scene)
    }
}

#if DEBUG
enum DemoQuestions {
    static func make(request: TrainingRequest) -> [GeneratedQuestion] {
        let sceneSlots = SceneGenerationPlan.slots(for: request)
        if ProcessInfo.processInfo.arguments.contains("-prompti-ui-multiple-blanks") {
            let cloze = ClozeContent(segments: ["東京までの切符を", "枚", "。"], blanks: [
                ClozeBlank(id: "quantity", options: ["二", "雨", "駅"], correctAnswer: "二"),
                ClozeBlank(id: "request", options: ["お願いします", "晴れです", "おいしいです"], correctAnswer: "お願いします")
            ])
            return (0..<request.count).map {
                GeneratedQuestion(kind: .cloze, prompt: cloze.prompt, options: [], correctAnswer: cloze.answer,
                    translation: "Two tickets to Tokyo, please.", explanation: "Give the quantity, then make a polite request.",
                    sceneID: sceneSlots[$0].id, cloze: cloze)
            }
        }
        let examples = [
            GeneratedQuestion(
                kind: .multipleChoice,
                prompt: request.language.code == "ja" ? "ご案内しましょうか？" : "Can I help you find something?",
                options: request.language.code == "ja" ? ["切符売り場はどこですか？", "三人です", "晴れです", "おいしいです"].map { QuestionOption(text: $0) } : ["Where is the ticket office?", "Three people", "It's sunny", "Very tasty"].map { QuestionOption(text: $0) },
                correctAnswer: request.language.code == "ja" ? "切符売り場はどこですか？" : "Where is the ticket office?",
                translation: "Station staff are offering help. Tell them what you need.",
                explanation: "A short, polite direction question you can reuse at stations.",
                sampleAnswer: nil
            ),
            GeneratedQuestion(
                kind: .cloze,
                prompt: request.language.code == "ja" ? "すみません、ICカードに ___ したいです。" : "Excuse me, I'd like to ___ my travel card.",
                options: request.language.code == "ja" ? ["チャージ", "予約", "交換", "案内"].map { QuestionOption(text: $0) } : ["top up", "close", "print", "lose"].map { QuestionOption(text: $0) },
                correctAnswer: request.language.code == "ja" ? "チャージ" : "top up",
                translation: "At a ticket machine or counter, you want to add value to your card.",
                explanation: "Use this when adding value to a transit card.",
                sampleAnswer: nil
            ),
            GeneratedQuestion(
                kind: .spoken,
                prompt: request.language.code == "ja" ? "駅員に新宿への行き方を聞いてください。" : "Ask how to get to the city centre.",
                options: [],
                correctAnswer: request.language.code == "ja" ? "新宿へはどう行けばいいですか？" : "How do I get to the city centre?",
                translation: "Ask how to reach your destination.",
                explanation: "A polite open question works even when several routes are possible.",
                sampleAnswer: request.language.code == "ja" ? "新宿へはどう行けばいいですか？" : "How do I get to the city centre?"
            )
        ]
        let activeExamples = ProcessInfo.processInfo.arguments.contains("-prompti-ui-spoken-question")
            ? examples.filter { $0.kind == .spoken }
            : examples
        return (0..<request.count).map {
            var question = activeExamples[$0 % activeExamples.count]
            if $0 == 0, ProcessInfo.processInfo.arguments.contains("-prompti-ui-long-answers") {
                let options = [
                    "Yes, please. Could you show me how to get to the visitor area by the bay? I would like to walk there, stop at the information desk, and ask about the afternoon guided tour.",
                    "No, thank you. I have already bought my train ticket for tomorrow morning, and I am waiting here for a friend who is bringing a suitcase and a map of the station.",
                    "There are three people in our group, and we would like a table near the window. We have not made a reservation, but we can wait until a table becomes available.",
                    "The weather was sunny yesterday, so we spent the entire afternoon outside. We took photographs of the buildings, bought postcards, and returned to our hotel before dinner."
                ]
                question = GeneratedQuestion(
                    kind: .multipleChoice,
                    prompt: "Would you like directions to the visitor area by the bay?",
                    options: options.map { QuestionOption(text: $0) },
                    correctAnswer: options[0],
                    translation: "A member of staff is offering directions. Choose a reply that accepts the offer and explains where you want to go.",
                    explanation: "Accept the offer politely, then explain your destination. The other replies talk about train tickets, restaurant seating, or yesterday's weather instead of asking for directions."
                )
            }
            question.id = UUID()
            question.sceneID = sceneSlots[$0].id
            return question
        }
    }
}
#endif
