import Foundation
import Darwin

struct QuestionBatchPayload: Codable, Sendable {
    var questions: [QuestionPayload]
}

struct QuestionPayload: Codable, Sendable {
    var type: String
    var prompt: String
    var options: [String]
    var correctAnswer: String
    var translation: String
    var explanation: String
    var sampleAnswer: String?
    var sceneID: String? = nil
    var cloze: ClozeContent? = nil
    var rubric: SpeechRubric? = nil
    var sourceFactIDs: [String]? = nil

    var question: GeneratedQuestion? {
        guard let kind = QuestionKind(rawValue: type) else { return nil }
        return GeneratedQuestion(
            kind: kind,
            prompt: prompt,
            options: options.map { QuestionOption(text: $0) },
            correctAnswer: correctAnswer,
            translation: translation,
            explanation: explanation,
            sampleAnswer: sampleAnswer,
            sceneID: sceneID, cloze: cloze, rubric: rubric, sourceFactIDs: sourceFactIDs
        )
    }
}

struct ReviewPayload: Codable, Sendable {
    var allowed: Bool
    var normalized: String?
    var reason: String
}

private struct StructuredJSONResult: Sendable {
    let data: Data
    let support: StructuredOutputSupport
}

/// Scoped to this client/job. A successful JSON fallback avoids repeating a
/// known unsupported schema request for every subsequent question and review.
private actor SchemaFallbackMemory {
    private var schemas = Set<String>()
    func contains(_ key: String) -> Bool { schemas.contains(key) }
    func remember(_ key: String) { schemas.insert(key) }
}

struct RemoteAIClient: QuestionProvider {
    let configuration: ProviderConfiguration
    let apiKey: String
    var transport: (@Sendable (URLRequest) async throws -> (Data, HTTPURLResponse))? = nil

    var usageSink: UsageSink? = nil
    var jobID: UUID? = nil
    private let fallbackMemory = SchemaFallbackMemory()

    func generate(_ request: TrainingRequest) async throws -> [GeneratedQuestion] {
        let prompt = try PromptBuilder.questionPrompt(request)
        let result = try await requestJSON(
            system: PromptBuilder.systemInstructions,
            user: prompt,
            schemaName: "prompti_question_batch",
            schema: Self.questionSchema(for: request.kinds),
            temperatureOverride: request.samplingTemperature
        )
        return try ResilientResponseDecoder.decodeQuestions(from: result.data, request: request)
    }

    func planScenarioBriefs(
        for request: TrainingRequest,
        slots: [SlotScenarioPlan],
        avoidOpenings: [String],
        avoidKeywords: [String]
    ) async -> [String] {
        guard !slots.isEmpty else { return [] }
        do {
            let prompt = PromptBuilder.scenarioOutlinePrompt(
                request,
                slots: slots,
                avoidOpenings: avoidOpenings,
                avoidKeywords: avoidKeywords
            )
            let result = try await ProviderDeadline.run(until: .now.advanced(by: .seconds(12))) {
                try await requestJSON(
                    system: PromptBuilder.systemInstructions,
                    user: prompt,
                    schemaName: "prompti_scenario_outline",
                    schema: Self.scenarioOutlineSchema,
                    temperatureOverride: 0.95
                )
            }
            return ResilientResponseDecoder.decodeScenarioBriefs(from: result.data)
        } catch {
            // Outline planning is an opportunistic diversity boost; never fail generation on timeout/error.
            return []
        }
    }

    func reviewScene(_ scene: String) async throws -> SceneReview {
        let result = try await requestJSON(
            system: PromptBuilder.systemInstructions,
            user: PromptBuilder.sceneReviewPrompt(scene),
            schemaName: "prompti_scene_review",
            schema: Self.reviewSchema
        )
        return try ResilientResponseDecoder.decodeSceneReview(from: result.data, fallbackScene: scene)
    }

    func reviewQuestions(_ questions: [GeneratedQuestion], request: TrainingRequest) async throws -> [QuestionReview] {
        let result = try await requestJSON(system: PromptBuilder.systemInstructions,
            user: PromptBuilder.qualityReviewPrompt(questions, request: request),
            schemaName: "prompti_question_review", schema: Self.qualityReviewSchema)
        return try ResilientResponseDecoder.decodeQuestionReviews(from: result.data)
    }

