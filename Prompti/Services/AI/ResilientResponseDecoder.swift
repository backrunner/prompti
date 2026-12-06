import Foundation

/// Defensive parser & normalizer for remote and local LLM JSON outputs.
/// Recovers benign structural quirks (missing optional arrays, type aliases,
/// letter-indexed answers, alternate cloze blank markers, single-object wrappers,
/// string booleans, `<think>` blocks, trailing commas) WITHOUT relaxing safety,
/// tourist role, target language, or citation integrity checks.
enum ResilientResponseDecoder {

    // MARK: - Question Batch

    static func decodeQuestions(from data: Data, request: TrainingRequest) throws -> [GeneratedQuestion] {
        let cleanedData = cleanJSONData(data)
        // Fast path: exact schema match.
        if let exact = try? JSONDecoder().decode(QuestionBatchPayload.self, from: cleanedData) {
            return exact.questions.compactMap { normalizePayload($0, request: request) }
        }

        // Resilient JSON object/array fallback.
        guard let root = try? JSONSerialization.jsonObject(with: cleanedData) else {
            throw GenerationError.malformedResponse
        }

        let rawItems: [[String: Any]]
        if let dict = root as? [String: Any] {
            if let list = dict["questions"] as? [[String: Any]]
                ?? dict["exercises"] as? [[String: Any]]
                ?? dict["items"] as? [[String: Any]]
                ?? dict["data"] as? [[String: Any]] {
                rawItems = list
            } else if dict["prompt"] != nil || dict["question"] != nil {
                // Single unwrapped question object (common when count == 1).
                rawItems = [dict]
            } else {
                throw GenerationError.malformedResponse
            }
        } else if let array = root as? [[String: Any]] {
            rawItems = array
        } else {
            throw GenerationError.malformedResponse
        }

        return rawItems.compactMap { parseQuestionObject($0, request: request) }
    }

    // MARK: - Quality Reviews

    static func decodeQuestionReviews(from data: Data) throws -> [QuestionReview] {
        let cleanedData = cleanJSONData(data)
        if let exact = try? JSONDecoder().decode(QuestionReviews.self, from: cleanedData) {
            return exact.decisions
        }
        guard let root = try? JSONSerialization.jsonObject(with: cleanedData) else {
            throw GenerationError.malformedResponse
        }
        let rawDecisions: [[String: Any]]
        if let dict = root as? [String: Any] {
            if let list = dict["decisions"] as? [[String: Any]]
                ?? dict["reviews"] as? [[String: Any]]
                ?? dict["results"] as? [[String: Any]] {
                rawDecisions = list
            } else if dict["questionID"] != nil || dict["question_id"] != nil {
                rawDecisions = [dict]
            } else {
                throw GenerationError.malformedResponse
            }
        } else if let array = root as? [[String: Any]] {
            rawDecisions = array
        } else {
            throw GenerationError.malformedResponse
        }

        return try rawDecisions.map { item in
            guard let idText = stringValue(item["questionID"] ?? item["question_id"] ?? item["id"]),
                  let uuid = parseUUID(idText) else {
                throw GenerationError.malformedResponse
            }
            guard let safe = boolValue(item["safe"]),
                  let language = boolValue(item["language"]),
                  let scene = boolValue(item["scene"]),
                  let natural = boolValue(item["natural"]),
                  let answer = boolValue(item["answer"]),
                  let difficulty = boolValue(item["difficulty"]) else {
                throw GenerationError.malformedResponse
            }
            let reason = stringValue(item["reason"]) ?? ""
            return QuestionReview(
                questionID: uuid,
                safe: safe,
                language: language,
                scene: scene,
                natural: natural,
                answer: answer,
                difficulty: difficulty,
                reason: reason
            )
        }
    }

    // MARK: - Scene Review & Speech Evaluation

    static func decodeSceneReview(from data: Data, fallbackScene: String) throws -> SceneReview {
        let cleanedData = cleanJSONData(data)
        if let exact = try? JSONDecoder().decode(ReviewPayload.self, from: cleanedData) {
            return SceneReview(isAllowed: exact.allowed, normalized: exact.normalized ?? fallbackScene, reason: exact.reason)
        }
        guard let dict = (try? JSONSerialization.jsonObject(with: cleanedData)) as? [String: Any],
              let allowed = boolValue(dict["allowed"]) else {
            throw GenerationError.malformedResponse
        }
        let normalized = stringValue(dict["normalized"]) ?? fallbackScene
        let reason = stringValue(dict["reason"]) ?? ""
        return SceneReview(isAllowed: allowed, normalized: normalized, reason: reason)
    }

