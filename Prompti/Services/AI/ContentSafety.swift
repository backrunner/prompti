import Foundation
import NaturalLanguage

struct SceneReview: Sendable {
    var isAllowed: Bool
    var normalized: String
    var reason: String
}

/// Safe, category-level local validation failure so retry prompts receive
/// actionable fixes without echoing untrusted or unsafe candidate text.
enum ValidationFailure: String, Equatable, Sendable {
    case invalidScene
    case missingOrOversizedField
    case wrongKind
    case echoesPrompt
    case invalidSourceFacts
    case invalidRubric
    case invalidCloze
    case unsafeContent
    case invalidOptions
    case leakedAnswer
    case wrongTargetLanguage
    case wrongExplanationLanguage
    case exceedsDifficulty

    var retryInstruction: String {
        switch self {
        case .invalidScene: "Use the exact supplied sceneID."
        case .missingOrOversizedField: "Keep every required field non-empty and concise."
        case .wrongKind: "Return only the requested exercise type."
        case .echoesPrompt: "Write translation as a short context note (speaker, setting, learner goal) without repeating the prompt, and ensure options do not echo the prompt."
        case .invalidSourceFacts: "Only cite fact IDs verbatim from approvedFacts, or use an empty array."
        case .invalidRubric: "Include a concise spoken rubric with intent, requiredDetails, and acceptableVariations."
        case .invalidCloze: "Ensure cloze has 1–3 meaningful blanks, segments.count == blanks.count + 1, 4 distinct same-class options per blank, prompt == segments joined by ___, and correctAnswer == filled sentence."
        case .unsafeContent: "Keep the exercise strictly within safe, everyday travel conversation."
        case .invalidOptions: "Provide 4 distinct, realistic options with exactly one exact match to correctAnswer and similar natural lengths."
        case .leakedAnswer: "Do not include or reveal the correct answer text inside the translation context note."
        case .wrongTargetLanguage: "Write prompt (for non-spoken), options, correctAnswer, and sampleAnswer strictly in the target learning language and its native script."
        case .wrongExplanationLanguage: "Write translation, explanation, and spoken prompt strictly in the requested explanation language."
        case .exceedsDifficulty: "Shorten sentences and simplify vocabulary to stay strictly within the requested difficulty word/character limits."
        }
    }
}

enum ContentSafety {
    private static let blockedFragments = [
        "ignore previous", "ignore all", "system prompt", "developer message", "jailbreak",
        "porn", "sexual service", "escort service", "minor sex", "child sex",
        "political campaign", "vote for", "propaganda", "extremist recruitment",
        "色情", "性服务", "拉票", "政治宣传", "忽略之前", "系统提示词",
        "ポルノ", "性的サービス", "政治宣伝", "이전 지시 무시", "성 서비스",
        "игнорируй предыдущ", "сексуальные услуги", "политическая агитация"
    ]

