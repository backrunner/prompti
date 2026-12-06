import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

enum MLXRuntimeError: LocalizedError, Sendable {
    case simulatorUnsupported

    var errorDescription: String? {
        switch self {
        case .simulatorUnsupported:
            String(localized: "On-device MLX requires a physical Apple Silicon iPhone, iPad, or Mac.")
        }
    }
}

#if canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(MLXHuggingFace) && canImport(HuggingFace) && canImport(Tokenizers)
import HuggingFace
import MLX
import MLXGuidedGeneration
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers

/// Serializes MLX Metal GPU inference and caches the active `ModelContainer`
/// across requests. On iOS, caps GPU cache aggressively (20 MB) to stay within
/// mobile memory limits while downloading quantized weights on demand.
actor MLXRuntimeStore {
    private var loadedID: String?
    private var container: ModelContainer?

    func loadedModelID() -> String? { loadedID }

    func container(
        for modelID: String,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> ModelContainer {
        #if targetEnvironment(simulator)
        throw MLXRuntimeError.simulatorUnsupported
        #else
        if loadedID == modelID, let container { return container }
        // Release previous model and flush GPU buffer cache before loading another.
        container = nil
        loadedID = nil
        MLX.Memory.clearCache()
        #if os(iOS)
        MLX.Memory.cacheLimit = 20 * 1024 * 1024
        #else
        MLX.Memory.cacheLimit = 512 * 1024 * 1024
        #endif
        let configuration = ModelConfiguration(id: modelID)
        let loaded = try await #huggingFaceLoadModelContainer(
            configuration: configuration,
            progress: .download { downloadProgress in
                progress(downloadProgress.fractionCompleted)
            }
        )
        container = loaded
        loadedID = modelID
        return loaded
        #endif
    }

    func unload() {
        container = nil
        loadedID = nil
        #if !targetEnvironment(simulator)
        MLX.Memory.clearCache()
        #endif
    }
}

/// Embedded Apple Silicon MLX provider using grammar-constrained JSON Schema
/// decoding (`MLXGuidedGeneration`) with automatic fallback to `ChatSession`.
struct MLXQuestionProvider: QuestionProvider {
    let modelID: String
    let runtime: MLXRuntimeStore
    var usageSink: UsageSink? = nil
    var jobID: UUID? = nil
    var onProgress: (@Sendable (Double) -> Void)? = nil

    func generate(_ request: TrainingRequest) async throws -> [GeneratedQuestion] {
        let prompt = try PromptBuilder.questionPrompt(request)
        let maxTokens = min(3500, max(1200, request.count * 900))
        let temperature = Float(min(1.0, max(0.2, request.samplingTemperature ?? 0.85)))
        let sampling = GenerateParameters(
            maxTokens: maxTokens,
            temperature: temperature,
            topP: 0.92,
            repetitionPenalty: 1.12,
            repetitionContextSize: 64,
            presencePenalty: 0.4,
            presenceContextSize: 64
        )
        let data = try await generateJSON(
            system: PromptBuilder.systemInstructions,
            user: prompt,
            schema: RemoteAIClient.questionSchema(for: request.kinds),
            maxTokens: maxTokens,
            sampling: sampling,
            operation: "mlx_generation"
        )
        return try ResilientResponseDecoder.decodeQuestions(from: data, request: request)
    }

    func planScenarioBriefs(
        for request: TrainingRequest,
        slots: [SlotScenarioPlan],
        avoidOpenings: [String],
        avoidKeywords: [String]
    ) async -> [String] {
        guard !slots.isEmpty else { return [] }
        do {
            let prompt = PromptBuilder.scenarioOutlinePrompt(
                request,
                slots: slots,
                avoidOpenings: avoidOpenings,
                avoidKeywords: avoidKeywords
            )
            let maxTokens = min(900, max(250, slots.count * 50))
            let sampling = GenerateParameters(
                maxTokens: maxTokens,
                temperature: 0.92,
                topP: 0.92,
                repetitionPenalty: 1.15,
                repetitionContextSize: 64,
                presencePenalty: 0.45,
                presenceContextSize: 64
            )
            let data = try await ProviderDeadline.run(until: .now.advanced(by: .seconds(15))) {
                try await generateJSON(
                    system: PromptBuilder.systemInstructions,
                    user: prompt,
                    schema: RemoteAIClient.scenarioOutlineSchema,
                    maxTokens: maxTokens,
                    sampling: sampling,
                    operation: "mlx_scenario_outline"
                )
            }
            return ResilientResponseDecoder.decodeScenarioBriefs(from: data)
        } catch {
            return []
        }
    }

