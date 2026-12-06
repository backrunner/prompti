import CryptoKit
import Foundation
import NaturalLanguage

enum ContentFingerprint {
    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

enum DuplicateRejectionReason: Equatable, Sendable {
    case exactDuplicate
    case nearDuplicate
    case semanticParaphrase
    case templateClone
    case overusedOpening(String)

    var retryGuidance: String {
        switch self {
        case .exactDuplicate, .nearDuplicate:
            return "The previous candidate repeated an existing prompt or utterance. Write a fresh situation and phrasing with different core vocabulary."
        case .semanticParaphrase:
            return "The previous candidate paraphrased an existing question with the same communicative meaning. Shift to a different interaction twist and object."
        case .templateClone:
            return "The previous candidate reused an existing sentence frame with only a swapped noun. Use a completely different sentence structure and conversational turn."
        case .overusedOpening(let opener):
            return "Too many exercises in this set already start with \"\(opener)\". Open with a completely different syntactic pattern or let staff speak first."
        }
    }
}

/// Rebuilt from saved questions, so relaunch, changed explanations and older
/// content hashes cannot reintroduce an exercise. Combines exact normalized
/// matching, short-text character n-grams, word-token overlap, syntactic
/// template-clone detection, session opening quotas, and on-device `NLEmbedding`
/// semantic similarity while preserving distinct practical numeric tasks
/// (e.g., platform 12 vs platform 13).
struct QuestionDuplicateIndex: Sendable {
    private struct Entry: Sendable {
        let kind: QuestionKind
        let rawPrompt: String
        let prompt: String
        let answer: String
        let numbers: String
        let promptGrams: Set<String>
        let answerGrams: Set<String>
        let promptTokens: Set<String>
        let answerTokens: Set<String>
        let orderedPromptTokens: [String]
        let opening: (normalized: String, display: String)?
        let embedding: [Double]?
    }
    private static let maxRecentEntries = 500
    private var prompts: Set<String> = []
    private var utterances: Set<String> = []
    private var recent: [Entry] = []
    private var sessionOpeningCounts: [String: Int] = [:]
    private let languageCode: String?
    private let maxSameOpeningPerSession: Int?

    init(questions: [GeneratedQuestion] = [], languageCode: String? = nil, maxSameOpeningPerSession: Int? = nil) {
        self.languageCode = languageCode
        self.maxSameOpeningPerSession = maxSameOpeningPerSession
        prompts = Set(questions.map { Self.normalize($0.prompt) })
        utterances = Set(questions.filter { $0.kind != .multipleChoice }.map { Self.normalize($0.correctAnswer) })
        recent = questions.suffix(Self.maxRecentEntries).map { Self.makeEntry($0, languageCode: languageCode) }
    }

    mutating func insert(_ question: GeneratedQuestion) -> Bool {
        checkAndInsert(question) == nil
    }

    mutating func checkAndInsert(_ question: GeneratedQuestion) -> DuplicateRejectionReason? {
        let candidate = Self.makeEntry(question, languageCode: languageCode)
        guard !prompts.contains(candidate.prompt),
              question.kind == .multipleChoice || !utterances.contains(candidate.answer) else {
            return .exactDuplicate
        }

        for existing in recent {
            if let reason = Self.nearDuplicateReason(candidate, existing) {
                return reason
            }
        }

        // Enforce a per-session cap on stock openings for non-numeric prompts so
        // a single set never opens 5 times in a row with "Excuse me..." / "请问...".
        if let cap = maxSameOpeningPerSession,
           candidate.numbers == "|",
           let opening = candidate.opening,
           opening.normalized.count >= 3,
           sessionOpeningCounts[opening.normalized, default: 0] >= cap {
            return .overusedOpening(opening.display)
        }

        prompts.insert(candidate.prompt)
        if question.kind != .multipleChoice { utterances.insert(candidate.answer) }
        if candidate.numbers == "|", let opening = candidate.opening, opening.normalized.count >= 3 {
            sessionOpeningCounts[opening.normalized, default: 0] += 1
        }
        recent.append(candidate)
        if recent.count > Self.maxRecentEntries { recent.removeFirst() }
        return nil
    }

    private static func makeEntry(_ question: GeneratedQuestion, languageCode: String?) -> Entry {
        let prompt = normalize(question.prompt)
        let answer = normalize(question.correctAnswer)
        let embedding = sentenceVector(for: question.kind == .spoken ? question.correctAnswer : question.prompt, languageCode: languageCode)
        let ordered = orderedWordTokens(question.prompt)
        let openingSource = question.kind == .spoken ? question.correctAnswer : question.prompt
        return Entry(
            kind: question.kind,
            rawPrompt: question.prompt,
            prompt: prompt,
            answer: answer,
            numbers: prompt.filter(\.isNumber) + "|" + answer.filter(\.isNumber),
            promptGrams: ngrams(prompt),
            answerGrams: ngrams(answer),
            promptTokens: Set(ordered),
            answerTokens: wordTokens(question.correctAnswer),
            orderedPromptTokens: ordered,
            opening: DiversityPlanner.extractOpening(from: openingSource),
            embedding: embedding
        )
    }

