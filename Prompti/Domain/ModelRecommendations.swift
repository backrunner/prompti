import Foundation

/// Models with mandatory reasoning are kept in the catalog. They receive the
/// lowest supported effort instead of an invalid disable request.
enum ModelReasoningPolicy {
    static func requiresReasoning(_ model: String) -> Bool {
        let name = model.lowercased().split(separator: "/").last.map(String.init) ?? model.lowercased()
        let base = name.split(separator: ":").first.map(String.init) ?? name
        return base.hasPrefix("gemini-3-") || base.hasPrefix("gemini-3.")
            || base == "gemini-2.5-pro" || base.hasPrefix("gemini-2.5-pro-")
            || base == "glm-5.3-flash" || base.hasPrefix("glm-5.3-flash-")
            || base == "deepseek-r1" || base.hasPrefix("deepseek-r1-")
            || ["gpt-5", "gpt-5-mini", "gpt-5-nano"].contains(base)
            || base.hasPrefix("gpt-5-2025-") || base.hasPrefix("gpt-5-mini-2025-")
            || base.hasPrefix("gpt-5-nano-2025-")
    }

    static func effort(_ model: String) -> String {
        requiresReasoning(model) ? "low" : "none"
    }

    static func isLegacyNonReasoningOpenAI(_ model: String) -> Bool {
        // These older official models have no thinking mode and reject the
        // reasoning parameter. Unknown/custom models still get an explicit off.
        let name = model.lowercased()
        return name.hasPrefix("gpt-4") || name.hasPrefix("gpt-3.5") || name.hasPrefix("chatgpt-4o")
    }
}

struct ModelRecommendation: Codable, Identifiable, Sendable {
    let id: String
    let name: String
    var weeklyRequests: Int64? = nil
}

struct OpenRouterRecommendations: Codable, Sendable {
    let source: String
    let asOf: String
    let models: [ModelRecommendation]

    var sortedModels: [ModelRecommendation] {
        models.sorted {
            switch ($0.weeklyRequests, $1.weeklyRequests) {
            case let (lhs?, rhs?) where lhs != rhs: lhs > rhs
            case (_?, nil): true
            case (nil, _?): false
            default: $0.name < $1.name
            }
        }
    }
}

enum ModelRecommendations {
    static let openRouter: OpenRouterRecommendations = {
        guard let url = Bundle.main.url(forResource: "OpenRouterRecommendations", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(OpenRouterRecommendations.self, from: data) else {
            return OpenRouterRecommendations(source: "https://openrouter.ai/rankings", asOf: "",
                models: [.init(id: "openai/gpt-5.6-luna", name: "GPT-5.6 Luna")])
        }
        return OpenRouterRecommendations(source: snapshot.source, asOf: snapshot.asOf, models: snapshot.sortedModels)
    }()

    static let openAI: [ModelRecommendation] = [.init(id: "gpt-5.6-luna", name: "GPT-5.6 Luna")]
    static let gemini: [ModelRecommendation] = [
        .init(id: "gemini-3.8-flash", name: "Gemini 3.8 Flash"),
        .init(id: "gemini-3.5-flash-lite", name: "Gemini 3.5 Flash-Lite")
    ]
    static let deepSeek: [ModelRecommendation] = [.init(id: "deepseek-flash", name: "DeepSeek V4.1 Flash")]
    static let anthropic: [ModelRecommendation] = [.init(id: "claude-haiku-4-5-20251001", name: "Claude Haiku 4.5")]
    static let mlxIOS: [ModelRecommendation] = [
        .init(id: "mlx-community/Qwen3-1.7B-4bit", name: "Qwen3 1.7B (4-bit · ~1.1 GB · 6 GB+ RAM)"),
        .init(id: "mlx-community/gemma-3-1b-it-qat-4bit", name: "Gemma 3 1B (4-bit · ~0.7 GB · Ultra-light)"),
        .init(id: "mlx-community/gemma-4-e2b-it-4bit", name: "Gemma 4 E2B (4-bit · ~1.6 GB · 6 GB+ RAM)"),
        .init(id: "mlx-community/Qwen3-4B-4bit", name: "Qwen3 4B (4-bit · ~2.5 GB · 8 GB+ Pro/iPad)")
    ]
    static let mlxMac: [ModelRecommendation] = [
        .init(id: "mlx-community/Qwen3-8B-4bit", name: "Qwen3 8B (4-bit · 16 GB+ RAM)"),
        .init(id: "mlx-community/Qwen3-4B-4bit", name: "Qwen3 4B (4-bit · Fast · 8 GB+ RAM)"),
        .init(id: "mlx-community/gemma-4-e4b-it-4bit", name: "Gemma 4 E4B (4-bit · 16 GB+ RAM)"),
        .init(id: "mlx-community/Qwen3-30B-A3B-4bit", name: "Qwen3 30B-A3B MoE (4-bit · 24 GB+ RAM)"),
        .init(id: "mlx-community/Qwen3.8-27B-4bit", name: "Qwen3.8 27B (4-bit · 32 GB+ RAM)")
    ]
    static var mlx: [ModelRecommendation] {
        #if os(iOS)
        mlxIOS
        #else
        mlxMac
        #endif
    }
}

/// Setup shortcuts use the existing protocol adapters and credential scopes.
/// They are inferred from a saved configuration, never persisted as a new format.
enum ProviderPreset: String, CaseIterable, Identifiable {
    case apple, mlxLocal, localServer, openRouter, openAI, gemini, deepSeek, anthropic, compatible

