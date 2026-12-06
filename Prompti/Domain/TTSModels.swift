import AVFoundation
import Foundation

enum TTSMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case system
    case openAICompatible

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "System voice"
        case .openAICompatible: "Neural / Custom TTS"
        }
    }
}

struct TTSConfiguration: Codable, Equatable, Sendable {
    var mode: TTSMode = .system
    var baseURL: String = "https://api.openai.com"
    var model: String = "gpt-4o-mini-tts"
    var voice: String = "alloy"
    /// Explicit opt-in for private local/LAN TTS servers (e.g. Kokoro-FastAPI,
    /// Speaches, or a Mac running local neural TTS). Public endpoints still
    /// enforce HTTPS and block private addresses.
    var allowLocalNetwork: Bool = false
    /// Automatically play the local's spoken prompt in multiple-choice exercises.
    var autoSpeakPrompt: Bool = false
    /// Maps language code (e.g. "ja", "en-GB") to an `AVSpeechSynthesisVoice.identifier`.
    var preferredSystemVoices: [String: String] = [:]

    var credentialScope: String {
        let url = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))
        let host = url?.host?.lowercased() ?? baseURL
        let port = url?.port.map { ":\($0)" } ?? ""
        let path = (url?.path ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "tts|\(url?.scheme?.lowercased() ?? "")://\(host)\(port)/\(path)"
    }
}

struct SystemVoiceOption: Identifiable, Hashable, Sendable {
    enum QualityTier: Int, Comparable, Sendable {
        case standard = 0
        case enhanced = 1
        case premium = 2

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

        var label: String {
            switch self {
            case .premium: "Premium"
            case .enhanced: "Enhanced"
            case .standard: "Standard"
            }
        }
    }

    let id: String
    let name: String
    let language: String
    let tier: QualityTier
}

/// Resolves destination-authentic BCP-47 locales and picks the highest-quality
/// installed Apple speech voice (`.premium` > `.enhanced` > `.default`).
enum TTSLocaleResolver {
    private static let countryRegionMap: [String: [String: String]] = [
        "en": [
            "United Kingdom": "en-GB",
            "Ireland": "en-IE",
            "Australia": "en-AU",
            "Canada": "en-CA",
            "Singapore": "en-SG",
            "United States": "en-US"
        ],
        "es": [
            "Spain": "es-ES",
            "Mexico": "es-MX",
            "Argentina": "es-MX",
            "Colombia": "es-MX",
            "Peru": "es-MX",
            "Chile": "es-MX",
            "Cuba": "es-MX",
            "Puerto Rico": "es-MX"
        ],
        "de": [
            "Germany": "de-DE",
            "Austria": "de-AT",
            "Switzerland": "de-CH"
        ]
    ]

    private static let defaultLocaleByLanguage: [String: String] = [
        "en": "en-US",
        "zh": "zh-CN",
        "zh-Hans": "zh-CN",
        "ja": "ja-JP",
        "ko": "ko-KR",
        "ru": "ru-RU",
        "de": "de-DE",
        "es": "es-ES"
    ]

    static func locale(for languageCode: String, country: String? = nil) -> String {
        if languageCode.contains("-") && languageCode != "zh-Hans" {
            return languageCode
        }
        let base = baseLanguage(languageCode)
        if let country, let regional = countryRegionMap[base]?[country] {
            return regional
        }
        return defaultLocaleByLanguage[languageCode] ?? defaultLocaleByLanguage[base] ?? languageCode
    }

    static func baseLanguage(_ code: String) -> String {
        if code.lowercased().hasPrefix("zh") { return "zh" }
        return code.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)?.lowercased() ?? code.lowercased()
    }

    static func availableVoices(for languageCode: String) -> [SystemVoiceOption] {
        let base = baseLanguage(languageCode)
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { baseLanguage($0.language) == base }
            .map { voice in
                SystemVoiceOption(
                    id: voice.identifier,
                    name: voice.name,
                    language: voice.language,
                    tier: qualityTier(for: voice.quality)
                )
            }
            .sorted { lhs, rhs in
                if lhs.tier != rhs.tier { return lhs.tier > rhs.tier }
                if lhs.language != rhs.language { return lhs.language < rhs.language }
                return lhs.name < rhs.name
            }
    }

    static func bestVoice(for languageCode: String, country: String? = nil, preferredIdentifier: String? = nil) -> AVSpeechSynthesisVoice? {
        let targetLocale = locale(for: languageCode, country: country)
        let voices = AVSpeechSynthesisVoice.speechVoices()

        if let preferredIdentifier,
           let preferred = voices.first(where: { $0.identifier == preferredIdentifier }) {
            return preferred
        }

        let normalizedTarget = targetLocale.lowercased()
        let base = baseLanguage(targetLocale)

        // 1. Exact regional match, highest installed quality first.
        let exactMatches = voices
            .filter { $0.language.lowercased() == normalizedTarget }
            .sorted { qualityTier(for: $0.quality) > qualityTier(for: $1.quality) }
        if let bestExact = exactMatches.first {
            return bestExact
        }

        // 2. Same base language, highest installed quality first.
        let languageMatches = voices
            .filter { baseLanguage($0.language) == base }
            .sorted { qualityTier(for: $0.quality) > qualityTier(for: $1.quality) }
        if let bestLanguage = languageMatches.first {
            return bestLanguage
        }

        // 3. System default fallback.
        return AVSpeechSynthesisVoice(language: targetLocale) ?? AVSpeechSynthesisVoice(language: languageCode)
    }

    private static func qualityTier(for quality: AVSpeechSynthesisVoiceQuality) -> SystemVoiceOption.QualityTier {
        switch quality {
        case .premium: .premium
        case .enhanced: .enhanced
        default: .standard
        }
    }
}
