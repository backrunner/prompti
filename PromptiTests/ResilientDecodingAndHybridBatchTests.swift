import Foundation
import Testing
@testable import Prompti

@Suite("Resilient remote output decoding and hybrid fast-first batching")
struct ResilientDecodingAndHybridBatchTests {
    private static func makeRequest(kinds: Set<QuestionKind> = [.multipleChoice], count: Int = 1) -> TrainingRequest {
        let catalog = DestinationCatalog()
        let tokyo = catalog.destination(id: "tokyo")
        return TrainingRequest(
            destination: tokyo,
            language: tokyo.languages[1], // English
            explanationLanguage: .english,
            scenes: [catalog.commonScenes[0]], // dining
            customScene: nil,
            difficulty: .basic,
            kinds: kinds,
            count: count
        )
    }

    @Test("Resilient decoder recovers wrapped prose, <think> blocks, type aliases, letter answers, and option objects")
    func resilientMultipleChoiceRecovery() throws {
        let raw = """
        <think>Let me think of a polite bakery question.</think>
        Here is your exercise:
        ```json
        {
          "type": "multiple_choice",
          "prompt": "Would you like this pastry warmed up?",
          "options": [
            {"text": "Yes, please!"},
            {"text": "The train is late."},
            {"text": "Two suitcases."},
            {"text": "Yes, please!"},
            {"text": "It is Tuesday."},
          ],
          "correct_answer": "A",
          "context": "At a bakery counter, the clerk asks how you want your pastry served.",
          "explanation": "Politely accept the offer.",
          "scene": "Dining"
        }
        ```
        """
        let request = Self.makeRequest(kinds: [.multipleChoice])
        let decoded = try ResilientResponseDecoder.decodeQuestions(from: Data(raw.utf8), request: request)
        #expect(decoded.count == 1)
        let q = try #require(decoded.first)
        #expect(q.kind == .multipleChoice)
        #expect(q.options.count == 4)
        #expect(q.correctAnswer == "Yes, please!")
        #expect(q.sceneID == "dining")
        #expect(q.sourceFactIDs == [])
        #expect(ContentSafety.validate(q, request: request))
    }

    @Test("Resilient decoder repairs alternate cloze blank markers and synthesizes ClozeContent from top-level options")
    func resilientClozeSynthesis() throws {
        let raw = """
        {
          "exercises": [
            {
              "type": "fill_in_the_blank",
              "prompt": "Excuse me, could I ____ a table by the window?",
              "options": ["have", "train", "rainy", "yesterday"],
              "correctAnswer": "have",
              "translation": "You are arriving at a neighborhood cafe and want a window seat.",
              "explanation": "Use 'could I have' to make a polite request.",
              "sceneID": "dining"
            }
          ]
        }
        """
        let request = Self.makeRequest(kinds: [.cloze])
        let decoded = try ResilientResponseDecoder.decodeQuestions(from: Data(raw.utf8), request: request)
        let q = try #require(decoded.first)
        #expect(q.kind == .cloze)
        #expect(q.options.isEmpty)
        let cloze = try #require(q.cloze)
        #expect(cloze.blanks.count == 1)
        #expect(cloze.blanks[0].correctAnswer == "have")
        #expect(q.prompt == "Excuse me, could I ___ a table by the window?")
        #expect(q.correctAnswer == "Excuse me, could I have a table by the window?")
        #expect(ContentSafety.validate(q, request: request))
    }

    @Test("Resilient decoder synthesizes safe spoken fallback fields without losing safety checks")
    func resilientSpokenRecovery() throws {
        let raw = """
        [
          {
            "type": "speaking",
            "prompt": "Politely ask the clerk for a cup of hot green tea.",
            "correctAnswer": "Could I have a cup of hot green tea, please?",
            "translation": "At a local tea counter, order a hot drink.",
            "explanation": "Use 'Could I have' with 'please' for polite ordering."
          }
        ]
        """
        let request = Self.makeRequest(kinds: [.spoken])
        let decoded = try ResilientResponseDecoder.decodeQuestions(from: Data(raw.utf8), request: request)
        let q = try #require(decoded.first)
        #expect(q.kind == .spoken)
        #expect(q.sampleAnswer == "Could I have a cup of hot green tea, please?")
        #expect(q.rubric != nil)
        #expect(ContentSafety.validate(q, request: request))
    }

    @Test("Resilient review decoder handles bare arrays, string booleans, and unhyphenated UUIDs")
    func resilientReviewParsing() throws {
        let id = UUID()
        let compactUUID = id.uuidString.replacingOccurrences(of: "-", with: "")
        let raw = """
        <think>Checking all fields...</think>
        [{"question_id":"\(compactUUID)","safe":"true","language":true,"scene":"true","natural":true,"answer":"true","difficulty":true,"reason":"Looks great."}]
        """
        let decisions = try ResilientResponseDecoder.decodeQuestionReviews(from: Data(raw.utf8))
        #expect(decisions.count == 1)
        #expect(decisions[0].questionID == id)
        #expect(decisions[0].approved)
    }

    @Test("Hybrid first-fast strategy sends slot 0 alone and packs subsequent slots into batches with distinct seeds")
    func hybridFirstFastBatching() async throws {
        let fixture = CapabilityProvider()
        let service = QuestionGenerationService(secureStore: SecureStore(), providerFactory: { _, _ in fixture })
        let request = Self.makeRequest(kinds: [.multipleChoice], count: 10)
        let result = try await service.generate(
            request,
            configuration: ProviderConfiguration(kind: .openAIResponses),
            batchStrategy: .hybridFirstFast(batchSize: 3)
        )
        #expect(result.count == 10)
        let requests = await fixture.requests
        // Slot 0 runs as count=1, then 3 batches of 3 => 4 requests total instead of 10!
        #expect(requests.count == 4)
        #expect(requests[0].count == 1)
        #expect(requests.dropFirst().allSatisfy { $0.count == 3 && $0.batchSeeds.count == 3 })
        #expect(Set(result.compactMap { $0.generation?.diversityKey }).count == 10)
    }

    @Test("Transient HTTP status filter retries temporary overload/rate-limits but never quota exhaustion or auth errors")
    func transientStatusFilter() {
        #expect(RemoteAIClient.isTransientRetryableStatus(429, data: Data(#"{"error":{"code":"rate_limit_exceeded"}}"#.utf8)))
        #expect(!RemoteAIClient.isTransientRetryableStatus(429, data: Data(#"{"error":{"code":"insufficient_quota"}}"#.utf8)))
        #expect(!RemoteAIClient.isTransientRetryableStatus(429, data: Data(#"{"error":{"type":"quota_exceeded"}}"#.utf8)))
        #expect(RemoteAIClient.isTransientRetryableStatus(503, data: Data()))
        #expect(RemoteAIClient.isTransientRetryableStatus(529, data: Data()))
        #expect(!RemoteAIClient.isTransientRetryableStatus(401, data: Data()))
        #expect(!RemoteAIClient.isTransientRetryableStatus(403, data: Data()))
        #expect(!RemoteAIClient.isTransientRetryableStatus(404, data: Data()))
    }
}