    var id: String { rawValue }
    var title: String {
        switch self {
        case .apple: "Apple On-Device"
        case .mlxLocal: "MLX On-Device"
        case .localServer: "Local Server (Ollama / LM Studio)"
        case .openRouter: "OpenRouter"
        case .openAI: "OpenAI"
        case .gemini: "Google Gemini"
        case .deepSeek: "DeepSeek"
        case .anthropic: "Anthropic"
        case .compatible: "OpenAI Chat / Compatible"
        }
    }

    var kind: ProviderKind {
        switch self {
        case .apple: .apple
        case .mlxLocal: .mlxOnDevice
        case .localServer: .localServer
        case .openRouter: .openRouter
        case .openAI: .openAIResponses
        case .anthropic: .anthropic
        case .gemini, .deepSeek, .compatible: .openAIChat
        }
    }

    var baseURL: String {
        switch self {
        case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"
        case .deepSeek: "https://api.deepseek.com"
        default: kind.defaultBaseURL
        }
    }

    var models: [ModelRecommendation] {
        switch self {
        case .apple: []
        case .mlxLocal: ModelRecommendations.mlx
        case .localServer: []
        case .openRouter: ModelRecommendations.openRouter.models
        case .openAI: ModelRecommendations.openAI
        case .gemini: ModelRecommendations.gemini
        case .deepSeek: ModelRecommendations.deepSeek
        case .anthropic: ModelRecommendations.anthropic
        case .compatible: []
        }
    }

    var configuration: ProviderConfiguration {
        if self == .compatible {
            return ProviderConfiguration(kind: kind, baseURL: "", model: "")
        }
        if self == .localServer {
            return ProviderConfiguration(kind: .localServer, baseURL: ProviderKind.localServer.defaultBaseURL, model: "", structuredOutputSupport: .unknown)
        }
        return ProviderConfiguration(kind: kind, baseURL: baseURL, model: models.first?.id ?? kind.defaultModel,
            structuredOutputSupport: (self == .apple || self == .mlxLocal) ? .supported : .unknown)
    }

    static func matching(_ configuration: ProviderConfiguration) -> Self {
        switch configuration.kind {
        case .apple: return .apple
        case .mlxOnDevice: return .mlxLocal
        case .localServer: return .localServer
        case .openRouter: return .openRouter
        case .openAIResponses: return .openAI
        case .anthropic: return .anthropic
        case .openAIChat:
            // Only show vendor-specific shortcuts for their exact endpoint.
            let endpoint = configuration.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            if endpoint == Self.gemini.baseURL { return .gemini }
            if endpoint == Self.deepSeek.baseURL || endpoint == Self.deepSeek.baseURL + "/v1" { return .deepSeek }
            return .compatible
        }
    }

    static func models(for configuration: ProviderConfiguration) -> [ModelRecommendation] {
        if configuration.kind == .mlxOnDevice {
            return ModelRecommendations.mlx
        }
        if configuration.kind == .localServer {
            return []
        }
        let endpoint = configuration.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        if configuration.kind == .openAIResponses,
           !["https://api.openai.com", "https://api.openai.com/v1", "https://api.openai.com/v1/responses"].contains(endpoint) {
            return []
        }
        if configuration.kind == .anthropic,
           !["https://api.anthropic.com", "https://api.anthropic.com/v1", "https://api.anthropic.com/v1/messages"].contains(endpoint) {
            return []
        }
        if configuration.kind == .openAIChat,
           ["https://api.openai.com", "https://api.openai.com/v1", "https://api.openai.com/v1/chat/completions"].contains(endpoint) {
            return ModelRecommendations.openAI
        }
        return matching(configuration).models
    }
}
