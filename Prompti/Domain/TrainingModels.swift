import Foundation

enum TrainingDifficulty: String, Codable, CaseIterable, Identifiable, Sendable {
    case survival
    case basic
    case natural
    case fluent

    var id: String { rawValue }

    var title: String {
        switch self {
        case .survival: "Survival"
        case .basic: "Basic"
        case .natural: "Natural"
        case .fluent: "Fluent"
        }
    }

    var detail: String {
        switch self {
        case .survival: "Short phrases and generous hints"
        case .basic: "Everyday sentences for simple conversations"
        case .natural: "Natural phrasing and closer distractors"
        case .fluent: "Nuanced, region-aware conversation"
        }
    }

    var generationConstraints: String {
        switch self {
        case .survival: "A1: one clause, at most 8 words (30 characters for Chinese/Japanese); common concrete vocabulary; obvious but meaningful distractors; include a short usage hint."
        case .basic: "A2–B1: at most 15 words (55 characters for Chinese/Japanese); everyday vocabulary; simple questions and polite requests; distinguish distractors by meaning."
        case .natural: "B1–B2: at most 25 words (90 characters for Chinese/Japanese); at most two clauses; natural polite phrasing; plausible distractors with one unambiguous best answer."
        case .fluent: "B2–C1: at most 40 words (140 characters for Chinese/Japanese); nuanced register and connected clauses; closely related distractors; use regional expressions only when supported by supplied facts."
        }
    }
}

/// Controls how much candidate work is requested when review or de-duplication
/// removes items. Efficient mode minimizes provider output; forgiving mode
/// spends a small amount of extra output to make a complete, varied set more
/// likely on the first attempt.
enum GenerationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case efficient
    case forgiving

    var id: String { rawValue }

    var title: String {
        switch self {
        case .efficient: "Token-saving"
        case .forgiving: "Flexible"
        }
    }

    var detail: String {
        switch self {
        case .efficient: "Generate to the target with one bounded refill"
        case .forgiving: "Generate extra candidates to cover review and duplicates"
        }
    }
}

enum ExplanationLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .english: "English"
        case .simplifiedChinese: "Simplified Chinese"
        }
    }

    static func suggested(preferredLanguages: [String] = Locale.preferredLanguages) -> Self {
        preferredLanguages.first?.hasPrefix("zh") == true ? .simplifiedChinese : .english
    }

    var promptName: String {
        switch self {
        case .english: "English"
        case .simplifiedChinese: "Simplified Chinese"
        }
    }
}

enum QuestionKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case cloze
    case multipleChoice
    case spoken

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cloze: "Fill the gap"
        case .multipleChoice: "Quick Q&A"
        case .spoken: "Speak"
        }
    }

    var symbol: String {
        switch self {
        case .cloze: "rectangle.and.pencil.and.ellipsis"
        case .multipleChoice: "checklist"
        case .spoken: "waveform"
        }
    }
}

struct QuestionOption: Codable, Hashable, Identifiable, Sendable {
    var id: UUID = UUID()
    var text: String
}

struct GeneratedQuestion: Codable, Hashable, Identifiable, Sendable {
    var id: UUID = UUID()
    var kind: QuestionKind
    var prompt: String
    var options: [QuestionOption]
    var correctAnswer: String
    var translation: String
    var explanation: String
    var sampleAnswer: String?
    var sceneID: String? = nil
    var cloze: ClozeContent? = nil
    var rubric: SpeechRubric? = nil
    var generation: GenerationMetadata? = nil
    var sourceFactIDs: [String]? = nil

