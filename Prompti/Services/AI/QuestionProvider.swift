import Foundation

protocol QuestionProvider: Sendable {
    func generate(_ request: TrainingRequest) async throws -> [GeneratedQuestion]
    func reviewScene(_ scene: String) async throws -> SceneReview
    func reviewQuestions(_ questions: [GeneratedQuestion], request: TrainingRequest) async throws -> [QuestionReview]
    func evaluateSpeech(_ question: GeneratedQuestion, transcript: String, languageCode: String,
                        explanationLanguage: ExplanationLanguage) async throws -> SemanticVerdict
    /// Optional Stage-1 outline brainstorming: produces mutually distinct 1-line
    /// micro-scenario briefs inside one shared context window before parallel expansion.
    /// Defaults to empty (falls back seamlessly to `DiversityPlanner`'s static matrix).
    func planScenarioBriefs(
        for request: TrainingRequest,
        slots: [SlotScenarioPlan],
        avoidOpenings: [String],
        avoidKeywords: [String]
    ) async -> [String]
}

extension QuestionProvider {
    func planScenarioBriefs(
        for request: TrainingRequest,
        slots: [SlotScenarioPlan],
        avoidOpenings: [String],
        avoidKeywords: [String]
    ) async -> [String] {
        []
    }
}