    static func decodeSemanticVerdict(from data: Data) throws -> SemanticVerdict {
        let cleanedData = cleanJSONData(data)
        if let exact = try? JSONDecoder().decode(SemanticVerdict.self, from: cleanedData) {
            return exact
        }
        guard let dict = (try? JSONSerialization.jsonObject(with: cleanedData)) as? [String: Any],
              let rawResult = stringValue(dict["result"])?.lowercased(),
              let result = AttemptResult(rawValue: rawResult),
              let feedback = stringValue(dict["feedback"]) else {
            throw GenerationError.malformedResponse
        }
        return SemanticVerdict(result: result, feedback: feedback)
    }

    // MARK: - Normalization Core

    private static func normalizePayload(_ payload: QuestionPayload, request: TrainingRequest) -> GeneratedQuestion? {
        guard let kind = parseKind(payload.type, fallbackKinds: request.kinds) else { return nil }
        return finalizeQuestion(
            kind: kind,
            prompt: payload.prompt,
            rawOptions: payload.options,
            correctAnswer: payload.correctAnswer,
            translation: payload.translation,
            explanation: payload.explanation,
            sampleAnswer: payload.sampleAnswer,
            sceneID: payload.sceneID,
            cloze: payload.cloze,
            rubric: payload.rubric,
            sourceFactIDs: payload.sourceFactIDs ?? [],
            request: request
        )
    }

    private static func parseQuestionObject(_ dict: [String: Any], request: TrainingRequest) -> GeneratedQuestion? {
        let rawType = stringValue(dict["type"] ?? dict["kind"]) ?? ""
        guard let kind = parseKind(rawType, fallbackKinds: request.kinds) else { return nil }
        guard let prompt = stringValue(dict["prompt"] ?? dict["question"]),
              let translation = stringValue(dict["translation"] ?? dict["context"] ?? dict["contextNote"]),
              let explanation = stringValue(dict["explanation"] ?? dict["note"]) else {
            return nil
        }

        let correctAnswer = stringValue(dict["correctAnswer"] ?? dict["correct_answer"] ?? dict["answer"]) ?? ""
        let sampleAnswer = stringValue(dict["sampleAnswer"] ?? dict["sample_answer"])
        let rawOptions = extractStringList(dict["options"] ?? dict["choices"])
        let rawSceneID = stringValue(dict["sceneID"] ?? dict["scene_id"] ?? dict["scene"])
        let sourceFactIDs = extractStringList(dict["sourceFactIDs"] ?? dict["source_fact_ids"])

        let cloze = parseCloze(dict["cloze"])
        let rubric = parseRubric(dict["rubric"])

        return finalizeQuestion(
            kind: kind,
            prompt: prompt,
            rawOptions: rawOptions,
            correctAnswer: correctAnswer,
            translation: translation,
            explanation: explanation,
            sampleAnswer: sampleAnswer,
            sceneID: rawSceneID,
            cloze: cloze,
            rubric: rubric,
            sourceFactIDs: sourceFactIDs,
            request: request
        )
    }