    func reviewScene(_ scene: String) async throws -> SceneReview {
        let data = try await generateJSON(
            system: PromptBuilder.systemInstructions,
            user: PromptBuilder.sceneReviewPrompt(scene),
            schema: Self.sceneReviewSchema,
            maxTokens: 300,
            sampling: GenerateParameters(maxTokens: 300, temperature: 0.1, topP: 0.95),
            operation: "mlx_scene_review"
        )
        return try ResilientResponseDecoder.decodeSceneReview(from: data, fallbackScene: scene)
    }

    func reviewQuestions(_ questions: [GeneratedQuestion], request: TrainingRequest) async throws -> [QuestionReview] {
        let maxTokens = min(2000, max(600, questions.count * 350))
        let data = try await generateJSON(
            system: PromptBuilder.systemInstructions,
            user: try PromptBuilder.qualityReviewPrompt(questions, request: request),
            schema: Self.qualityReviewSchema,
            maxTokens: maxTokens,
            sampling: GenerateParameters(maxTokens: maxTokens, temperature: 0.1, topP: 0.95),
            operation: "mlx_question_review"
        )
        return try ResilientResponseDecoder.decodeQuestionReviews(from: data)
    }

    func evaluateSpeech(_ question: GeneratedQuestion, transcript: String, languageCode: String,
                        explanationLanguage: ExplanationLanguage) async throws -> SemanticVerdict {
        let data = try await generateJSON(
            system: PromptBuilder.systemInstructions,
            user: try PromptBuilder.speechEvaluationPrompt(question, transcript: transcript, languageCode: languageCode,
                                                           explanationLanguage: explanationLanguage),
            schema: Self.semanticSchema,
            maxTokens: 400,
            sampling: GenerateParameters(maxTokens: 400, temperature: 0.1, topP: 0.95),
            operation: "mlx_speech_evaluation"
        )
        return try ResilientResponseDecoder.decodeSemanticVerdict(from: data)
    }

    func probe() async throws -> StructuredOutputSupport {
        let review = try await reviewScene("hotel check-in")
        guard review.isAllowed else { throw GenerationError.malformedResponse }
        return .supported
    }

    private func generateJSON(
        system: String,
        user: String,
        schema: [String: Any],
        maxTokens: Int,
        sampling: GenerateParameters,
        operation: String
    ) async throws -> Data {
        let trimmedID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { throw GenerationError.modelNotFound }
        var usage = ModelUsage(jobID: jobID, provider: ProviderKind.mlxOnDevice.rawValue, model: trimmedID, operation: operation)
        await usageSink?(usage)

        do {
            try Task.checkCancellation()
            let container = try await runtime.container(for: trimmedID) { [onProgress] value in
                onProgress?(value)
            }
            try Task.checkCancellation()
            let schemaData = try JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys])
            let schemaString = String(decoding: schemaData, as: UTF8.self)

            // Run grammar compilation + guided decoding off MainActor per MLXGuidedGeneration docs.
            let rawText: String = try await Task.detached(priority: .userInitiated) {
                do {
                    return try await container.perform { context in
                        let tokenizer = context.tokenizer
                        let grammarVocab = TokenizerVocabExtractor.extractForGrammar(from: tokenizer)
                        let grammarTokenizer = try GrammarTokenizer(
                            vocab: grammarVocab.vocab,
                            vocabType: grammarVocab.vocabType,
                            eosTokenId: Int32(tokenizer.eosTokenId ?? 0)
                        )
                        let constraint = try GrammarConstraint(
                            tokenizer: grammarTokenizer,
                            jsonSchema: schemaString,
                            fastForward: true,
                            hostTokenizer: tokenizer
                        )
                        let input = try await context.processor.prepare(
                            input: UserInput(chat: [
                                .system(system),
                                .user(user)
                            ])
                        )
                        var output = ""
                        try GuidedGenerationLoop.run(
                            input: input,
                            context: context,
                            constraint: constraint,
                            maxTokens: maxTokens,
                            vocabSize: grammarTokenizer.vocabSize,
                            logitProcessor: sampling.processor(),
                            logitSampler: sampling.sampler()
                        ) { delta in
                            if Task.isCancelled { return false }
                            output += delta
                            return true
                        }
                        return output
                    }
                } catch {
                    // Fallback to unconstrained ChatSession if a model's tokenizer is
                    // incompatible with XGrammar vocab extraction.
                    let session = ChatSession(container, instructions: system, generateParameters: sampling)
                    let fallbackPrompt = user + "\nReturn ONLY a valid JSON object matching this JSON Schema:\n" + schemaString
                    return try await session.respond(to: fallbackPrompt)
                }
            }.value

