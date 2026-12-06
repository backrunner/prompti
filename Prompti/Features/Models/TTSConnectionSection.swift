import SwiftUI

struct TTSConnectionSection: View {
    @Binding var configuration: TTSConfiguration
    @Binding var speechRate: Float
    @Binding var apiKey: String
    @Binding var removeSavedKey: Bool
    let hasSavedKey: Bool
    let languageCode: String
    let country: String?

    @Environment(AppDependencies.self) private var dependencies
    @State private var isTesting = false
    @State private var statusMessage: String?
    @State private var cacheCleared = false

    private var baseLanguage: String { TTSLocaleResolver.baseLanguage(languageCode) }
    private var resolvedLocale: String { TTSLocaleResolver.locale(for: languageCode, country: country) }
    private var voices: [SystemVoiceOption] { TTSLocaleResolver.availableVoices(for: languageCode) }

    private var selectedVoiceBinding: Binding<String> {
        Binding(
            get: {
                configuration.preferredSystemVoices[resolvedLocale]
                    ?? configuration.preferredSystemVoices[baseLanguage]
                    ?? ""
            },
            set: { newValue in
                if newValue.isEmpty {
                    configuration.preferredSystemVoices.removeValue(forKey: resolvedLocale)
                    configuration.preferredSystemVoices.removeValue(forKey: baseLanguage)
                } else {
                    configuration.preferredSystemVoices[resolvedLocale] = newValue
                }
            }
        )
    }

    var body: some View {
        Section("Voice & pronunciation") {
            Picker("Speech playback", selection: $speechRate) {
                Text("Slow").tag(Float(0.34))
                Text("Normal").tag(Float(0.44))
                Text("Fast").tag(Float(0.52))
            }

            Toggle("Auto-play listening prompts", isOn: $configuration.autoSpeakPrompt)

            Picker("Voice engine", selection: $configuration.mode) {
                ForEach(TTSMode.allCases) { mode in
                    Text(LocalizedStringKey(mode.title)).tag(mode)
                }
            }
            .accessibilityIdentifier("settings.tts.mode")

            if configuration.mode == .system {
                if !voices.isEmpty {
                    Picker("System voice", selection: selectedVoiceBinding) {
                        Text("Automatic (highest quality)").tag("")
                        ForEach(voices) { voice in
                            Text("\(voice.name) · \(voice.language) (\(voice.tier.label))").tag(voice.id)
                        }
                    }
                }
                Button("Preview voice", systemImage: "speaker.wave.2.fill") {
                    previewSystemVoice()
                }
                .accessibilityIdentifier("settings.tts.preview")

                Text("Prompti automatically chooses the highest-quality installed voice for each destination's accent. You can download free Enhanced or Premium voices in System Settings.")
                    .font(.footnote)
                    .foregroundStyle(Color.promptMuted)
            } else {
                TextField("Base URL", text: $configuration.baseURL)
                    .modifier(PromptiCredentialFieldModifier())
                    .accessibilityIdentifier("settings.tts.endpoint")

                Toggle("Allow local network server", isOn: $configuration.allowLocalNetwork)

                TextField("Model ID", text: $configuration.model)
                    .modifier(PromptiCredentialFieldModifier())
                    .accessibilityIdentifier("settings.tts.model")

                TextField("Voice", text: $configuration.voice)
                    .modifier(PromptiCredentialFieldModifier())
                    .accessibilityIdentifier("settings.tts.voice")

                SecureField(hasSavedKey && !removeSavedKey ? "Replace TTS API key (optional for local)" : "TTS API key (optional for local)", text: $apiKey)
                    .modifier(PromptiCredentialFieldModifier())
                    .accessibilityIdentifier("settings.tts.apiKey")

                HStack {
                    Button {
                        Task { await testRemoteVoice() }
                    } label: {
                        if isTesting {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Test voice", systemImage: "speaker.wave.2.fill")
                        }
                    }
                    .disabled(isTesting || configuration.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("settings.tts.test")

                    Spacer()

                    Button("Clear audio cache") {
                        Task {
                            await dependencies.tts.clearCache()
                            cacheCleared = true
                            statusMessage = String(localized: "Cached audio clips removed from this device.")
                        }
                    }
                    .font(.footnote)
                }

                if hasSavedKey && !removeSavedKey {
                    Button("Remove saved TTS key", role: .destructive) {
                        removeSavedKey = true
                        apiKey = ""
                    }
                    .font(.footnote)
                }

                Text("Compatible with OpenAI /v1/audio/speech and private local TTS servers (such as Kokoro-FastAPI or Speaches). Audio clips are cached only on this device and automatically fall back to the system voice when offline.")
                    .font(.footnote)
                    .foregroundStyle(Color.promptMuted)
            }

            if let statusMessage {
                Text(statusMessage)
                    .font(.footnote)
                    .foregroundStyle(cacheCleared ? Color.promptMuted : Color.promptAccent)
            }
        }
    }

    private func samplePhrase(for code: String) -> String {
        switch TTSLocaleResolver.baseLanguage(code) {
        case "ja": "すみません、お茶を一つお願いします。"
        case "ko": "실례합니다, 차 한 잔 주세요."
        case "zh": "请问，可以给我一杯热茶吗？"
        case "de": "Entschuldigung, einen Tee, bitte."
        case "es": "Disculpe, un té, por favor."
        case "ru": "Извините, один чай, пожалуйста."
        default: "Excuse me, could I have a cup of tea, please?"
        }
    }

    private func previewSystemVoice() {
        statusMessage = nil
        dependencies.tts.speak(
            id: "settings.tts.preview",
            text: samplePhrase(for: languageCode),
            languageCode: languageCode,
            country: country,
            rate: speechRate,
            configuration: configuration,
            apiKey: nil
        )
    }

    private func testRemoteVoice() async {
        isTesting = true
        cacheCleared = false
        statusMessage = nil
        defer { isTesting = false }
        let candidateKey: String?
        if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidateKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if removeSavedKey {
            candidateKey = nil
        } else {
            candidateKey = dependencies.secureStore.readTTSKey(for: configuration)
        }
        do {
            try await dependencies.tts.testRemoteTTS(
                sampleText: samplePhrase(for: languageCode),
                languageCode: languageCode,
                country: country,
                rate: speechRate,
                configuration: configuration,
                apiKey: candidateKey
            )
            statusMessage = String(localized: "TTS voice connected and playing.")
        } catch is CancellationError {
            return
        } catch {
            statusMessage = error.localizedDescription
        }
    }
}