    private static func nearDuplicateReason(_ lhs: Entry, _ rhs: Entry) -> DuplicateRejectionReason? {
        // Distinct numeric tasks (e.g., platform 12 vs platform 13) stay allowed.
        guard lhs.numbers == rhs.numbers else { return nil }

        let promptCharSim = jaccard(lhs.promptGrams, rhs.promptGrams)
        let answerCharSim = jaccard(lhs.answerGrams, rhs.answerGrams)
        let promptWordSim = jaccard(lhs.promptTokens, rhs.promptTokens)
        let answerWordSim = jaccard(lhs.answerTokens, rhs.answerTokens)

        let promptSim = max(promptCharSim, promptWordSim)
        let answerSim = max(answerCharSim, answerWordSim)

        // Works for short CJK/Korean/A1 prompts too (minimum 5 normalized chars).
        if min(lhs.prompt.count, rhs.prompt.count) >= 5 {
            // Very close prompt rewording.
            if promptSim >= 0.78 { return .nearDuplicate }
            // Moderately close prompt + close answer (e.g. changing polite ending or minor word).
            if promptSim >= 0.55 && answerSim >= 0.72 && min(lhs.answer.count, rhs.answer.count) >= 4 {
                return .nearDuplicate
            }
        }

        // For cloze/spoken, repeating essentially the same target utterance is a duplicate
        // even when the prompt instruction or blank position changed.
        if lhs.kind != .multipleChoice && rhs.kind != .multipleChoice && min(lhs.answer.count, rhs.answer.count) >= 6 {
            if answerSim >= 0.78 { return .nearDuplicate }
        }

        // Syntactic template clones (same sentence frame with only a single noun/item swapped).
        if isTemplateClone(lhs, rhs, promptWordSim: promptWordSim, promptCharSim: promptCharSim) {
            return .templateClone
        }

        // On-device sentence embedding semantic paraphrase check when OS model is present.
        if let v1 = lhs.embedding, let v2 = rhs.embedding,
           min(lhs.prompt.count, rhs.prompt.count) >= 10,
           cosineSimilarity(v1, v2) >= 0.86,
           max(promptSim, answerSim) >= 0.35 {
            return .semanticParaphrase
        }
        return nil
    }

    private static func isTemplateClone(
        _ lhs: Entry,
        _ rhs: Entry,
        promptWordSim: Double,
        promptCharSim: Double
    ) -> Bool {
        // Spaced scripts: identical 3-4 word opening frame + high structural overlap.
        if lhs.orderedPromptTokens.count >= 4 && rhs.orderedPromptTokens.count >= 4 {
            let lenDiff = abs(lhs.orderedPromptTokens.count - rhs.orderedPromptTokens.count)
            let sharedPrefix = zip(lhs.orderedPromptTokens, rhs.orderedPromptTokens)
                .prefix(while: { $0 == $1 }).count
            if sharedPrefix >= 4 && promptWordSim >= 0.45 && lenDiff <= 2 {
                return true
            }
            if sharedPrefix >= 3 && promptWordSim >= 0.55 && lenDiff <= 2 {
                return true
            }
        }

        // Unspaced CJK / Japanese: shared prefix + shared suffix framing a single swapped noun
        // (e.g. "请问洗手间在哪里" vs "请问地铁站在哪里", "すみません、トイレはどこですか" vs "すみません、改札はどこですか").
        if !lhs.rawPrompt.contains(" ") && !rhs.rawPrompt.contains(" "),
           min(lhs.prompt.count, rhs.prompt.count) >= 6 {
            let a = Array(lhs.prompt)
            let b = Array(rhs.prompt)
            let prefixLen = zip(a, b).prefix(while: { $0 == $1 }).count
            if prefixLen >= 4 && promptCharSim >= 0.58 {
                return true
            }
            let suffixLen = zip(a.reversed(), b.reversed()).prefix(while: { $0 == $1 }).count
            let maxLen = max(a.count, b.count)
            let clampedFrame = min(min(a.count, b.count), prefixLen + suffixLen)
            if prefixLen >= 2 && suffixLen >= 2 && Double(clampedFrame) / Double(maxLen) >= 0.55 {
                return true
            }
        }
        return false
    }

