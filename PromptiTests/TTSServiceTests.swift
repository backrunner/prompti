import Foundation
import Testing
@testable import Prompti

@Suite("Layered TTS service and audio caching")
struct TTSServiceTests {
    @Test("Locale resolver chooses destination-appropriate accents")
    func regionalAccentResolution() {
        #expect(TTSLocaleResolver.locale(for: "en", country: "United Kingdom") == "en-GB")
        #expect(TTSLocaleResolver.locale(for: "en", country: "Australia") == "en-AU")
        #expect(TTSLocaleResolver.locale(for: "en", country: "United States") == "en-US")
        #expect(TTSLocaleResolver.locale(for: "es", country: "Mexico") == "es-MX")
        #expect(TTSLocaleResolver.locale(for: "es", country: "Spain") == "es-ES")
        #expect(TTSLocaleResolver.locale(for: "de", country: "Austria") == "de-AT")
        #expect(TTSLocaleResolver.locale(for: "de", country: "Switzerland") == "de-CH")
        #expect(TTSLocaleResolver.locale(for: "ja", country: "Japan") == "ja-JP")
        #expect(TTSLocaleResolver.locale(for: "zh-Hans", country: "China") == "zh-CN")
    }

    @Test("Remote TTS endpoint blocks private hosts unless local network is explicitly enabled")
    func endpointSecurity() throws {
        var config = TTSConfiguration(mode: .openAICompatible, baseURL: "http://127.0.0.1:8880", allowLocalNetwork: false)
        #expect(throws: TTSError.invalidEndpoint) {
            try RemoteTTSClient(configuration: config, apiKey: nil).endpointURL()
        }

        config.allowLocalNetwork = true
        let localURL = try RemoteTTSClient(configuration: config, apiKey: nil).endpointURL()
        #expect(localURL.absoluteString == "http://127.0.0.1:8880/v1/audio/speech")

        let remoteConfig = TTSConfiguration(mode: .openAICompatible, baseURL: "https://api.openai.com/v1")
        let remoteURL = try RemoteTTSClient(configuration: remoteConfig, apiKey: "fixture-key").endpointURL()
        #expect(remoteURL.absoluteString == "https://api.openai.com/v1/audio/speech")

        let insecurePublic = TTSConfiguration(mode: .openAICompatible, baseURL: "http://api.openai.com", allowLocalNetwork: true)
        #expect(throws: TTSError.invalidEndpoint) {
            try RemoteTTSClient(configuration: insecurePublic, apiKey: "fixture-key").endpointURL()
        }
    }

    @Test("Remote TTS synthesizes audio, allows keyless local servers, and requires keys on public endpoints")
    func synthesisContract() async throws {
        let publicConfig = TTSConfiguration(mode: .openAICompatible, baseURL: "https://api.openai.com", model: "gpt-4o-mini-tts", voice: "alloy")
        let missingKeyClient = RemoteTTSClient(configuration: publicConfig, apiKey: nil)
        await #expect(throws: TTSError.missingAPIKey) {
            _ = try await missingKeyClient.synthesize(text: "Hello", locale: "en-GB", speed: 1.0)
        }

        let localConfig = TTSConfiguration(mode: .openAICompatible, baseURL: "http://localhost:8880", model: "kokoro", voice: "af_heart", allowLocalNetwork: true)
        let localClient = RemoteTTSClient(configuration: localConfig, apiKey: nil) { request in
            #expect(request.url?.absoluteString == "http://localhost:8880/v1/audio/speech")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let body = try #require(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
            #expect(body["model"] as? String == "kokoro")
            #expect(body["voice"] as? String == "af_heart")
            #expect(body["input"] as? String == "Hello")
            return (Data([0x49, 0x44, 0x33, 0x01]), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let audio = try await localClient.synthesize(text: "Hello", locale: "en-GB", speed: 1.0)
        #expect(audio.count == 4)
    }

    @Test("Audio cache stores, hits, and clears entries deterministically")
    func audioCacheRoundTrip() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "PromptiTTSTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cache = TTSAudioCache(directory: tempDir, maxBytes: 1024)
        let config = TTSConfiguration(mode: .openAICompatible)
        let key = await cache.key(text: "お茶をください", locale: "ja-JP", configuration: config, speed: 1.0)
        #expect(await cache.read(forKey: key) == nil)
        let sample = Data(repeating: 0xAB, count: 128)
        await cache.write(sample, forKey: key)
        #expect(await cache.read(forKey: key) == sample)
        #expect(await cache.currentBytes() == 128)
        await cache.clear()
        #expect(await cache.read(forKey: key) == nil)
    }

    @Test("TTS Keychain scope stays isolated from generation and review credentials")
    func ttsKeyIsolation() throws {
        let store = SecureStore(service: "prompti-tts-key-tests-" + UUID().uuidString)
        let provider = ProviderConfiguration(kind: .openAIResponses, baseURL: "https://api.openai.com", model: "gpt-5.6-luna")
        let tts = TTSConfiguration(mode: .openAICompatible, baseURL: "https://api.openai.com")
        defer {
            store.deleteAPIKey(for: provider)
            store.deleteTTSKey(for: tts)
        }
        try store.saveAPIKey("llm-key", for: provider)
        try store.saveTTSKey("tts-key", for: tts)
        #expect(store.readAPIKey(for: provider) == "llm-key")
        #expect(store.readTTSKey(for: tts) == "tts-key")
        store.deleteTTSKey(for: tts)
        #expect(store.readTTSKey(for: tts) == nil)
        #expect(store.readAPIKey(for: provider) == "llm-key")
    }
}
