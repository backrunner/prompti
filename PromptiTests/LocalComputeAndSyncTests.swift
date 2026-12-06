import Foundation
import Testing
@testable import Prompti

@Suite("Local compute providers, MLX catalog, and iCloud preference sync")
struct LocalComputeAndSyncTests {
    @Test("Local server provider allows localhost and LAN HTTP while public providers remain HTTPS-only")
    func localServerEndpoints() throws {
        for url in [
            "http://127.0.0.1:11434",
            "http://localhost:1234/v1",
            "http://192.168.1.42:8080",
            "http://mac-studio.local:11434"
        ] {
            let localClient = RemoteAIClient(
                configuration: ProviderConfiguration(kind: .localServer, baseURL: url, model: "qwen3:14b"),
                apiKey: ""
            )
            let resolved = try localClient.endpointURL()
            #expect(resolved.path.hasSuffix("/v1/chat/completions"))

            // Public OpenAI Chat must still reject every local/private host.
            let publicClient = RemoteAIClient(
                configuration: ProviderConfiguration(kind: .openAIChat, baseURL: url, model: "gpt-5.6-luna"),
                apiKey: "fixture"
            )
            #expect(throws: GenerationError.self) { try publicClient.endpointURL() }
        }

        // Public plain HTTP is still blocked even on localServer.
        let insecurePublic = RemoteAIClient(
            configuration: ProviderConfiguration(kind: .localServer, baseURL: "http://api.example.com", model: "qwen3:14b"),
            apiKey: ""
        )
        #expect(throws: GenerationError.self) { try insecurePublic.endpointURL() }
    }

    @Test("Local server requests omit cloud reasoning fields, allow empty API key, and strip <think> tags")
    func localServerRequestAndThinkStrip() async throws {
        let config = ProviderConfiguration(kind: .localServer, baseURL: "http://127.0.0.1:11434", model: "qwen3:14b")
        let client = RemoteAIClient(configuration: config, apiKey: "") { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let body = try #require(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
            #expect(body["reasoning"] == nil)
            #expect(body["reasoning_effort"] == nil)
            #expect(body["thinking"] == nil)
            let content = "<think>let me check this scene</think>\n{\"allowed\":true,\"normalized\":\"hotel check-in\",\"reason\":\"travel\"}"
            let responseObj: [String: Any] = ["choices": [["message": ["content": content]]]]
            let data = try JSONSerialization.data(withJSONObject: responseObj)
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(try await client.probe() == .supported)
    }

    @Test("LocalServerDiscovery scans Ollama and LM Studio and extracts installed models")
    func localServerDiscoveryParsesModels() async {
        let servers = await LocalServerDiscovery.scan { request in
            let url = try #require(request.url)
            if url.port == 11434 {
                let data = Data(#"{"models":[{"name":"qwen3:14b"},{"name":"gemma3:12b"}]}"#.utf8)
                return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if url.port == 1234 {
                let data = Data(#"{"data":[{"id":"qwen3-8b-mlx"}]}"#.utf8)
                return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            throw URLError(.cannotConnectToHost)
        }
        #expect(servers.count == 2)
        let ollama = servers.first { $0.name == "Ollama" }
        let lmStudio = servers.first { $0.name == "LM Studio" }
        #expect(ollama?.models == ["gemma3:12b", "qwen3:14b"])
        #expect(lmStudio?.models == ["qwen3-8b-mlx"])
    }

    @Test("MLX provider preset and capabilities stay consistent across platforms")
    func mlxCatalogAndPreset() {
        let config = ProviderPreset.mlxLocal.configuration
        #expect(config.kind == .mlxOnDevice)
        #expect(config.kind.isOnDevice)
        #expect(!config.kind.requiresAPIKey)
        #expect(ProviderPreset.matching(config) == .mlxLocal)
        #expect(ModelRecommendations.mlxIOS.count >= 4)
        #expect(ModelRecommendations.mlxMac.count >= 4)
        #expect(ModelRecommendations.mlx.allSatisfy { $0.id.contains("/") })
        #expect(MLXModelManager.isSupportedOnThisPlatform)
        #expect(MLXModelManager.deviceMemoryGB > 0)
    }

    @MainActor
    @Test("SyncedTripPreferences applies newer remote state and ignores stale updates without syncing secrets")
    func syncedTripPreferencesLastWriteWins() throws {
        let suite = "prompti-sync-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
        let newer = SyncedTripPreferences(
            updatedAt: baseDate.addingTimeInterval(120),
            destinationID: "seoul",
            customDestination: nil,
            languageCode: "ko",
            explanationLanguage: .simplifiedChinese,
            difficulty: .natural,
            questionCount: 8,
            generationMode: .forgiving,
            inventoryTarget: 10,
            speechRate: 0.34,
            autoSpeakPrompt: true
        )
        #expect(CloudSettingsSync.shouldApply(remote: newer, localUpdatedAt: baseDate))
        settings.applySyncedPreferences(newer)

        #expect(settings.destinationID == "seoul")
        #expect(settings.languageCode == "ko")
        #expect(settings.explanationLanguage == .simplifiedChinese)
        #expect(settings.difficulty == .natural)
        #expect(settings.questionCount == 8)
        #expect(settings.generationMode == .forgiving)
        #expect(settings.inventoryTarget == 10)
        #expect(settings.speechRate == 0.34)
        #expect(settings.tts.autoSpeakPrompt == true)

        let older = SyncedTripPreferences(
            updatedAt: baseDate,
            destinationID: "tokyo",
            customDestination: nil,
            languageCode: "ja",
            explanationLanguage: .english,
            difficulty: .survival,
            questionCount: 3,
            generationMode: .efficient,
            inventoryTarget: 3,
            speechRate: 0.52,
            autoSpeakPrompt: false
        )
        #expect(!CloudSettingsSync.shouldApply(remote: older, localUpdatedAt: settings.preferencesUpdatedAt))

        // Verify serialized sync payload contains zero API key or provider fields.
        let encoded = String(decoding: try JSONEncoder().encode(newer), as: UTF8.self)
        #expect(!encoded.contains("apiKey") && !encoded.contains("baseURL") && !encoded.contains("provider"))
    }
}
