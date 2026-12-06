import SwiftUI

/// Shared by setup and settings. A connection is only ready after this exact
/// provider/model/credential combination has completed the capability probe.
struct ModelConnectionView: View {
    @Binding var provider: ProviderConfiguration
    @Binding var apiKey: String
    @Binding var isBusy: Bool
    @Binding var isVerified: Bool
    let languageCode: String

    @Environment(AppDependencies.self) private var dependencies
    @FocusState private var keyIsFocused: Bool
    @State private var status: String?
    @State private var connectionTask: Task<Void, Never>?
    @State private var isEnteringModel = false
    @State private var discoveredServers: [DiscoveredLocalServer] = []
    @State private var isScanningLocal = false

    private var appleStatus: AppleModelStatus { AppleModelCapability.status(for: languageCode) }
    private var hasCredential: Bool {
        if !provider.kind.requiresAPIKey { return true }
        return apiKey.isEmpty
            ? dependencies.secureStore.readAPIKey(for: provider) != nil
            : !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var recommendations: [ModelRecommendation] { ProviderPreset.models(for: provider) }
    private var needsEndpointField: Bool {
        ProviderPreset.matching(provider) == .compatible || ProviderPreset.matching(provider) == .localServer || recommendations.isEmpty
    }
    private var needsModelField: Bool {
        isEnteringModel || (!recommendations.contains { $0.id == provider.model })
    }
    private var canConnect: Bool {
        if provider.kind == .mlxOnDevice {
            return MLXModelManager.isSupportedOnThisPlatform && !provider.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return hasCredential && !provider.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !provider.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var availablePresets: [ProviderPreset] {
        ProviderPreset.allCases.filter { preset in
            if preset == .apple { return appleStatus == .available }
            if preset == .mlxLocal { return MLXModelManager.isSupportedOnThisPlatform }
            return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Picker("Connection", selection: presetSelection) {
                ForEach(availablePresets) { preset in
                    Text(LocalizedStringKey(preset.title)).tag(preset)
                }
            }
            .pickerStyle(.menu)
            .disabled(isBusy)
            .accessibilityIdentifier("model.provider")

            if provider.kind == .apple {
                Label("Private and on-device", systemImage: "apple.intelligence")
                    .font(.headline)
                Text("Exercises are generated on this device. Prompti still checks every question before showing it.")
                    .font(.footnote).foregroundStyle(Color.promptMuted)
            } else if provider.kind == .mlxOnDevice {
                mlxLocalControls
            } else if provider.kind == .localServer {
                localServerControls
            } else {
                apiKeyControls
            }

            if !provider.kind.isOnDevice && provider.kind != .localServer {
                Text("Your provider processes exercise data and may charge for usage.")
                    .font(.footnote).foregroundStyle(Color.promptMuted)
            }
        }
        .onChange(of: provider.model) { _, _ in invalidate() }
        .onChange(of: provider.baseURL) { _, _ in apiKey = ""; invalidate() }
        .onChange(of: apiKey) { _, _ in invalidate() }
        .onDisappear { connectionTask?.cancel() }
    }

    private var mlxLocalControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Private Apple Silicon MLX", systemImage: "cpu")
                .font(.headline)
            if !recommendations.isEmpty { modelSelector }
            if needsModelField {
                TextField("Hugging Face MLX model ID", text: $provider.model)
                    .modifier(PromptiCredentialFieldModifier())
                    .accessibilityIdentifier("model.customID")
            }

            if dependencies.mlx.isLoading {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: dependencies.mlx.downloadProgress)
                        .tint(.promptAction)
                    Text("Downloading & loading model weights locally…")
                        .font(.caption)
                        .foregroundStyle(Color.promptMuted)
                }
            }

            HStack(spacing: 12) {
                Button {
                    loadAndVerifyMLX()
                } label: {
                    Label(
                        dependencies.mlx.loadedModelID == provider.model ? "Model loaded" : "Download & load model",
                        systemImage: dependencies.mlx.loadedModelID == provider.model ? "checkmark.circle.fill" : "arrow.down.circle"
                    )
                }
                .buttonStyle(CompactGlassButtonStyle())
                .disabled(isBusy || dependencies.mlx.isLoading || !canConnect)
                .accessibilityIdentifier("model.connect")

                if dependencies.mlx.loadedModelID != nil {
                    Button("Unload") {
                        Task {
                            await dependencies.mlx.unload()
                            isVerified = false
                        }
                    }
                    .font(.footnote)
                }

                Button("Clear downloaded weights") {
                    Task {
                        await dependencies.mlx.clearDownloadedModels()
                        isVerified = false
                        status = String(localized: "Downloaded MLX model cache cleared from this device.")
                    }
                }
                .font(.footnote)
            }

            if let status {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(Color.promptError)
                    .accessibilityIdentifier("model.status")
            }

            Text("Downloads quantized open-weight models on demand over the network (never bundled in the app) and runs locally on Apple Silicon with grammar-constrained JSON output. Device memory: \(MLXModelManager.deviceMemoryGB) GB.")
                .font(.footnote)
                .foregroundStyle(Color.promptMuted)
        }
    }

    private var localServerControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Private local / LAN server", systemImage: "server.rack")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    Task { await scanLocalServers() }
                } label: {
                    if isScanningLocal {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Scan local servers", systemImage: "antenna.radiowaves.left.and.right")
                    }
                }
                .buttonStyle(CompactGlassButtonStyle())
                .disabled(isBusy || isScanningLocal)
                .accessibilityIdentifier("model.scanLocal")
            }

            if !discoveredServers.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(discoveredServers) { server in
                        Menu {
                            if server.models.isEmpty {
                                Button("Use \(server.baseURL)") {
                                    provider.baseURL = server.baseURL
                                }
                            } else {
                                ForEach(server.models, id: \.self) { modelID in
                                    Button(modelID) {
                                        provider.baseURL = server.baseURL
                                        provider.model = modelID
                                        isEnteringModel = false
                                    }
                                }
                            }
                        } label: {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Color.promptSuccess)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(server.name).font(.subheadline.weight(.semibold))
                                    Text(server.models.isEmpty ? server.baseURL : "\(server.models.count) models · \(server.baseURL)")
                                        .font(.caption)
                                        .foregroundStyle(Color.promptMuted)
                                }
                                Spacer()
                                Image(systemName: "chevron.up.chevron.down").font(.caption)
                            }
                            .padding(12)
                            .background(Color.promptSurfaceRaised, in: .rect(cornerRadius: PromptiRadius.compact))
                        }
                        .foregroundStyle(Color.promptText)
                    }
                }
            }

            endpointField
            TextField("Model ID (e.g. qwen3:14b)", text: $provider.model)
                .modifier(PromptiCredentialFieldModifier())
                .accessibilityIdentifier("model.customID")
            SecureField("Optional API key (leave blank for Ollama / LM Studio)", text: $apiKey)
                .modifier(PromptiCredentialFieldModifier())
                .accessibilityIdentifier("model.apiKey")

            PromptiConnectionTestRow(isBusy: isBusy, isVerified: isVerified,
                canTest: canConnect, error: status,
                actionID: "model.connect", statusID: "model.status", action: connect)

            Text("Connect to Ollama, LM Studio, MLX-LM Server, or a private Mac on your local network. Public endpoints still require HTTPS.")
                .font(.footnote)
                .foregroundStyle(Color.promptMuted)
        }
        .promptiNoAutocapitalization()
        .autocorrectionDisabled()
        .disabled(isBusy)
    }

    private var presetSelection: Binding<ProviderPreset> {
        Binding(get: { ProviderPreset.matching(provider) }, set: { preset in
            guard preset != ProviderPreset.matching(provider) else { return }
            provider = preset.configuration
            apiKey = ""
            status = nil
            isEnteringModel = false
            if preset == .apple {
                isVerified = appleStatus == .available
            } else if preset == .mlxLocal {
                isVerified = dependencies.mlx.loadedModelID == provider.model
            } else {
                isVerified = false
            }
        })
    }

    private var modelSelector: some View {
        Menu {
            ForEach(recommendations) { model in
                Button {
                    isEnteringModel = false
                    provider.model = model.id
                } label: {
                    Text(model.name)
                }
                .accessibilityIdentifier("model.option.\(model.id)")
            }
            Button("Enter model ID") {
                isEnteringModel = true
                provider.model = ""
            }
            .accessibilityIdentifier("model.enterID")
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Model").font(.caption).foregroundStyle(Color.promptMuted)
                    Text(modelDisplayName).font(.subheadline.weight(.medium)).lineLimit(2)
                }
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.caption.bold())
            }
            .padding(14)
            .background(Color.promptSurfaceRaised, in: .rect(cornerRadius: PromptiRadius.control))
        }
        .foregroundStyle(Color.promptText)
        .accessibilityIdentifier("model.selection")
    }

    private var modelDisplayName: String {
        if provider.model.isEmpty { return String(localized: "Custom model") }
        return recommendations.first(where: { $0.id == provider.model })?.name ?? provider.model
    }

    private var endpointField: some View {
        TextField("Base URL", text: $provider.baseURL)
            .promptiURLKeyboard().modifier(PromptiCredentialFieldModifier())
            .accessibilityIdentifier("model.endpoint")
    }

    private var apiKeyControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            if needsEndpointField { endpointField }
            SecureField(hasCredential ? "Replace API key" : "API key", text: $apiKey)
                .modifier(PromptiCredentialFieldModifier())
                .promptiOneTimeCodeContentType()
                .focused($keyIsFocused)
                .submitLabel(.done)
                .onSubmit { keyIsFocused = false }
                .accessibilityIdentifier("model.apiKey")
            if !recommendations.isEmpty { modelSelector }
            if needsModelField {
                TextField("Model ID", text: $provider.model)
                    .modifier(PromptiCredentialFieldModifier())
                    .accessibilityIdentifier("model.customID")
            }
            PromptiConnectionTestRow(isBusy: isBusy, isVerified: isVerified,
                canTest: canConnect, error: status,
                actionID: "model.connect", statusID: "model.status", action: connect)

            if provider.kind == .openRouter {
                Link("Get an OpenRouter API key", destination: URL(string: "https://openrouter.ai/keys")!)
                    .font(.footnote)
                Link("Source: OpenRouter · CC BY 4.0", destination: URL(string: "https://openrouter.ai/rankings")!)
                    .font(.caption).foregroundStyle(Color.promptMuted)
            }
        }
        .promptiNoAutocapitalization().autocorrectionDisabled()
        .disabled(isBusy)
    }

    private func invalidate() {
        guard !isBusy else { return }
        provider.structuredOutputSupport = (provider.kind == .apple || provider.kind == .mlxOnDevice) ? .supported : .unknown
        if provider.kind == .apple {
            isVerified = appleStatus == .available
        } else if provider.kind == .mlxOnDevice {
            isVerified = dependencies.mlx.loadedModelID == provider.model
        } else {
            isVerified = false
        }
        status = nil
    }

    private func scanLocalServers() async {
        isScanningLocal = true
        status = nil
        defer { isScanningLocal = false }
        let found = await LocalServerDiscovery.scan()
        discoveredServers = found
        if let first = found.first {
            if provider.baseURL.isEmpty || provider.baseURL == ProviderKind.localServer.defaultBaseURL {
                provider.baseURL = first.baseURL
            }
            if provider.model.isEmpty, let firstModel = first.models.first {
                provider.model = firstModel
            }
        } else {
            status = String(localized: "No local server found on default ports (Ollama :11434, LM Studio :1234, MLX/llama.cpp :8080). Enter a local or LAN URL manually.")
        }
    }

    private func loadAndVerifyMLX() {
        guard !isBusy, canConnect else { return }
        isBusy = true
        isVerified = false
        status = nil
        connectionTask = Task { @MainActor in
            defer { isBusy = false }
            do {
                try await dependencies.mlx.load(modelID: provider.model)
                try Task.checkCancellation()
                provider.structuredOutputSupport = .supported
                isVerified = true
                status = nil
            } catch is CancellationError {
                return
            } catch {
                status = error.localizedDescription
            }
        }
    }

    private func connect() {
        keyIsFocused = false
        guard !isBusy, canConnect else { return }
        isBusy = true
        isVerified = false
        status = nil
        connectionTask = Task { @MainActor in
            defer { isBusy = false }
            do {
                let candidate = apiKey.isEmpty ? dependencies.secureStore.readAPIKey(for: provider)
                    : apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                // Keep the tested key in the draft. Save only on Done/Start.
                if let candidate { apiKey = candidate }
                let support = try await dependencies.generation.probe(configuration: provider, apiKey: candidate)
                try Task.checkCancellation()
                provider.structuredOutputSupport = support
                isVerified = true
                status = nil
            } catch is CancellationError {
                return
            } catch {
                status = error.localizedDescription
            }
        }
    }
}