    var contentSignature: String {
        ContentFingerprint.hash([kind.rawValue, prompt, correctAnswer, cloze?.blanks.map(\.correctAnswer).joined(separator: "|") ?? ""]
            .map { $0.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .joined(separator: "\u{0}"))
    }
}

struct FeaturedFact: Hashable, Sendable {
    var id: String
    var text: String
}

struct TrainingRequest: Sendable {
    var destination: Destination
    var language: TrainingLanguage
    var explanationLanguage: ExplanationLanguage
    var scenes: [TravelScene]
    var customScene: String?
    var difficulty: TrainingDifficulty
    var kinds: Set<QuestionKind>
    var count: Int
    var generationMode: GenerationMode = .efficient
    var previousPrompts: [String] = []
    var previousQuestions: [GeneratedQuestion] = []
    /// Already prepared questions in the set (or available inventory) being filled.
    /// Kept separate from deduplication history and never sent to the provider.
    var preparedSceneCounts: [String: Int] = [:]
    /// Advisory goals for this batch, carried in the context.
    var diversityHint: String? = nil
    /// Trusted micro-scenario seed assigned by `DiversityPlanner` (never user input).
    var slotSeed: SlotScenarioPlan? = nil
    /// Multiple distinct micro-scenario seeds when generating a multi-question batch.
    var batchSeeds: [SlotScenarioPlan] = []
    /// Least-cited destination/culture facts spotlighted for this slot to break primacy bias.
    var featuredFacts: [FeaturedFact] = []
    /// Overused opening phrases extracted from recent history that this slot must not start with.
    var avoidOpenings: [String] = []
    /// Overused topic words/nouns extracted from recent history to steer away from clichés.
    var avoidKeywords: [String] = []
    /// Optional generation sampling temperature override (e.g. escalated on duplicate retries).
    var samplingTemperature: Double? = nil
    /// Safe category-level feedback from a failed prior attempt for this slot.
    var retryGuidance: String? = nil
    /// Non-sensitive reminders derived from recent user report categories.
    var reportFocusHints: [String] = []
}

enum SceneGenerationPlan {
    /// Allocate to the least represented scene in this set first. History only
    /// breaks ties so small sets and indivisible remainders rotate across scenes.
    static func slots(for request: TrainingRequest) -> [TravelScene] {
        var ids = Set<String>()
        let scenes = request.scenes.shuffled().filter { ids.insert($0.id).inserted }
        var counts = request.preparedSceneCounts.mapValues { max(0, $0) }
        var history = Dictionary(grouping: request.previousQuestions.compactMap(\.sceneID), by: { $0 }).mapValues(\.count)
        var slots: [TravelScene] = []
        for _ in 0..<max(0, request.count) {
            guard let scene = scenes.min(by: {
                let lhs = counts[$0.id, default: 0], rhs = counts[$1.id, default: 0]
                return lhs == rhs ? history[$0.id, default: 0] < history[$1.id, default: 0] : lhs < rhs
            }) else { break }
            slots.append(scene)
            counts[scene.id, default: 0] += 1
            history[scene.id, default: 0] += 1
        }
        return slots
    }
}

enum AttemptResult: String, Codable, Sendable {
    case correct
    case incorrect
    case skipped
    case reported
    case undetermined
}

enum ReportReason: String, Codable, CaseIterable, Identifiable, Sendable {
    case incorrectAnswer
    case unnaturalLanguage
    case unrelatedToDestination
    case inappropriateContent
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .incorrectAnswer: "The answer looks wrong"
        case .unnaturalLanguage: "The language feels unnatural"
        case .unrelatedToDestination: "It is unrelated to the destination"
        case .inappropriateContent: "The content is inappropriate"
        case .other: "Something else"
        }
    }
}

struct SessionResultCounts: Sendable {
    private(set) var correct = 0
    private(set) var incorrect = 0
    private(set) var skipped = 0
    private(set) var undetermined = 0
    private(set) var reported = 0

    /// Presentation eligibility only; skipped/unscored questions still do not
    /// affect accuracy. A 100% scored subset is not an all-correct set.
    func isPerfectSet(preparedCount: Int, requestedCount: Int) -> Bool {
        requestedCount > 0 && preparedCount == requestedCount && correct == requestedCount
            && incorrect == 0 && skipped == 0 && undetermined == 0 && reported == 0
    }

    mutating func record(_ result: AttemptResult) {
        switch result {
        case .correct: correct += 1
        case .incorrect: incorrect += 1
        case .skipped: skipped += 1
        case .undetermined: undetermined += 1
        case .reported: reported += 1
        }
    }

    mutating func remove(_ result: AttemptResult) {
        switch result {
        case .correct: correct = max(0, correct - 1)
        case .incorrect: incorrect = max(0, incorrect - 1)
        case .skipped: skipped = max(0, skipped - 1)
        case .undetermined: undetermined = max(0, undetermined - 1)
        case .reported: reported = max(0, reported - 1)
        }
    }
}