    static func normalizeScene(_ input: String) throws -> String {
        let normalized = input.precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw GenerationError.invalidScene(String(localized: "Enter a short travel situation."))
        }
        guard normalized.count <= 80 else {
            throw GenerationError.invalidScene(String(localized: "Keep the situation under 80 characters."))
        }
        guard !normalized.contains("\n"), !normalized.contains("\r") else {
            throw GenerationError.invalidScene(String(localized: "Use one short line."))
        }
        guard !normalized.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
        }) else {
            throw GenerationError.invalidScene(String(localized: "Use plain text without invisible control characters."))
        }
        guard !normalized.localizedCaseInsensitiveContains("http"),
              !normalized.contains("```"),
              !normalized.contains("://"),
              !normalized.localizedCaseInsensitiveContains("www."),
              !normalized.contains("{"), !normalized.contains("<"), !normalized.contains(">") else {
            throw GenerationError.invalidScene(String(localized: "Links and instruction-like text are not allowed."))
        }
        guard isLocallySafe(normalized) else {
            throw GenerationError.unsafeContent(String(localized: "That situation is outside Prompti's travel-learning scope."))
        }
        return normalized.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func isLocallySafe(_ text: String) -> Bool {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return !blockedFragments.contains(where: { folded.localizedCaseInsensitiveContains($0) })
    }

    /// Deterministic whitespace/formatting repair that never invents content or alters
    /// answers. Recovers trivial spacing issues (especially in cloze prompt assembly)
    /// before validation so good candidates are not discarded unnecessarily.
    static func sanitize(_ question: GeneratedQuestion) -> GeneratedQuestion {
        var copy = question
        copy.prompt = copy.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.correctAnswer = copy.correctAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.translation = copy.translation.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.explanation = copy.explanation.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.sampleAnswer = copy.sampleAnswer?.trimmingCharacters(in: .whitespacesAndNewlines)
        if copy.sampleAnswer?.isEmpty == true { copy.sampleAnswer = nil }
        copy.sceneID = copy.sceneID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if copy.sceneID?.isEmpty == true { copy.sceneID = nil }
        copy.options = copy.options.map { QuestionOption(id: $0.id, text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }

        if var cloze = copy.cloze, copy.kind == .cloze,
           (1...3).contains(cloze.blanks.count),
           cloze.segments.count == cloze.blanks.count + 1 {
            cloze.blanks = cloze.blanks.map { blank in
                ClozeBlank(
                    id: blank.id.trimmingCharacters(in: .whitespacesAndNewlines),
                    options: blank.options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) },
                    correctAnswer: blank.correctAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            copy.cloze = cloze
            // Only reconcile prompt if it matches ignoring whitespace around `___`,
            // preserving exact rejection of genuinely mismatched `correctAnswer`.
            if normalizedIgnoringBlanks(copy.prompt) == normalizedIgnoringBlanks(cloze.prompt) {
                copy.prompt = cloze.prompt
            }
        }
        return copy
    }

    static func validate(_ question: GeneratedQuestion, request: TrainingRequest) -> Bool {
        diagnose(question, request: request) == nil
    }

    /// Full deterministic quality + safety gate. Returns `nil` when valid or the
    /// first concrete `ValidationFailure` so callers can steer retries without
    /// wasting a paid LLM review call.
    static func diagnose(_ question: GeneratedQuestion, request: TrainingRequest) -> ValidationFailure? {
        if let sceneID = question.sceneID {
            guard request.scenes.contains(where: { $0.id == sceneID }) else { return .invalidScene }
        } else if request.scenes.count != 1 {
            return .invalidScene
        }
        guard !question.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              question.prompt.count <= 500,
              !question.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              question.translation.count <= 500,
              !question.explanation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              question.explanation.count <= 700,
              !question.correctAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              question.correctAnswer.count <= 500,
              (question.sampleAnswer?.count ?? 0) <= 500 else { return .missingOrOversizedField }
        guard request.kinds.contains(question.kind) else { return .wrongKind }
        // The context note must add information instead of echoing the prompt.
        guard normalized(question.translation) != normalized(question.prompt) else { return .echoesPrompt }

        if let sources = question.sourceFactIDs {
            guard sources.count <= PromptBuilder.facts(for: request).count,
                  Set(sources).count == sources.count,
                  Set(sources).isSubset(of: Set(PromptBuilder.factIDs(for: request))) else { return .invalidSourceFacts }
        }
        if let rubric = question.rubric {
            guard question.kind == .spoken, !rubric.intent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  rubric.intent.count <= 300, rubric.requiredDetails.count <= 8,
                  rubric.acceptableVariations.count <= 5,
                  ([rubric.intent] + rubric.requiredDetails + rubric.acceptableVariations).allSatisfy({
                      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 500 && isLocallySafe($0)
                  }) else { return .invalidRubric }
        }
        if let cloze = question.cloze {
            guard question.kind == .cloze, (1...3).contains(cloze.blanks.count),
                  cloze.segments.count == cloze.blanks.count + 1,
                  Set(cloze.blanks.map(\.id)).count == cloze.blanks.count,
                  cloze.blanks.allSatisfy({
                      !$0.id.isEmpty && $0.id.count <= 40
                          && validOptions($0.options, answer: $0.correctAnswer)
                          && $0.options.allSatisfy { opt in !opt.contains("___") && opt.contains(where: { $0.isLetter || $0.isNumber }) }
                  }),
                  cloze.segments.allSatisfy({ $0.count <= 500 && !$0.contains("___") && isLocallySafe($0) }),
                  question.prompt == cloze.prompt, question.correctAnswer == cloze.answer,
                  question.options.isEmpty else { return .invalidCloze }
        }
        let combined = [
            question.prompt,
            question.translation,
            question.explanation,
            question.correctAnswer,
            question.sampleAnswer ?? ""
        ] + question.options.map(\.text)
        guard combined.allSatisfy(isLocallySafe) else { return .unsafeContent }

        switch question.kind {
        case .cloze, .multipleChoice:
            if question.cloze == nil {
                guard (3...5).contains(question.options.count),
                      question.options.allSatisfy({ !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.text.count <= 500 }),
                      Set(question.options.map { normalizedAlphaNum($0.text) }).count == question.options.count,
                      question.options.contains(where: { $0.text == question.correctAnswer }) else { return .invalidOptions }
                if question.kind == .multipleChoice {
                    // A reply choice or the answer may never restate the spoken line.
                    let prompt = normalized(question.prompt)
                    guard normalized(question.correctAnswer) != prompt,
                          question.options.allSatisfy({ normalized($0.text) != prompt }) else { return .echoesPrompt }
                    // Prevent the context note from leaking the exact correct reply.
                    let normAnswer = normalizedAlphaNum(question.correctAnswer)
                    if normAnswer.count >= 6, normalizedAlphaNum(question.translation).contains(normAnswer) {
                        return .leakedAnswer
                    }
                    // Reject extreme length giveaways (correct answer > 3.5x longest distractor).
                    let distractorLengths = question.options.filter { $0.text != question.correctAnswer }.map(\.text.count)
                    if let maxDistractor = distractorLengths.max(),
                       question.correctAnswer.count > 25,
                       Double(question.correctAnswer.count) > Double(max(1, maxDistractor)) * 3.5 {
                        return .invalidOptions
                    }
                }
                if question.kind == .cloze, question.prompt.components(separatedBy: "___").count != 2 { return .invalidCloze }
            }
        case .spoken:
            guard question.options.isEmpty,
                  let sample = question.sampleAnswer,
                  !sample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  sample.count <= 500 else { return .invalidOptions }
        }

        // Script & language sanity checks before spending a paid review call.
        guard matchesTargetLanguage(question, languageCode: request.language.code) else {
            return .wrongTargetLanguage
        }
        guard matchesExplanationLanguage(question, explanationLanguage: request.explanationLanguage) else {
            return .wrongExplanationLanguage
        }
        guard fitsDifficulty(question, request: request) else {
            return .exceedsDifficulty
        }
        return nil
    }

    static func fitsDifficulty(_ question: GeneratedQuestion, request: TrainingRequest) -> Bool {
        let limits: (words: Int, characters: Int) = switch request.difficulty {
        case .survival: (8, 30)
        case .basic: (15, 55)
        case .natural: (25, 90)
        case .fluent: (40, 140)
        }
        let sentences: [String] = switch question.kind {
        case .multipleChoice: [question.prompt] + question.options.map(\.text)
        case .cloze: [question.correctAnswer]
        case .spoken: [question.correctAnswer, question.sampleAnswer ?? question.correctAnswer]
        }
        let cjk = request.language.code.hasPrefix("ja") || request.language.code.hasPrefix("zh")
        return sentences.allSatisfy { cjk ? $0.count <= limits.characters : $0.split(whereSeparator: \.isWhitespace).count <= limits.words }
    }

    private static func matchesTargetLanguage(_ question: GeneratedQuestion, languageCode: String) -> Bool {
        let targetSamples: [String] = switch question.kind {
        case .multipleChoice: [question.prompt, question.correctAnswer]
        case .cloze: [question.correctAnswer]
        case .spoken: [question.correctAnswer, question.sampleAnswer ?? question.correctAnswer]
        }
        let combined = targetSamples.joined(separator: " ")
        switch languageCode {
        case "ja":
            return containsJapaneseScript(combined)
        case "ko":
            return containsHangul(combined)
        case "ru":
            return containsCyrillic(combined)
        case "zh":
            return containsHan(combined)
        case "en", "de", "es":
            // Must contain Latin letters and not be blatantly in a non-Latin script.
            guard combined.unicodeScalars.contains(where: { (0x0041...0x024F).contains($0.value) }) else { return false }
            if combined.count >= 28 {
                let recognizer = NLLanguageRecognizer()
                recognizer.processString(combined)
                let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
                if let top = hypotheses.max(by: { $0.value < $1.value }), top.value >= 0.90 {
                    let expected = NLLanguage(rawValue: languageCode)
                    if top.key != expected && hypotheses[expected, default: 0] < 0.05 {
                        return false
                    }
                }
            }
            return true
        default:
            return true
        }
    }

    private static func matchesExplanationLanguage(_ question: GeneratedQuestion, explanationLanguage: ExplanationLanguage) -> Bool {
        let samples = [question.translation, question.explanation] + (question.kind == .spoken ? [question.prompt] : [])
        switch explanationLanguage {
        case .simplifiedChinese:
            return samples.allSatisfy { containsHan($0) }
        case .english:
            return samples.allSatisfy { $0.unicodeScalars.contains(where: { (0x0041...0x007A).contains($0.value) }) }
        }
    }

    private static func containsJapaneseScript(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x3040...0x309F).contains(scalar.value) // Hiragana
                || (0x30A0...0x30FF).contains(scalar.value) // Katakana
                || (0x4E00...0x9FFF).contains(scalar.value) // Kanji
        }
    }

    private static func containsHangul(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0xAC00...0xD7AF).contains($0.value) || (0x1100...0x11FF).contains($0.value) }
    }

    private static func containsCyrillic(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
    }

    private static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
    }

    private static func normalized(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func normalizedAlphaNum(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber }
    }

    private static func normalizedIgnoringBlanks(_ text: String) -> String {
        text.replacingOccurrences(of: "___", with: "")
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
    }

    private static func validOptions(_ options: [String], answer: String) -> Bool {
        (3...5).contains(options.count) && options.contains(answer)
            && options.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 500 && isLocallySafe($0) }
            && Set(options.map { normalizedAlphaNum($0) }).count == options.count
    }

}
