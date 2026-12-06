@preconcurrency import AVFoundation
import CryptoKit
import Foundation
import Observation

enum TTSError: LocalizedError, Equatable, Sendable {
    case invalidEndpoint
    case missingAPIKey
    case requestFailed(Int)
    case emptyAudio
    case unavailableVoice

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            String(localized: "Enter a valid HTTPS TTS endpoint, or enable local network access for a private local server.")
        case .missingAPIKey:
            String(localized: "Add an API key for your remote TTS service, or use a local server.")
        case .requestFailed(let code):
            String(localized: "TTS request failed with status \(code).")
        case .emptyAudio:
            String(localized: "The TTS service returned empty audio.")
        case .unavailableVoice:
            String(localized: "No system voice is available for this language.")
        }
    }
}

/// On-device LRU disk cache for synthesized neural TTS audio. Stored under
/// Caches so iCloud never syncs or backs up transient audio clips.
actor TTSAudioCache {
    static let shared = TTSAudioCache()
    private let directory: URL
    private let maxBytes: Int64

    init(directory: URL? = nil, maxBytes: Int64 = 50_000_000) {
        self.maxBytes = maxBytes
        if let directory {
            self.directory = directory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL.temporaryDirectory
            self.directory = caches.appending(path: "PromptiTTSCache", directoryHint: .isDirectory)
        }
    }

    func key(text: String, locale: String, configuration: TTSConfiguration, speed: Double) -> String {
        let raw = [
            configuration.mode.rawValue,
            configuration.baseURL,
            configuration.model,
            configuration.voice,
            locale,
            String(format: "%.2f", speed),
            text
        ].joined(separator: "|")
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func read(forKey key: String) -> Data? {
        let url = directory.appending(path: key + ".audio")
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    func write(_ data: Data, forKey key: String) {
        guard !data.isEmpty else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appending(path: key + ".audio")
            try data.write(to: url, options: .atomic)
            pruneIfNeeded()
        } catch { /* Best-effort cache; playback still works from memory. */ }
    }

    func clear() {
        try? FileManager.default.removeItem(at: directory)
    }

    func currentBytes() -> Int64 {
        let keys: Set<URLResourceKey> = [.fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else {
            return 0
        }
        return files.reduce(Int64(0)) { partial, url in
            partial + Int64((try? url.resourceValues(forKeys: keys).fileSize) ?? 0)
        }
    }

    private func pruneIfNeeded() {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        var entries: [(url: URL, size: Int64, date: Date)] = files.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
            return (url, Int64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.size }
        guard total > maxBytes else { return }
        entries.sort { $0.date < $1.date }
        for entry in entries where total > maxBytes {
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
    }
}

/// Builds and executes OpenAI-compatible `/v1/audio/speech` requests (works with
/// OpenAI `gpt-4o-mini-tts`, compatible gateways, and private local neural TTS
/// servers such as Kokoro-FastAPI or Speaches).
struct RemoteTTSClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    let configuration: TTSConfiguration
    let apiKey: String?
    var transport: Transport? = nil

    func endpointURL() throws -> URL {
        let trimmed = configuration.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var base = URL(string: trimmed),
              let scheme = base.scheme?.lowercased(),
              let host = base.host?.lowercased(),
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil else {
            throw TTSError.invalidEndpoint
        }
        let isLocal = RemoteAIClient.isPrivateHost(host)
        if isLocal {
            guard configuration.allowLocalNetwork, scheme == "http" || scheme == "https" else {
                throw TTSError.invalidEndpoint
            }
        } else {
            guard scheme == "https" else { throw TTSError.invalidEndpoint }
        }

        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        components.path = base.path.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        guard let normalized = components.url else { throw TTSError.invalidEndpoint }
        base = normalized

        let route = "audio/speech"
        if base.path.hasSuffix("/v1") {
            return base.appending(path: route)
        }
        let normalizedPath = base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if normalizedPath.hasSuffix(route) {
            return base
        }
        return base.appending(path: "v1").appending(path: route)
    }

    func synthesize(text: String, locale: String, speed: Double) async throws -> Data {
        let url = try endpointURL()
        let isLocal = url.host.map(RemoteAIClient.isPrivateHost) ?? false
        let cleanedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isLocal, (cleanedKey == nil || cleanedKey?.isEmpty == true) {
            throw TTSError.missingAPIKey
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let cleanedKey, !cleanedKey.isEmpty {
            request.setValue("Bearer \(cleanedKey)", forHTTPHeaderField: "Authorization")
        }

        let clampedSpeed = min(2.0, max(0.5, speed))
        var body: [String: Any] = [
            "model": configuration.model.trimmingCharacters(in: .whitespacesAndNewlines),
            "input": text,
            "voice": configuration.voice.trimmingCharacters(in: .whitespacesAndNewlines),
            "response_format": "mp3",
            "speed": clampedSpeed
        ]
        if configuration.model.lowercased().contains("gpt-4o-mini-tts") {
            body["instructions"] = "Speak naturally and clearly in \(locale) for a language learner."
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response): (Data, HTTPURLResponse)
        if let transport {
            (data, response) = try await transport(request)
        } else {
            (data, response) = try await Self.fetchAudio(request)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw TTSError.requestFailed(response.statusCode)
        }
        guard !data.isEmpty, data.count <= 10_000_000 else {
            throw TTSError.emptyAudio
        }
        return data
    }

    private static func fetchAudio(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let session = URLSession(configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil
            config.urlCache = nil
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 30
            return config
        }(), delegate: ProviderRedirectPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse,
              http.expectedContentLength <= 10_000_000 else {
            throw TTSError.emptyAudio
        }
        var buffer = Data()
        for try await byte in bytes {
            guard buffer.count < 10_000_000 else { throw TTSError.emptyAudio }
            buffer.append(byte)
        }
        return (buffer, http)
    }
}

/// Unified layered TTS controller:
/// - Layer 1: Upgraded `AVSpeechSynthesizer` with regional accent resolution,
///   `.premium > .enhanced > .default` voice selection, and live playback state.
/// - Layer 2: OpenAI-compatible neural TTS (`/v1/audio/speech` — cloud BYOK or
///   private local Mac/LAN server) with on-device LRU disk cache and automatic
///   fallback to Layer 1 when offline or unavailable.
@MainActor
@Observable
final class TTSService: NSObject {
    private(set) var isSpeaking = false
    private(set) var isLoading = false
    private(set) var activeID: String?
    var errorMessage: String?

    private let synthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var synthesisTask: Task<Void, Never>?
    private let cache: TTSAudioCache
    private var playbackToken = UUID()

    init(cache: TTSAudioCache = .shared) {
        self.cache = cache
        super.init()
        synthesizer.delegate = self
    }

    /// Toggles playback for an identified UI control; tapping the active item stops it.
    func toggleSpeak(
        id: String,
        text: String,
        languageCode: String,
        country: String? = nil,
        rate: Float,
        configuration: TTSConfiguration,
        apiKey: String?
    ) {
        if activeID == id && (isSpeaking || isLoading) {
            stop()
            return
        }
        speak(id: id, text: text, languageCode: languageCode, country: country, rate: rate, configuration: configuration, apiKey: apiKey)
    }

    func speak(
        id: String = UUID().uuidString,
        text: String,
        languageCode: String,
        country: String? = nil,
        rate: Float,
        configuration: TTSConfiguration,
        apiKey: String?
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        stop()
        errorMessage = nil
        let token = UUID()
        playbackToken = token
        activeID = id
        let resolvedLocale = TTSLocaleResolver.locale(for: languageCode, country: country)

        if configuration.mode == .openAICompatible {
            isLoading = true
            let speed = Self.neuralSpeed(fromSystemRate: rate)
            synthesisTask = Task { [weak self] in
                guard let self else { return }
                let cacheKey = await cache.key(text: trimmed, locale: resolvedLocale, configuration: configuration, speed: speed)
                if let cached = await cache.read(forKey: cacheKey) {
                    guard !Task.isCancelled, self.playbackToken == token else { return }
                    self.isLoading = false
                    if self.playAudioData(cached, token: token) { return }
                }
                do {
                    let client = RemoteTTSClient(configuration: configuration, apiKey: apiKey)
                    let data = try await client.synthesize(text: trimmed, locale: resolvedLocale, speed: speed)
                    guard !Task.isCancelled, self.playbackToken == token else { return }
                    await cache.write(data, forKey: cacheKey)
                    self.isLoading = false
                    if !self.playAudioData(data, token: token) {
                        self.speakWithSystem(trimmed, languageCode: languageCode, country: country, rate: rate, configuration: configuration, token: token)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard self.playbackToken == token else { return }
                    self.isLoading = false
                    // Seamless fallback to offline system TTS so practice never stalls.
                    self.speakWithSystem(trimmed, languageCode: languageCode, country: country, rate: rate, configuration: configuration, token: token)
                }
            }
        } else {
            speakWithSystem(trimmed, languageCode: languageCode, country: country, rate: rate, configuration: configuration, token: token)
        }
    }

    /// Explicit connection test used in Settings so failures surface directly
    /// instead of silently falling back to the system voice.
    func testRemoteTTS(
        sampleText: String,
        languageCode: String,
        country: String? = nil,
        rate: Float,
        configuration: TTSConfiguration,
        apiKey: String?
    ) async throws {
        stop()
        let token = UUID()
        playbackToken = token
        activeID = "settings.tts.test"
        isLoading = true
        defer { if playbackToken == token { isLoading = false } }
        let locale = TTSLocaleResolver.locale(for: languageCode, country: country)
        let speed = Self.neuralSpeed(fromSystemRate: rate)
        let client = RemoteTTSClient(configuration: configuration, apiKey: apiKey)
        let data = try await client.synthesize(text: sampleText, locale: locale, speed: speed)
        try Task.checkCancellation()
        guard playbackToken == token else { return }
        _ = playAudioData(data, token: token)
    }

    func stop() {
        playbackToken = UUID()
        synthesisTask?.cancel()
        synthesisTask = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        audioPlayer?.stop()
        audioPlayer = nil
        isLoading = false
        isSpeaking = false
        activeID = nil
        deactivatePlaybackSession()
    }

    func clearCache() async {
        await cache.clear()
    }

    /// Maps system `AVSpeechUtterance` rate (0.34 / 0.44 / 0.52) to neural TTS speed.
    static func neuralSpeed(fromSystemRate rate: Float) -> Double {
        if rate <= 0.37 { return 0.80 }
        if rate >= 0.49 { return 1.15 }
        return 1.0
    }

    private func speakWithSystem(
        _ text: String,
        languageCode: String,
        country: String?,
        rate: Float,
        configuration: TTSConfiguration,
        token: UUID
    ) {
        let base = TTSLocaleResolver.baseLanguage(languageCode)
        let resolvedLocale = TTSLocaleResolver.locale(for: languageCode, country: country)
        let preferred = configuration.preferredSystemVoices[resolvedLocale]
            ?? configuration.preferredSystemVoices[base]
        guard let voice = TTSLocaleResolver.bestVoice(for: languageCode, country: country, preferredIdentifier: preferred) else {
            if playbackToken == token {
                activeID = nil
                isSpeaking = false
                errorMessage = TTSError.unavailableVoice.localizedDescription
            }
            return
        }
        activatePlaybackSession()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = min(0.55, max(0.30, rate))
        utterance.prefersAssistiveTechnologySettings = false
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    private func playAudioData(_ data: Data, token: UUID) -> Bool {
        do {
            activatePlaybackSession()
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            player.prepareToPlay()
            guard player.play() else {
                deactivatePlaybackSession()
                return false
            }
            audioPlayer = player
            isSpeaking = true
            return true
        } catch {
            deactivatePlaybackSession()
            return false
        }
    }

    private func activatePlaybackSession() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        #endif
    }

    private func deactivatePlaybackSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

extension TTSService: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.audioPlayer == nil else { return }
            self.isSpeaking = false
            self.activeID = nil
            self.deactivatePlaybackSession()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.audioPlayer == nil else { return }
            self.isSpeaking = false
            self.activeID = nil
            self.deactivatePlaybackSession()
        }
    }
}

extension TTSService: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.audioPlayer === player else { return }
            self.audioPlayer = nil
            self.isSpeaking = false
            self.activeID = nil
            self.deactivatePlaybackSession()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        Task { @MainActor [weak self] in
            guard let self, self.audioPlayer === player else { return }
            self.audioPlayer = nil
            self.isSpeaking = false
            self.activeID = nil
            self.deactivatePlaybackSession()
        }
    }
}