    private static func finalizeQuestion(
        kind: QuestionKind,
        prompt rawPrompt: String,
        rawOptions: [String],
        correctAnswer rawAnswer: String,
        translation rawTranslation: String,
        explanation rawExplanation: String,
        sampleAnswer rawSample: String?,
        sceneID rawSceneID: String?,
        cloze rawCloze: ClozeContent?,
        rubric rawRubric: SpeechRubric?,
        sourceFactIDs: [String],
        request: TrainingRequest
    ) -> GeneratedQuestion? {
        var prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var correctAnswer = rawAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
        let translation = rawTranslation.trimmingCharacters(in: .whitespacesAndNewlines)
        let explanation = rawExplanation.trimmingCharacters(in: .whitespacesAndNewlines)
        var sampleAnswer = rawSample?.trimmingCharacters(in: .whitespacesAndNewlines)
        if sampleAnswer?.isEmpty == true { sampleAnswer = nil }

        // Resolve sceneID by exact ID, case-insensitive ID, or scene title within request.scenes.
        let resolvedSceneID = resolveSceneID(rawSceneID, in: request.scenes)

        switch kind {
        case .multipleChoice:
            let options = deduplicateOptions(rawOptions, keeping: correctAnswer)
            let resolvedAnswer = resolveAnswer(correctAnswer, against: options)
            return GeneratedQuestion(
                kind: .multipleChoice,
                prompt: prompt,
                options: options.map { QuestionOption(text: $0) },
                correctAnswer: resolvedAnswer,
                translation: translation,
                explanation: explanation,
                sampleAnswer: nil,
                sceneID: resolvedSceneID,
                cloze: nil,
                rubric: nil,
                sourceFactIDs: sourceFactIDs
            )

        case .cloze:
            prompt = normalizeBlankMarkers(prompt)
            var cloze = rawCloze.map(normalizeCloze)
            if cloze == nil {
                // Recover single-blank cloze where remote model put choices in top-level `options`.
                let parts = prompt.components(separatedBy: "___")
                let opts = deduplicateOptions(rawOptions, keeping: correctAnswer)
                if parts.count == 2, (3...5).contains(opts.count) {
                    let resolvedBlankAnswer = resolveAnswer(correctAnswer, against: opts)
                    if opts.contains(resolvedBlankAnswer) {
                        cloze = ClozeContent(
                            segments: parts,
                            blanks: [ClozeBlank(id: "blank_1", options: opts, correctAnswer: resolvedBlankAnswer)]
                        )
                    }
                }
            }
            if let validCloze = cloze,
               (1...3).contains(validCloze.blanks.count),
               validCloze.segments.count == validCloze.blanks.count + 1 {
                // Synchronize prompt and answer when the model used alternate spacing or left answer blank.
                if prompt.isEmpty || compactText(prompt.replacingOccurrences(of: "___", with: "")) == compactText(validCloze.segments.joined()) {
                    prompt = validCloze.prompt
                }
                let singleBlankMatches = validCloze.blanks.count == 1 && (
                    compactText(correctAnswer) == compactText(validCloze.blanks[0].correctAnswer) ||
                    resolveAnswer(correctAnswer, against: validCloze.blanks[0].options) == validCloze.blanks[0].correctAnswer
                )
                let joinedBlanksMatch = compactText(correctAnswer) == compactText(validCloze.blanks.map(\.correctAnswer).joined())
                if correctAnswer.isEmpty
                    || compactText(correctAnswer) == compactText(validCloze.answer)
                    || singleBlankMatches
                    || joinedBlanksMatch {
                    correctAnswer = validCloze.answer
                }
                return GeneratedQuestion(
                    kind: .cloze,
                    prompt: prompt,
                    options: [],
                    correctAnswer: correctAnswer,
                    translation: translation,
                    explanation: explanation,
                    sampleAnswer: nil,
                    sceneID: resolvedSceneID,
                    cloze: validCloze,
                    rubric: nil,
                    sourceFactIDs: sourceFactIDs
                )
            }
            return GeneratedQuestion(
                kind: .cloze,
                prompt: prompt,
                options: rawOptions.map { QuestionOption(text: $0.trimmingCharacters(in: .whitespacesAndNewlines)) },
                correctAnswer: correctAnswer,
                translation: translation,
                explanation: explanation,
                sampleAnswer: nil,
                sceneID: resolvedSceneID,
                cloze: cloze,
                rubric: nil,
                sourceFactIDs: sourceFactIDs
            )

        case .spoken:
            if correctAnswer.isEmpty, let sample = sampleAnswer { correctAnswer = sample }
            if sampleAnswer == nil, !correctAnswer.isEmpty { sampleAnswer = correctAnswer }
            let resolvedRubric: SpeechRubric?
            if let rawRubric, !rawRubric.intent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolvedRubric = SpeechRubric(
                    intent: rawRubric.intent.trimmingCharacters(in: .whitespacesAndNewlines),
                    requiredDetails: rawRubric.requiredDetails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.prefix(8).map { $0 },
                    acceptableVariations: rawRubric.acceptableVariations.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.prefix(5).map { $0 }
                )
            } else if !translation.isEmpty && !correctAnswer.isEmpty {
                // Safe deterministic fallback rubric if remote model omitted the rubric object.
                resolvedRubric = SpeechRubric(
                    intent: String(translation.prefix(240)),
                    requiredDetails: [],
                    acceptableVariations: []
                )
            } else {
                resolvedRubric = rawRubric
            }
            return GeneratedQuestion(
                kind: .spoken,
                prompt: prompt,
                options: [],
                correctAnswer: correctAnswer,
                translation: translation,
                explanation: explanation,
                sampleAnswer: sampleAnswer,
                sceneID: resolvedSceneID,
                cloze: nil,
                rubric: resolvedRubric,
                sourceFactIDs: sourceFactIDs
            )
        }
    }

    // MARK: - Helpers

    private static func cleanJSONData(_ data: Data) -> Data {
        guard let text = String(data: data, encoding: .utf8) else { return data }
        var cleaned = RemoteAIClient.stripThinkingAndFence(text)
        // Remove illegal trailing commas before } or ] produced by some models.
        cleaned = cleaned.replacingOccurrences(of: #",\s*([}\]])"#, with: "$1", options: .regularExpression)
        return Data(cleaned.utf8)
    }

    private static func parseKind(_ raw: String, fallbackKinds: Set<QuestionKind>) -> QuestionKind? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = QuestionKind(rawValue: trimmed) { return exact }
        let normalized = trimmed.lowercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
        switch normalized {
        case "multiplechoice", "multiple_choice", "mcq", "choice", "qa", "quick_qa":
            return .multipleChoice
        case "cloze", "fill_in_the_blank", "fill_blank", "fill_the_gap", "gap", "blank":
            return .cloze
        case "spoken", "speak", "speaking", "speech", "oral":
            return .spoken
        default:
            return trimmed.isEmpty && fallbackKinds.count == 1 ? fallbackKinds.first : nil
        }
    }

    private static func resolveSceneID(_ raw: String?, in scenes: [TravelScene]) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return scenes.count == 1 ? scenes[0].id : nil
        }
        if let exact = scenes.first(where: { $0.id == raw }) { return exact.id }
        let lowered = raw.lowercased()
        if let ciID = scenes.first(where: { $0.id.lowercased() == lowered }) { return ciID.id }
        if let titleMatch = scenes.first(where: { $0.title.lowercased() == lowered }) { return titleMatch.id }
        // Preserve unknown sceneID verbatim if multiple scenes were supplied so strict validation catches truly wrong scenes.
        return raw
    }

    private static func normalizeCloze(_ cloze: ClozeContent) -> ClozeContent {
        let segments = cloze.segments.map { $0.replacingOccurrences(of: "___", with: "") }
        let blanks = cloze.blanks.enumerated().map { index, blank in
            let id = blank.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let opts = deduplicateOptions(blank.options, keeping: blank.correctAnswer)
            let answer = resolveAnswer(blank.correctAnswer, against: opts)
            return ClozeBlank(id: id.isEmpty ? "blank_\(index + 1)" : id, options: opts, correctAnswer: answer)
        }
        return ClozeContent(segments: segments, blanks: blanks)
    }

    private static func normalizeBlankMarkers(_ text: String) -> String {
        var result = text
        // Collapse 2+ underscores (e.g. __, ____, _____) to exact `___`.
        result = result.replacingOccurrences(of: #"_{2,}"#, with: "___", options: .regularExpression)
        // Replace bracketed blank tokens like `[blank]`, `[___]`, `(___)`.
        result = result.replacingOccurrences(of: #"[\[\(]\s*(?:blank|gap|___)\s*[\]\)]"#, with: "___", options: [.regularExpression, .caseInsensitive])
        return result
    }

    private static func deduplicateOptions(_ rawOptions: [String], keeping answer: String) -> [String] {
        let trimmedAnswer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<String>()
        var result: [String] = []
        for raw in rawOptions {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = compactText(trimmed)
            if seen.insert(key).inserted {
                result.append(trimmed)
            } else if trimmed == trimmedAnswer, let existingIdx = result.firstIndex(where: { compactText($0) == key }) {
                result[existingIdx] = trimmed
            }
        }
        // Cap cleanly to 4–5 options without dropping the answer.
        if result.count > 5 {
            var kept = Array(result.prefix(5))
            if !kept.contains(trimmedAnswer), let found = result.first(where: { $0 == trimmedAnswer }) {
                kept[kept.count - 1] = found
            }
            return kept
        }
        return result
    }

    private static func resolveAnswer(_ rawAnswer: String, against options: [String]) -> String {
        let trimmed = rawAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !options.isEmpty else { return trimmed }
        if options.contains(trimmed) { return trimmed }

        // Match case/punctuation/width variant against an existing option.
        let targetKey = compactText(trimmed)
        if !targetKey.isEmpty, let match = options.first(where: { compactText($0) == targetKey }) {
            return match
        }

        // Handle letter/number index answers ("A", "B", "C", "D", "1", "2", "3", "4").
        let upper = trimmed.uppercased().trimmingCharacters(in: CharacterSet(charactersIn: ".)]: "))
        let letterMap: [String: Int] = ["A": 0, "B": 1, "C": 2, "D": 3, "E": 4, "1": 0, "2": 1, "3": 2, "4": 3, "5": 4]
        if let idx = letterMap[upper], idx < options.count {
            return options[idx]
        }
        return trimmed
    }

    private static func parseCloze(_ value: Any?) -> ClozeContent? {
        guard let dict = value as? [String: Any],
              let segments = dict["segments"] as? [String],
              let rawBlanks = dict["blanks"] as? [[String: Any]] else { return nil }
        let blanks: [ClozeBlank] = rawBlanks.enumerated().compactMap { index, item in
            let id = stringValue(item["id"]) ?? "blank_\(index + 1)"
            let opts = extractStringList(item["options"] ?? item["choices"])
            guard let ans = stringValue(item["correctAnswer"] ?? item["correct_answer"] ?? item["answer"]) else { return nil }
            return ClozeBlank(id: id, options: opts, correctAnswer: ans)
        }
        return ClozeContent(segments: segments, blanks: blanks)
    }

    private static func parseRubric(_ value: Any?) -> SpeechRubric? {
        guard let dict = value as? [String: Any],
              let intent = stringValue(dict["intent"]) else { return nil }
        let details = extractStringList(dict["requiredDetails"] ?? dict["required_details"])
        let variations = extractStringList(dict["acceptableVariations"] ?? dict["acceptable_variations"])
        return SpeechRubric(intent: intent, requiredDetails: details, acceptableVariations: variations)
    }

    private static func extractStringList(_ value: Any?) -> [String] {
        if let strings = value as? [String] { return strings }
        if let objects = value as? [[String: Any]] {
            return objects.compactMap { stringValue($0["text"] ?? $0["option"] ?? $0["value"] ?? $0["label"]) }
        }
        return []
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let str = value as? String { return str }
        if let num = value as? NSNumber { return num.stringValue }
        return nil
    }

    private static func boolValue(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let str = value as? String {
            switch str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "yes", "1": return true
            case "false", "no", "0": return false
            default: return nil
            }
        }
        return nil
    }

    private static func parseUUID(_ raw: String) -> UUID? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = UUID(uuidString: trimmed) { return exact }
        // Handle 32-char unhyphenated hex UUIDs.
        let hex = trimmed.replacingOccurrences(of: "-", with: "")
        guard hex.count == 32 else { return nil }
        let chars = Array(hex)
        let dashed = "\(String(chars[0..<8]))-\(String(chars[8..<12]))-\(String(chars[12..<16]))-\(String(chars[16..<20]))-\(String(chars[20..<32]))"
        return UUID(uuidString: dashed)
    }

    /// Decodes Stage-1 scenario outline briefs resiliently and filters out unsafe,
    /// empty, or oversized entries. Never throws so outline failures gracefully fall back.
    static func decodeScenarioBriefs(from data: Data) -> [String] {
        let cleaned = cleanJSONData(data)
        guard let object = try? JSONSerialization.jsonObject(with: cleaned) else { return [] }
        let rawList: [String]
        if let dict = object as? [String: Any] {
            rawList = extractStringList(dict["briefs"] ?? dict["scenarios"] ?? dict["items"] ?? dict["outlines"])
        } else {
            rawList = extractStringList(object)
        }
        var seen = Set<String>()
        return rawList.compactMap { raw in
            let cleanedLine = raw
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedLine.isEmpty,
                  cleanedLine.count <= 180,
                  ContentSafety.isLocallySafe(cleanedLine),
                  seen.insert(compactText(cleanedLine)).inserted else { return nil }
            return cleanedLine
        }
    }

    private static func compactText(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber }
    }
}
