import Foundation

struct DiscoveredLocalServer: Identifiable, Hashable, Sendable {
    var id: String { baseURL }
    let name: String
    let baseURL: String
    let models: [String]
}

/// Discovers locally running OpenAI-compatible inference servers (Ollama,
/// LM Studio, MLX-LM Server, llama.cpp server) and lists their installed models
/// so users get one-click private deployment without typing URLs or API keys.
enum LocalServerDiscovery {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private struct Candidate: Sendable {
        let name: String
        let baseURL: String
        let modelListPath: String
        let isOllamaTags: Bool
    }

    private static let candidates: [Candidate] = [
        Candidate(name: "Ollama", baseURL: "http://127.0.0.1:11434", modelListPath: "/api/tags", isOllamaTags: true),
        Candidate(name: "LM Studio", baseURL: "http://127.0.0.1:1234", modelListPath: "/v1/models", isOllamaTags: false),
        Candidate(name: "MLX-LM / llama.cpp", baseURL: "http://127.0.0.1:8080", modelListPath: "/v1/models", isOllamaTags: false)
    ]

    static func scan(transport: Transport? = nil) async -> [DiscoveredLocalServer] {
        await withTaskGroup(of: DiscoveredLocalServer?.self) { group in
            for candidate in candidates {
                group.addTask {
                    guard let url = URL(string: candidate.baseURL + candidate.modelListPath) else { return nil }
                    var request = URLRequest(url: url)
                    request.timeoutInterval = 1.8
                    guard let (data, response) = try? await perform(request, transport: transport),
                          (200..<300).contains(response.statusCode) else { return nil }
                    let models = candidate.isOllamaTags ? parseOllamaTags(data) : parseOpenAIModels(data)
                    return DiscoveredLocalServer(name: candidate.name, baseURL: candidate.baseURL, models: models)
                }
            }
            var found: [DiscoveredLocalServer] = []
            for await server in group {
                if let server { found.append(server) }
            }
            return found.sorted { $0.name < $1.name }
        }
    }

    static func fetchModels(baseURL: String, apiKey: String? = nil, transport: Transport? = nil) async throws -> [String] {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        guard let base = URL(string: trimmed),
              let scheme = base.scheme?.lowercased(),
              let host = base.host?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw GenerationError.invalidEndpoint
        }
        if !RemoteAIClient.isPrivateHost(host), scheme != "https" {
            throw GenerationError.invalidEndpoint
        }

        // Try Ollama `/api/tags` first if default Ollama port, then `/v1/models`.
        let probes: [(URL, Bool)] = [
            (base.path.hasSuffix("/v1") ? base.appending(path: "models") : base.appending(path: "v1/models"), false),
            (base.appending(path: "api/tags"), true)
        ]
        for (url, isOllama) in probes {
            var request = URLRequest(url: url)
            request.timeoutInterval = 3
            if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            if let (data, response) = try? await perform(request, transport: transport),
               (200..<300).contains(response.statusCode) {
                let models = isOllama ? parseOllamaTags(data) : parseOpenAIModels(data)
                if !models.isEmpty { return models }
            }
        }
        return []
    }

    static func parseOllamaTags(_ data: Data) -> [String] {
        struct Response: Decodable {
            struct Model: Decodable { let name: String }
            let models: [Model]
        }
        return ((try? JSONDecoder().decode(Response.self, from: data))?.models.map(\.name) ?? []).sorted()
    }

    static func parseOpenAIModels(_ data: Data) -> [String] {
        struct Response: Decodable {
            struct Model: Decodable { let id: String }
            let data: [Model]
        }
        return ((try? JSONDecoder().decode(Response.self, from: data))?.data.map(\.id) ?? []).sorted()
    }

    private static func perform(_ request: URLRequest, transport: Transport?) async throws -> (Data, HTTPURLResponse) {
        if let transport { return try await transport(request) }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = request.timeoutInterval
        config.timeoutIntervalForResource = request.timeoutInterval
        return try await RemoteAIClient.response(for: request, configuration: config)
    }
}