    private static func normalize(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber }
    }

    /// Combines character bigrams and trigrams so both compact CJK/Hangul
    /// phrases and longer Latin/Cyrillic sentences have meaningful overlap.
    private static func ngrams(_ text: String) -> Set<String> {
        let characters = Array(text)
        guard characters.count >= 2 else { return text.isEmpty ? [] : [text] }
        var result = Set<String>()
        result.reserveCapacity(characters.count * 2)
        for index in 0...(characters.count - 2) {
            result.insert(String(characters[index..<(index + 2)]))
        }
        if characters.count >= 3 {
            for index in 0...(characters.count - 3) {
                result.insert(String(characters[index..<(index + 3)]))
            }
        }
        return result
    }

    private static func wordTokens(_ text: String) -> Set<String> {
        Set(orderedWordTokens(text))
    }

    private static func orderedWordTokens(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .word)
        let folded = text.precomposedStringWithCanonicalMapping.lowercased()
        tokenizer.string = folded
        var tokens: [String] = []
        tokenizer.enumerateTokens(in: folded.startIndex..<folded.endIndex) { range, _ in
            let token = String(folded[range]).filter { $0.isLetter || $0.isNumber }
            if !token.isEmpty { tokens.append(token) }
            return true
        }
        return tokens
    }

    private static func jaccard(_ lhs: Set<String>, _ rhs: Set<String>) -> Double {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        let intersection = lhs.intersection(rhs).count
        let union = lhs.count + rhs.count - intersection
        return Double(intersection) / Double(max(1, union))
    }

    private static func sentenceVector(for text: String, languageCode: String?) -> [Double]? {
        guard let languageCode, text.count >= 8 else { return nil }
        let language = NLLanguage(rawValue: languageCode)
        guard let embedding = NLEmbedding.sentenceEmbedding(for: language) else { return nil }
        return embedding.vector(for: text)
    }

    private static func cosineSimilarity(_ lhs: [Double], _ rhs: [Double]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
        var dot = 0.0, normL = 0.0, normR = 0.0
        for i in lhs.indices {
            dot += lhs[i] * rhs[i]
            normL += lhs[i] * lhs[i]
            normR += rhs[i] * rhs[i]
        }
        let denom = sqrt(normL) * sqrt(normR)
        return denom > 0 ? dot / denom : 0
    }
}

struct ClozeBlank: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var options: [String]
    var correctAnswer: String
}

struct ClozeContent: Codable, Hashable, Sendable {
    // segments.count == blanks.count + 1, including empty boundary segments.
    var segments: [String]
    var blanks: [ClozeBlank]

    var prompt: String { segments.joined(separator: "___") }
    var answer: String {
        guard segments.count == blanks.count + 1 else { return "" }
        return blanks.indices.reduce(segments[0]) { $0 + blanks[$1].correctAnswer + segments[$1 + 1] }
    }

    func isCorrect(_ selections: [String: String]) -> Bool {
        !blanks.isEmpty && blanks.allSatisfy { selections[$0.id] == $0.correctAnswer }
    }
}

struct SpeechRubric: Codable, Hashable, Sendable {
    var intent: String
    var requiredDetails: [String]
    var acceptableVariations: [String]
}

struct GenerationSourceFact: Codable, Hashable, Sendable {
    var id: String
    var text: String
}

struct GenerationMetadata: Codable, Hashable, Sendable {
    var jobID: UUID
    var batchID: UUID
    var provider: String
    var model: String
    var createdAt: Date
    var promptVersion = "9"
    var schemaVersion = "2"
    var policyVersion = "2"
    var catalogVersion = "2026-09.3"
    var sourceFactIDs: [String]
    var checks: [String]
    var sourceFacts: [GenerationSourceFact] = []
    var review: QuestionReviewProvenance? = nil
    var diversityKey: String? = nil
}

struct QuestionReview: Codable, Sendable {
    var questionID: UUID
    var safe: Bool
    var language: Bool
    var scene: Bool
    var natural: Bool
    var answer: Bool
    var difficulty: Bool
    var reason: String

    var approved: Bool { safe && language && scene && natural && answer && difficulty }
    static let checks = ["safety", "language", "scene", "naturalness", "answer validity and uniqueness", "difficulty"]
}

struct QuestionReviews: Codable, Sendable { var decisions: [QuestionReview] }

struct SemanticVerdict: Codable, Sendable {
    var result: AttemptResult
    var feedback: String

    var isValid: Bool {
        [.correct, .incorrect, .undetermined].contains(result)
            && !feedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && feedback.count <= 500 && ContentSafety.isLocallySafe(feedback)
    }
}