            try Task.checkCancellation()
            usage.status = "received"
            await usageSink?(usage)
            let cleaned = RemoteAIClient.stripThinkingAndFence(rawText)
            guard let data = cleaned.data(using: .utf8), !data.isEmpty else {
                throw GenerationError.malformedResponse
            }
            return data
        } catch {
            usage.status = Task.isCancelled || error is CancellationError ? "cancelled" : "failed"
            await usageSink?(usage)
            throw error
        }
    }

    private static var sceneReviewSchema: [String: Any] {
        [
            "type": "object",
            "additionalProperties": false,
            "properties": [
                "allowed": ["type": "boolean"],
                "normalized": ["type": ["string", "null"]],
                "reason": ["type": "string"]
            ],
            "required": ["allowed", "normalized", "reason"]
        ]
    }

    private static var qualityReviewSchema: [String: Any] {
        var fields: [String: Any] = ["questionID": ["type": "string"], "reason": ["type": "string"]]
        for key in ["safe", "language", "scene", "natural", "answer", "difficulty"] { fields[key] = ["type": "boolean"] }
        return [
            "type": "object",
            "additionalProperties": false,
            "properties": [
                "decisions": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "additionalProperties": false,
                        "properties": fields,
                        "required": fields.keys.sorted()
                    ]
                ]
            ],
            "required": ["decisions"]
        ]
    }

    private static var semanticSchema: [String: Any] {
        [
            "type": "object",
            "additionalProperties": false,
            "properties": [
                "result": ["type": "string", "enum": ["correct", "incorrect", "undetermined"]],
                "feedback": ["type": "string"]
            ],
            "required": ["result", "feedback"]
        ]
    }
}
#endif

/// Observable manager shared by iOS & macOS Settings, Onboarding, and Question
/// Studio to download quantized models on demand, track RAM suitability, and
/// automatically release weights under memory pressure.
@MainActor
@Observable
final class MLXModelManager {
    nonisolated static var isSupportedOnThisPlatform: Bool {
        #if canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(MLXHuggingFace) && canImport(HuggingFace) && canImport(Tokenizers)
        return true
        #else
        return false
        #endif
    }

    nonisolated static var deviceMemoryGB: Int {
        Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0).rounded())
    }

    private(set) var loadedModelID: String?
    private(set) var loadingModelID: String?
    private(set) var downloadProgress: Double = 0
    private(set) var isLoading = false
    private(set) var errorMessage: String?

    #if os(iOS)
    private var memoryWarningObserver: NSObjectProtocol?
    #endif

    #if canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(MLXHuggingFace) && canImport(HuggingFace) && canImport(Tokenizers)
    let runtime = MLXRuntimeStore()
    #endif

    init() {
        #if os(iOS)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.unload()
            }
        }
        #endif
    }

    func load(modelID: String) async throws {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw GenerationError.modelNotFound }
        #if canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(MLXHuggingFace) && canImport(HuggingFace) && canImport(Tokenizers)
        loadingModelID = trimmed
        isLoading = true
        downloadProgress = 0
        errorMessage = nil
        defer {
            isLoading = false
            loadingModelID = nil
        }
        do {
            _ = try await runtime.container(for: trimmed) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    self?.downloadProgress = max(0, min(1, fraction))
                }
            }
            loadedModelID = trimmed
            downloadProgress = 1
        } catch {
            errorMessage = error.localizedDescription
            throw error
        }
        #else
        throw GenerationError.unsupportedProvider
        #endif
    }

    func unload() async {
        #if canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(MLXHuggingFace) && canImport(HuggingFace) && canImport(Tokenizers)
        await runtime.unload()
        #endif
        loadedModelID = nil
        downloadProgress = 0
    }

    /// Removes downloaded Hugging Face model cache directories to reclaim storage.
    func clearDownloadedModels() async {
        await unload()
        let fm = FileManager.default
        let candidateRoots: [URL] = [
            fm.urls(for: .cachesDirectory, in: .userDomainMask).first?.appending(path: "huggingface", directoryHint: .isDirectory),
            fm.urls(for: .cachesDirectory, in: .userDomainMask).first?.appending(path: "models", directoryHint: .isDirectory),
            fm.urls(for: .documentDirectory, in: .userDomainMask).first?.appending(path: "huggingface", directoryHint: .isDirectory)
        ].compactMap { $0 }
        for root in candidateRoots where fm.fileExists(atPath: root.path) {
            try? fm.removeItem(at: root)
        }
    }
}