    func evaluateSpeech(_ question: GeneratedQuestion, transcript: String, languageCode: String,
                        explanationLanguage: ExplanationLanguage) async throws -> SemanticVerdict {
        let result = try await requestJSON(system: PromptBuilder.systemInstructions,
            user: PromptBuilder.speechEvaluationPrompt(question, transcript: transcript, languageCode: languageCode,
                                                       explanationLanguage: explanationLanguage),
            schemaName: "prompti_speech_evaluation", schema: Self.semanticSchema)
        return try ResilientResponseDecoder.decodeSemanticVerdict(from: result.data)
    }

    func probe() async throws -> StructuredOutputSupport {
        let result = try await requestJSON(
            system: PromptBuilder.systemInstructions,
            user: PromptBuilder.sceneReviewPrompt("hotel check-in"),
            schemaName: "prompti_capability_probe",
            schema: Self.reviewSchema
        )
        let review = try ResilientResponseDecoder.decodeSceneReview(from: result.data, fallbackScene: "hotel check-in")
        guard review.isAllowed else { throw GenerationError.malformedResponse }
        return result.support
    }

    private func requestJSON(
        system: String,
        user: String,
        schemaName: String,
        schema: [String: Any],
        temperatureOverride: Double? = nil
    ) async throws -> StructuredJSONResult {
        let endpoint = try endpointURL()
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = ["prompti_question_batch", "prompti_question_review"].contains(schemaName) ? 120 : 45
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let schemaKey = schemaName + String(decoding: try JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]), as: UTF8.self)
        let learnedFallback = await fallbackMemory.contains(schemaKey)
        let usesSchema = configuration.structuredOutputSupport != .unsupported && !learnedFallback
        let primaryBody: [String: Any]
        let fallbackBody: [String: Any]?
        let primaryUsesStructuredOutputs: Bool
        switch configuration.kind {
        case .openAIResponses:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            primaryUsesStructuredOutputs = usesSchema
            primaryBody = try responsesBody(
                system: system,
                user: user,
                schemaName: schemaName,
                schema: schema,
                usesStructuredOutputs: primaryUsesStructuredOutputs,
                temperatureOverride: temperatureOverride
            )
            fallbackBody = primaryUsesStructuredOutputs
                ? try responsesBody(
                    system: system,
                    user: user,
                    schemaName: schemaName,
                    schema: schema,
                    usesStructuredOutputs: false,
                    temperatureOverride: temperatureOverride
                )
                : nil
        case .openAIChat, .openRouter, .localServer:
            if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            primaryUsesStructuredOutputs = usesSchema
            primaryBody = try chatBody(
                system: system,
                user: user,
                schemaName: schemaName,
                schema: schema,
                usesStructuredOutputs: primaryUsesStructuredOutputs,
                temperatureOverride: temperatureOverride
            )
            fallbackBody = primaryUsesStructuredOutputs
                ? try chatBody(
                    system: system,
                    user: user,
                    schemaName: schemaName,
                    schema: schema,
                    usesStructuredOutputs: false,
                    temperatureOverride: temperatureOverride
                )
                : nil
        case .anthropic:
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            primaryUsesStructuredOutputs = false
            primaryBody = [
                "model": configuration.model,
                "max_tokens": Self.outputLimit(for: schemaName),
                "temperature": Self.targetTemperature(for: schemaName, override: temperatureOverride),
                // No recommended Anthropic model requires reasoning. Keep
                // this protocol on its explicit disabled form because the
                // Messages API does not use OpenAI's effort field.
                "thinking": ["type": "disabled"],
                "system": system,
                "messages": [["role": "user", "content": try Self.schemaPrompt(user, schema: schema)]]
            ]
            fallbackBody = nil
        case .apple, .mlxOnDevice:
            throw GenerationError.unsupportedProvider
        }

        let primaryResponse = try await perform(request, body: primaryBody, operation: schemaName)
        if (200..<300).contains(primaryResponse.statusCode) {
            return StructuredJSONResult(
                data: try outputData(from: primaryResponse.data),
                support: primaryUsesStructuredOutputs ? .supported : .unsupported
            )
        }

        if primaryUsesStructuredOutputs,
           allowsSchemaFallback(status: primaryResponse.statusCode, data: primaryResponse.data),
           let fallbackBody {
            let fallbackResponse = try await perform(request, body: fallbackBody, operation: schemaName + ".fallback")
            try validateStatus(fallbackResponse.statusCode, data: fallbackResponse.data)
            let data = try outputData(from: fallbackResponse.data)
            await fallbackMemory.remember(schemaKey)
            return StructuredJSONResult(data: data, support: .unsupported)
        }

        try validateStatus(primaryResponse.statusCode, data: primaryResponse.data)
        throw GenerationError.malformedResponse
    }

    private func allowsSchemaFallback(status: Int, data: Data) -> Bool {
        if [400, 422].contains(status) { return true }
        // OpenRouter can return 404 when parameter-aware routing has no
        // schema-capable endpoint. A missing model must still remain a 404.
        guard status == 404,
              configuration.kind == .openRouter || URL(string: configuration.baseURL)?.host == "openrouter.ai",
              let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let error = body["error"] as? [String: Any],
              let message = (error["message"] as? String)?.lowercased() else { return false }
        return message.contains("no endpoints") && message.contains("support") && message.contains("parameters")
    }

    private func perform(_ request: URLRequest, body: [String: Any], operation: String) async throws -> (data: Data, statusCode: Int) {
        var request = request
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        var usage = ModelUsage(jobID: jobID, provider: configuration.kind.rawValue, model: configuration.model, operation: operation)
        await usageSink?(usage)
        do {
            let data: Data
            let http: HTTPURLResponse
            if let transport {
                (data, http) = try await transport(request)
            } else {
                // One bounded short backoff for transient rate limits (429 with
                // non-quota code) or temporary gateway overload (502/503/529)
                // keeps live remote sessions smooth without masking auth/quota errors.
                let first = try await Self.response(for: request, timeout: request.timeoutInterval)
                if operation != "prompti_capability_probe",
                   Self.isTransientRetryableStatus(first.1.statusCode, data: first.0) {
                    let delay = Self.retryAfterSeconds(from: first.1)
                    try await Task.sleep(for: .seconds(delay))
                    try Task.checkCancellation()
                    (data, http) = try await Self.response(for: request, timeout: request.timeoutInterval)
                } else {
                    (data, http) = first
                }
            }
            usage.complete(data: data, statusCode: http.statusCode)
            await usageSink?(usage)
            try Task.checkCancellation()
            guard data.count <= 2_000_000 else { throw GenerationError.malformedResponse }
            return (data, http.statusCode)
        } catch {
            usage.status = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled ? "cancelled" : "failed"
            await usageSink?(usage)
            guard let error = error as? URLError else { throw error }
            if Task.isCancelled || error.code == .cancelled { throw CancellationError() }
            if error.code == .timedOut { throw GenerationError.timedOut }
            throw GenerationError.networkUnavailable
        }
    }

    /// Reuses ephemeral HTTP/2 + TLS connections across concurrent and sequential
    /// generation/review calls while keeping cookies, caches, and redirects disabled.
    static func response(for request: URLRequest, timeout: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        let session = ProviderHTTPPool.session(forTimeout: timeout)
        return try await streamResponse(for: request, session: session)
    }

    static func response(for request: URLRequest, configuration: URLSessionConfiguration) async throws -> (Data, HTTPURLResponse) {
        let session = URLSession(configuration: configuration, delegate: ProviderRedirectPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await streamResponse(for: request, session: session)
    }

    private static func streamResponse(for request: URLRequest, session: URLSession) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse,
              response.expectedContentLength <= 2_000_000 else { throw GenerationError.malformedResponse }
        var buffer = Data()
        for try await byte in bytes {
            guard buffer.count < 2_000_000 else { throw GenerationError.malformedResponse }
            buffer.append(byte)
        }
        return (buffer, response)
    }

    func validateStatus(_ statusCode: Int, data: Data = Data()) throws {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let error = object?["error"] as? [String: Any]
        let code = error?["code"] as? String ?? error?["type"] as? String
        switch statusCode {
        case 200..<300: return
        case 300..<400: throw GenerationError.invalidEndpoint
        case 402: throw GenerationError.insufficientCredit
        case 401: throw GenerationError.invalidCredential
        case 403: throw GenerationError.permissionDenied
        case 404: throw GenerationError.modelNotFound
        case 408, 504: throw GenerationError.timedOut
        case 429:
            if code == "insufficient_quota" || code == "quota_exceeded" { throw GenerationError.insufficientCredit }
            throw GenerationError.rateLimited
        case 500...599: throw GenerationError.providerUnavailable
        default: throw GenerationError.malformedResponse
        }
    }

    private func outputData(from data: Data) throws -> Data {
        let text = try extractText(from: data)
        guard let output = stripCodeFence(text).data(using: .utf8) else { throw GenerationError.malformedResponse }
        return output
    }

    func endpointURL() throws -> URL {
        guard configuration.kind != .openRouter || configuration.baseURL == ProviderKind.openRouter.defaultBaseURL,
              var base = URL(string: configuration.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = base.scheme?.lowercased(),
              let host = base.host?.lowercased(),
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil else {
            throw GenerationError.invalidEndpoint
        }

        if configuration.kind == .localServer {
            // Explicit private/local provider: permit http/https on localhost,
            // .local, or RFC1918 LAN addresses while still refusing public HTTP.
            if Self.isPrivateHost(host) {
                guard scheme == "http" || scheme == "https" else { throw GenerationError.invalidEndpoint }
            } else {
                guard scheme == "https" else { throw GenerationError.invalidEndpoint }
            }
        } else {
            // Public BYOK providers strictly enforce HTTPS and block private hosts.
            guard scheme == "https", !Self.isPrivateHost(host) else { throw GenerationError.invalidEndpoint }
        }

        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        components.path = base.path.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        guard let normalizedBase = components.url else { throw GenerationError.invalidEndpoint }
        base = normalizedBase
        let route: String
        switch configuration.kind {
        case .openAIResponses: route = "responses"
        case .openAIChat, .openRouter, .localServer: route = "chat/completions"
        case .anthropic: route = "messages"
        case .apple, .mlxOnDevice: throw GenerationError.unsupportedProvider
        }
        if base.path.hasSuffix("/v1") {
            return base.appending(path: route)
        }
        let normalizedPath = base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if normalizedPath.hasSuffix("/\(route)") {
            return base
        }
        return base.appending(path: "v1").appending(path: route)
    }

    static func isPrivateHost(_ input: String) -> Bool {
        let host = input.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if host.isEmpty || host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local")
            || !host.contains(".") && !host.contains(":") || host.contains("%") { return true }
        var ipv4 = in_addr()
        if inet_aton(host, &ipv4) == 1 {
            let address = UInt32(bigEndian: ipv4.s_addr)
            let first = address >> 24
            let second = (address >> 16) & 255
            return first == 0 || first == 10 || first == 127 || first >= 224
                || (first == 100 && (64...127).contains(second))
                || (first == 169 && second == 254)
                || (first == 172 && (16...31).contains(second))
                || (first == 192 && (second == 168 || second == 0))
                || (first == 198 && (18...19).contains(second))
        }
        if host.contains(":") {
            var ipv6 = in6_addr()
            guard inet_pton(AF_INET6, host, &ipv6) == 1 else { return true }
            let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
            // Permit ordinary global unicast only; this also excludes mapped
            // IPv4, ULA, loopback, link-local and multicast addresses.
            return bytes[0] & 0xe0 != 0x20
        }
        return false
    }

    private static func outputLimit(for schemaName: String) -> Int {
        schemaName == "prompti_question_batch" ? 4_000 : 2_000
    }

    private static func isCreativeOperation(_ schemaName: String) -> Bool {
        schemaName == "prompti_question_batch" || schemaName == "prompti_scenario_outline"
    }

    private static func targetTemperature(for schemaName: String, override: Double?) -> Double {
        let defaultValue = isCreativeOperation(schemaName) ? 0.85 : 0.1
        return min(1.0, max(0.0, override ?? defaultValue))
    }

    private static func schemaPrompt(_ user: String, schema: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys])
        guard let json = String(data: data, encoding: .utf8) else { throw GenerationError.malformedResponse }
        return user + "\nReturn only a JSON object matching this JSON Schema:\n" + json
    }

    func chatBody(
        system: String,
        user: String,
        schemaName: String,
        schema: [String: Any],
        usesStructuredOutputs: Bool,
        temperatureOverride: Double? = nil
    ) throws -> [String: Any] {
        var result: [String: Any] = [
            "model": configuration.model,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": usesStructuredOutputs ? user : try Self.schemaPrompt(user, schema: schema)]
            ]
        ]
        if URL(string: configuration.baseURL)?.host?.lowercased() == "api.openai.com" {
            result["store"] = false
            result["max_completion_tokens"] = Self.outputLimit(for: schemaName)
        } else {
            result["max_tokens"] = Self.outputLimit(for: schemaName)
        }
        let host = URL(string: configuration.baseURL)?.host?.lowercased()
        let creative = Self.isCreativeOperation(schemaName)
        let temperature = Self.targetTemperature(for: schemaName, override: temperatureOverride)

        // Apply the same reasoning policy to every operation and JSON
        // fallback: disable it where supported, otherwise use the lowest
        // supported effort for models that require it.
        if configuration.kind == .localServer {
            // Local runtimes (Ollama, LM Studio, llama.cpp, MLX-LM) often reject
            // cloud-specific reasoning parameters; omit them for maximum compatibility.
            result["temperature"] = temperature
            if creative { result["presence_penalty"] = 0.45 }
        } else if configuration.kind == .openRouter || host == "openrouter.ai" {
            result["provider"] = ["require_parameters": true, "sort": "latency"]
            result["reasoning"] = ModelReasoningPolicy.requiresReasoning(configuration.model)
                ? ["effort": "low"] : ["enabled": false]
            if !ModelReasoningPolicy.requiresReasoning(configuration.model) {
                // Omit presence_penalty on OpenRouter so `require_parameters: true`
                // never narrows away fast endpoints that don't advertise penalty support.
                result["temperature"] = temperature
            }
        } else if host == "api.deepseek.com" {
            result["thinking"] = ModelReasoningPolicy.requiresReasoning(configuration.model)
                ? ["type": "enabled"] : ["type": "disabled"]
            // DeepSeek Chat accepts low/high/max, not OpenAI's "none".
            // The thinking toggle alone disables optional reasoning.
            if ModelReasoningPolicy.requiresReasoning(configuration.model) {
                result["reasoning_effort"] = "low"
            } else {
                result["temperature"] = temperature
                if creative { result["presence_penalty"] = 0.45 }
            }
        } else if host != "api.openai.com" || !ModelReasoningPolicy.isLegacyNonReasoningOpenAI(configuration.model) {
            // Gemini's OpenAI-compatible API also maps none to thinking off.
            result["reasoning_effort"] = ModelReasoningPolicy.effort(configuration.model)
            if !ModelReasoningPolicy.requiresReasoning(configuration.model) {
                result["temperature"] = temperature
            }
        } else {
            result["temperature"] = temperature
            if creative { result["presence_penalty"] = 0.45 }
        }
        if usesStructuredOutputs {
            result["response_format"] = [
                "type": "json_schema",
                "json_schema": ["name": schemaName, "strict": true, "schema": schema]
            ]
        } else {
            result["response_format"] = ["type": "json_object"]
        }
        return result
    }

    func responsesBody(
        system: String,
        user: String,
        schemaName: String,
        schema: [String: Any],
        usesStructuredOutputs: Bool,
        temperatureOverride: Double? = nil
    ) throws -> [String: Any] {
        var result: [String: Any] = [
            "model": configuration.model,
            "store": false,
            "instructions": system,
            "input": usesStructuredOutputs ? user : try Self.schemaPrompt(user, schema: schema),
            "max_output_tokens": Self.outputLimit(for: schemaName),
            "text": [
                "format": usesStructuredOutputs
                    ? ["type": "json_schema", "name": schemaName, "strict": true, "schema": schema]
                    : ["type": "json_object"]
            ]
        ]
        let isLegacyNonReasoning = ModelReasoningPolicy.isLegacyNonReasoningOpenAI(configuration.model)
        let effort = ModelReasoningPolicy.effort(configuration.model)
        if URL(string: configuration.baseURL)?.host?.lowercased() != "api.openai.com" || !isLegacyNonReasoning {
            result["reasoning"] = ["effort": effort]
        }
        if isLegacyNonReasoning || effort == "none" {
            result["temperature"] = Self.targetTemperature(for: schemaName, override: temperatureOverride)
        }
        return result
    }

    func extractText(from data: Data) throws -> String {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw GenerationError.malformedResponse
        }
        switch configuration.kind {
        case .openAIResponses:
            if object["status"] as? String == "incomplete" { throw GenerationError.truncatedOutput }
            if object["status"] as? String == "failed" { throw GenerationError.providerUnavailable }
            if let direct = object["output_text"] as? String { return direct }
            guard let output = object["output"] as? [[String: Any]] else { throw GenerationError.malformedResponse }
            for item in output {
                guard let content = item["content"] as? [[String: Any]] else { continue }
                if content.contains(where: { $0["type"] as? String == "refusal" }) { throw GenerationError.refused }
                if let text = content.first(where: { ($0["type"] as? String) == "output_text" })?["text"] as? String {
                    return text
                }
            }
        case .openAIChat, .openRouter, .localServer:
            if let choices = object["choices"] as? [[String: Any]] {
                if choices.first?["finish_reason"] as? String == "length" { throw GenerationError.truncatedOutput }
                if choices.first?["finish_reason"] as? String == "content_filter" { throw GenerationError.refused }
                if let message = choices.first?["message"] as? [String: Any],
                   let refusal = message["refusal"] as? String, !refusal.isEmpty { throw GenerationError.refused }
            }
            if let choices = object["choices"] as? [[String: Any]],
               let message = choices.first?["message"] as? [String: Any],
               let content = message["content"] as? String { return content }
        case .anthropic:
            if object["stop_reason"] as? String == "max_tokens" { throw GenerationError.truncatedOutput }
            if object["stop_reason"] as? String == "refusal" { throw GenerationError.refused }
            if let content = object["content"] as? [[String: Any]],
               let text = content.first(where: { ($0["type"] as? String) == "text" })?["text"] as? String { return text }
        case .apple, .mlxOnDevice: break
        }
        throw GenerationError.malformedResponse
    }

    static func isTransientRetryableStatus(_ statusCode: Int, data: Data) -> Bool {
        if [502, 503, 529].contains(statusCode) { return true }
        guard statusCode == 429 else { return false }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let error = object?["error"] as? [String: Any]
        let code = error?["code"] as? String ?? error?["type"] as? String
        return code != "insufficient_quota" && code != "quota_exceeded"
    }

    static func retryAfterSeconds(from response: HTTPURLResponse) -> Double {
        if let header = response.value(forHTTPHeaderField: "Retry-After"),
           let parsed = Double(header.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsed.isFinite, parsed > 0 {
            return min(4.0, max(0.5, parsed))
        }
        return 1.5
    }

    static func stripThinkingAndFence(_ text: String) -> String {
        var result = text
        // Local/remote reasoning models may emit <think>...</think> blocks before JSON.
        result = result.replacingOccurrences(of: #"<think>[\s\S]*?</think>"#, with: "", options: .regularExpression)
        // Guard against an unclosed <think> tag if valid JSON still follows.
        if let thinkStart = result.range(of: "<think>"), let brace = result.range(of: "{", range: thinkStart.upperBound..<result.endIndex) {
            result = String(result[brace.lowerBound...])
        }
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.hasPrefix("```") {
            result = result.replacingOccurrences(of: #"^```[a-zA-Z]*\s*"#, with: "", options: .regularExpression)
            result = result.replacingOccurrences(of: #"\s*```$"#, with: "", options: .regularExpression)
        }
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        // Extract outer JSON object or array if brief conversational chatter wrapped it.
        if !result.hasPrefix("{") && !result.hasPrefix("[") {
            let objStart = result.firstIndex(of: "{")
            let arrStart = result.firstIndex(of: "[")
            if let start = [objStart, arrStart].compactMap({ $0 }).min() {
                let closer: Character = result[start] == "{" ? "}" : "]"
                if let end = result.lastIndex(of: closer), end >= start {
                    result = String(result[start...end])
                }
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func stripCodeFence(_ text: String) -> String {
        Self.stripThinkingAndFence(text)
    }

    private static var stringArray: [String: Any] { ["type": "array", "items": ["type": "string"]] }
    private static func object(_ properties: [String: Any]) -> [String: Any] {
        ["type": "object", "additionalProperties": false, "properties": properties, "required": properties.keys.sorted()]
    }
    private static func nullable(_ schema: [String: Any]) -> [String: Any] {
        ["anyOf": [schema, ["type": "null"]]]
    }
    private static var clozeSchema: [String: Any] {
        object(["segments": stringArray, "blanks": ["type": "array", "items": object([
            "id": ["type": "string"], "options": stringArray, "correctAnswer": ["type": "string"]])]])
    }
    private static var rubricSchema: [String: Any] {
        object(["intent": ["type": "string"], "requiredDetails": stringArray, "acceptableVariations": stringArray])
    }
    private static var qualityReviewSchema: [String: Any] {
        var fields: [String: Any] = ["questionID": ["type": "string"], "reason": ["type": "string"]]
        for key in ["safe", "language", "scene", "natural", "answer", "difficulty"] { fields[key] = ["type": "boolean"] }
        return object(["decisions": ["type": "array", "items": object(fields)]])
    }
    private static var semanticSchema: [String: Any] {
        object(["result": ["type": "string", "enum": ["correct", "incorrect", "undetermined"]], "feedback": ["type": "string"]])
    }

    static var scenarioOutlineSchema: [String: Any] {
        [
            "type": "object",
            "additionalProperties": false,
            "properties": [
                "briefs": Self.stringArray
            ],
            "required": ["briefs"]
        ]
    }

    private static var reviewSchema: [String: Any] {
        [
            "type": "object",
            "additionalProperties": false,
            "properties": [
                "allowed": ["type": "boolean"],
                "normalized": ["type": ["string", "null"]],
                "reason": ["type": "string"]
            ],
            "required": ["allowed", "normalized", "reason"]
        ]
    }

    static func questionSchema(for kinds: Set<QuestionKind>) -> [String: Any] {
        [
            "type": "object",
            "additionalProperties": false,
            "properties": [
                "questions": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "additionalProperties": false,
                        "properties": [
                            "type": ["type": "string", "enum": kinds.map(\.rawValue).sorted()],
                            "prompt": ["type": "string"],
                            "options": ["type": "array", "items": ["type": "string"]],
                            "correctAnswer": ["type": "string"],
                            "translation": ["type": "string"],
                            "explanation": ["type": "string"],
                            "sampleAnswer": kinds.contains(.spoken) ? ["type": ["string", "null"]] : ["type": "null"],
                            "sceneID": ["type": "string"],
                            "cloze": kinds.contains(.cloze) ? Self.nullable(Self.clozeSchema) : ["type": "null"],
                            "rubric": kinds.contains(.spoken) ? Self.nullable(Self.rubricSchema) : ["type": "null"],
                            "sourceFactIDs": Self.stringArray
                        ],
                        "required": ["type", "prompt", "options", "correctAnswer", "translation", "explanation", "sampleAnswer", "sceneID", "cloze", "rubric", "sourceFactIDs"]
                    ]
                ]
            ],
            "required": ["questions"]
        ]
    }
}

/// Shared ephemeral URLSession pool keyed by timeout bucket so concurrent and
/// sequential generation/review requests reuse warm TLS and HTTP/2 connections
/// without persisting cookies, caches, or following redirects.
private enum ProviderHTTPPool {
    private static let redirectPolicy = ProviderRedirectPolicy()
    private static let shortSession = makeSession(timeout: 30)
    private static let standardSession = makeSession(timeout: 45)
    private static let longSession = makeSession(timeout: 120)

    static func session(forTimeout timeout: TimeInterval) -> URLSession {
        if timeout <= 30 { return shortSession }
        if timeout <= 45 { return standardSession }
        return longSession
    }

    private static func makeSession(timeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        return URLSession(configuration: configuration, delegate: redirectPolicy, delegateQueue: nil)
    }
}

/// Provider credentials must never follow an HTTP redirect to another endpoint.
final class ProviderRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
