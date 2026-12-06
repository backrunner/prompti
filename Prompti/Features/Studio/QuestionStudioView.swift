import SwiftData
import SwiftUI

/// Desktop-first batch question studio (primarily for macOS) that harnesses
/// Apple Silicon MLX models, local Ollama/LM Studio servers, or strong cloud
/// models to prepare curated question banks and sync them to iOS via iCloud.
struct QuestionStudioView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(AppDependencies.self) private var dependencies
    @Query(sort: \QuestionRecord.createdAt, order: .reverse) private var storedQuestions: [QuestionRecord]
    @Query(sort: \AttemptRecord.createdAt, order: .reverse) private var storedAttempts: [AttemptRecord]
    @Query(sort: \UserSceneRecord.createdAt, order: .reverse) private var userScenes: [UserSceneRecord]

    @State private var batchTarget = 20
    @State private var batchSize = 3
    @State private var currentWave = 0
    @State private var totalWaves = 1
    @State private var selectedSceneIDs: Set<String> = ["dining", "transit", "shopping", "hotel", "directions"]
    @State private var selectedKinds: Set<QuestionKind> = [.multipleChoice, .cloze, .spoken]
    @State private var isForging = false
    @State private var forgedCount = 0
    @State private var activeGenerating = 0
    @State private var activeReviewing = 0
    @State private var startedAt: Date?
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var recentForged: [QuestionRecord] = []
    @State private var forgeTask: Task<Void, Never>?
    @State private var showSettings = false
    @State private var showDestinationPicker = false

    private var destination: Destination {
        dependencies.settings.selectedDestination(in: dependencies.catalog)
    }

    private var language: TrainingLanguage {
        destination.languages.first(where: { $0.code == dependencies.settings.languageCode }) ?? destination.languages[0]
    }

    private var readyForTrip: [QuestionRecord] {
        QuestionInventory.available(
            storedQuestions,
            attempts: storedAttempts,
            destinationID: destination.id,
            languageCode: language.code,
            explanationLanguage: dependencies.settings.explanationLanguage,
            difficulty: dependencies.settings.difficulty
        )
    }

    private var allScenes: [TravelScene] {
        let custom = userScenes
            .filter { $0.destinationID == destination.id && $0.isApproved }
            .map { TravelScene(id: $0.id.uuidString, title: $0.title, symbol: "square.and.pencil", context: $0.title, isLocal: true) }
        return dependencies.catalog.commonScenes + custom
    }

    private var selectedScenes: [TravelScene] {
        let matched = allScenes.filter { selectedSceneIDs.contains($0.id) }
        return matched.isEmpty ? Array(dependencies.catalog.suggestedScenes) : matched
    }

    private var canStartForging: Bool {
        let provider = dependencies.settings.provider
        if provider.kind == .apple { return AppleModelCapability.status(for: language.code) == .available }
        if provider.kind == .mlxOnDevice { return MLXModelManager.isSupportedOnThisPlatform && !provider.model.isEmpty }
        if provider.kind == .localServer { return !provider.baseURL.isEmpty && !provider.model.isEmpty }
        return !provider.model.isEmpty && dependencies.secureStore.readAPIKey(for: provider) != nil
    }

    var body: some View {
        ZStack {
            PromptiBackground()
            PromptiScrollView {
                VStack(alignment: .leading, spacing: PromptiSpacing.section) {
                    heroHeader
                    computeBanner
                    configurationCard
                    if isForging || forgedCount > 0 || errorMessage != nil || statusMessage != nil {
                        progressCard
                    }
                    if !recentForged.isEmpty {
                        recentForgedCard
                    }
                }
                .padding(PromptiSpacing.page)
                .frame(maxWidth: 880)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Question Studio")
        .toolbar {
            ToolbarItem(placement: .promptiTrailing) {
                Button("Model settings", systemImage: "gearshape") { showSettings = true }
            }
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack { SettingsView() }
                .frame(minWidth: 520, minHeight: 620)
        }
        .sheet(isPresented: $showDestinationPicker) {
            DestinationPickerView(selection: destinationBinding)
                .frame(minWidth: 520, minHeight: 560)
        }
        .onDisappear { forgeTask?.cancel() }
    }

    private var heroHeader: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 16) {
                DestinationArtwork(destination: destination, size: 58)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Question Studio")
                        .font(PromptiTypography.hero)
                    Text("\(destination.localizedCity) · \(language.localName) · \(String(localized: String.LocalizationValue(dependencies.settings.difficulty.title)))")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.promptMuted)
                }
                Spacer()
                Button("Change destination", systemImage: "map.fill") {
                    showDestinationPicker = true
                }
                .buttonStyle(CompactGlassButtonStyle())
            }

            HStack(spacing: 16) {
                Label("\(readyForTrip.count) ready in synced tray", systemImage: "tray.full.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.promptAccent)
                Spacer()
                Label(LocalizedStringKey(dependencies.persistence.status), systemImage: dependencies.persistenceMode == .iCloud ? "icloud.fill" : "internaldrive")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.promptMuted)
            }
        }
        .padding(22)
        .promptiHeroSurface()
    }

    private var computeBanner: some View {
        HStack(spacing: 14) {
            Image(systemName: dependencies.settings.provider.kind.isOnDevice ? "cpu" : dependencies.settings.provider.kind == .localServer ? "server.rack" : "cloud")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color.promptAccent)
                .frame(width: 40, height: 40)
                .background(Color.promptSurfaceRaised, in: .rect(cornerRadius: PromptiRadius.compact))
            VStack(alignment: .leading, spacing: 3) {
                Text(LocalizedStringKey(dependencies.settings.provider.kind.title))
                    .font(.headline)
                Text(dependencies.settings.provider.model.isEmpty ? String(localized: "No model configured") : dependencies.settings.provider.model)
                    .font(.caption)
                    .foregroundStyle(Color.promptMuted)
            }
            Spacer()
            Button("Configure", action: { showSettings = true })
                .buttonStyle(CompactGlassButtonStyle())
        }
        .padding(16)
        .promptiSurface()
    }

    private var configurationCard: some View {
        PromptiSectionSurface {
            VStack(alignment: .leading, spacing: 18) {
                SectionLabel("Batch preparation", subtitle: "Prepare high-quality questions on Mac and sync automatically to iPhone via iCloud.")

                Stepper(value: $batchTarget, in: 5...100, step: 5) {
                    LabeledContent("Questions to prepare", value: "\(batchTarget)")
                }
                .disabled(isForging)

                HStack(spacing: 8) {
                    ForEach([10, 20, 40, 60, 100], id: \.self) { preset in
                        Button("\(preset)") { batchTarget = preset }
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .foregroundStyle(batchTarget == preset ? Color.promptOnAction : Color.promptText)
                            .background(batchTarget == preset ? Color.promptAction : Color.promptSurfaceRaised, in: Capsule())
                            .buttonStyle(.plain)
                            .disabled(isForging)
                    }
                }

                Toggle("Auto-prepare synced iPhone trips on Mac", isOn: Binding(
                    get: { dependencies.settings.isPreGenerationEnabled },
                    set: { dependencies.settings.isPreGenerationEnabled = $0 }
                ))
                .disabled(isForging)

                if dependencies.settings.isPreGenerationEnabled {
                    Stepper(value: Binding(
                        get: { dependencies.settings.inventoryTarget },
                        set: { dependencies.settings.inventoryTarget = $0 }
                    ), in: 5...100, step: 5) {
                        LabeledContent("Synced tray target", value: "\(dependencies.settings.inventoryTarget)")
                    }
                    .disabled(isForging)
                    Text("While Prompti is open on Mac, it automatically tops up your synced iCloud destination so iPhone starts immediately without waiting.")
                        .font(.footnote)
                        .foregroundStyle(Color.promptMuted)
                }

                Picker("Throughput mode", selection: $batchSize) {
                    Text("Single-question precision (1/call)").tag(1)
                    Text("Balanced batching (3/call)").tag(3)
                    Text("Fast studio batching (4/call)").tag(4)
                }
                .disabled(isForging)

                VStack(alignment: .leading, spacing: 8) {
                    Text("Scenes").font(.subheadline.weight(.semibold)).foregroundStyle(Color.promptMuted)
                    PromptiFlowLayout(spacing: 8) {
                        ForEach(allScenes) { scene in
                            let selected = selectedSceneIDs.contains(scene.id)
                            Button {
                                if selected, selectedSceneIDs.count > 1 { selectedSceneIDs.remove(scene.id) }
                                else { selectedSceneIDs.insert(scene.id) }
                            } label: {
                                SceneChoiceButton(scene: scene, isSelected: selected)
                            }
                            .buttonStyle(.plain)
                            .disabled(isForging)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Question styles").font(.subheadline.weight(.semibold)).foregroundStyle(Color.promptMuted)
                    HStack(spacing: 10) {
                        ForEach(QuestionKind.allCases) { kind in
                            let selected = selectedKinds.contains(kind)
                            Button {
                                if selected, selectedKinds.count > 1 { selectedKinds.remove(kind) }
                                else { selectedKinds.insert(kind) }
                            } label: {
                                Label(LocalizedStringKey(kind.title), systemImage: kind.symbol)
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .foregroundStyle(selected ? Color.promptOnAction : Color.promptText)
                                    .background(selected ? Color.promptAction : Color.promptSurfaceRaised,
                                                in: .rect(cornerRadius: PromptiRadius.compact))
                            }
                            .buttonStyle(.plain)
                            .disabled(isForging)
                        }
                    }
                }

                if isForging {
                    Button("Stop preparation", systemImage: "stop.fill", role: .destructive) {
                        forgeTask?.cancel()
                    }
                    .buttonStyle(SecondaryActionButtonStyle())
                } else {
                    Button {
                        startForging()
                    } label: {
                        Label("Prepare & sync \(batchTarget) questions", systemImage: "bolt.horizontal.circle.fill")
                    }
                    .buttonStyle(PrimaryActionButtonStyle())
                    .disabled(!canStartForging)
                }
            }
        }
    }

    private var progressCard: some View {
        PromptiSectionSurface {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    if isForging {
                        ProgressView().controlSize(.small).tint(.promptAction)
                    } else {
                        Image(systemName: errorMessage == nil ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(errorMessage == nil ? Color.promptSuccess : Color.promptError)
                    }
                    Text("\(forgedCount) of \(batchTarget) questions saved")
                        .font(.headline)
                        .monospacedDigit()
                    Spacer()
                    if isForging, let startedAt {
                        Text(startedAt, style: .timer)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Color.promptMuted)
                    }
                }

                ProgressView(value: Double(forgedCount), total: Double(max(1, batchTarget)))
                    .tint(.promptAction)

                if isForging {
                    Text(totalWaves > 1
                         ? String(localized: "Wave \(currentWave) of \(totalWaves) · Creating \(activeGenerating) · Checking \(activeReviewing)")
                         : String(localized: "Creating \(activeGenerating) · Checking \(activeReviewing)"))
                        .font(.caption)
                        .foregroundStyle(Color.promptMuted)
                }

                if let statusMessage {
                    Text(statusMessage)
                        .font(.subheadline)
                        .foregroundStyle(Color.promptMuted)
                }
                if let errorMessage {
                    InlineNotice(symbol: "exclamationmark.triangle", text: errorMessage, tone: .error)
                }
            }
        }
    }

    private var recentForgedCard: some View {
        PromptiSectionSurface {
            VStack(alignment: .leading, spacing: 12) {
                SectionLabel("Recently prepared", subtitle: "Already saved and queued for iCloud sync.")
                ForEach(recentForged.prefix(8)) { record in
                    HStack(spacing: 12) {
                        Image(systemName: record.question.kind.symbol)
                            .foregroundStyle(Color.promptAccent)
                            .frame(width: 32, height: 32)
                            .background(Color.promptSurfaceRaised, in: .rect(cornerRadius: PromptiRadius.compact))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(record.prompt).font(.subheadline.weight(.semibold)).lineLimit(2)
                            Text("\(record.localizedSceneTitle) · \(record.correctAnswer)")
                                .font(.caption)
                                .foregroundStyle(Color.promptMuted)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(10)
                    .background(Color.promptSurfaceRaised.opacity(0.5), in: .rect(cornerRadius: PromptiRadius.compact))
                }
            }
        }
    }

    private var destinationBinding: Binding<Destination> {
        Binding(
            get: { destination },
            set: { dependencies.settings.selectDestination($0, in: dependencies.catalog) }
        )
    }

    private func startForging() {
        guard !isForging, canStartForging else { return }
        isForging = true
        forgedCount = 0
        activeGenerating = 0
        activeReviewing = 0
        startedAt = .now
        errorMessage = nil
        statusMessage = nil
        recentForged = []

        let settings = dependencies.settings
        let configuration = settings.provider
        let chosenBatchSize = configuration.kind == .apple ? 1 : batchSize
        let waveMax = 20
        let targetTotal = batchTarget
        totalWaves = max(1, (targetTotal + waveMax - 1) / waveMax)
        currentWave = 0

        forgeTask = Task { @MainActor in
            defer {
                isForging = false
                activeGenerating = 0
                activeReviewing = 0
                forgeTask = nil
            }
            do {
                var remainingTarget = targetTotal
                while remainingTarget > 0 {
                    try Task.checkCancellation()
                    currentWave += 1
                    let waveCount = min(waveMax, remainingTarget)
                    let latestStored = (try? modelContext.fetch(FetchDescriptor<QuestionRecord>())) ?? storedQuestions
                    let latestAttempts = (try? modelContext.fetch(FetchDescriptor<AttemptRecord>())) ?? storedAttempts
                    let relevant = latestStored
                        .filter { $0.destinationID == destination.id && $0.languageCode == language.code }
                        .sorted { $0.createdAt < $1.createdAt }
                    let currentReady = QuestionInventory.available(
                        latestStored,
                        attempts: latestAttempts,
                        destinationID: destination.id,
                        languageCode: language.code,
                        explanationLanguage: settings.explanationLanguage,
                        difficulty: settings.difficulty
                    )
                    var request = TrainingRequest(
                        destination: destination,
                        language: language,
                        explanationLanguage: settings.explanationLanguage,
                        scenes: selectedScenes,
                        customScene: nil,
                        difficulty: settings.difficulty,
                        kinds: selectedKinds,
                        count: waveCount,
                        generationMode: settings.generationMode
                    )
                    request.previousQuestions = relevant.map(\.question)
                    request.previousPrompts = Array(relevant.suffix(30).map(\.prompt))
                    request.preparedSceneCounts = Dictionary(grouping: currentReady, by: \.sceneID).mapValues(\.count)
                    request.reportFocusHints = QuestionInventory.recentReportHints(
                        attempts: latestAttempts,
                        destinationID: destination.id,
                        languageCode: language.code
                    )
                    let signatures = Set(relevant.map { $0.question.contentSignature })
                    let activeRequest = request
                    var activeMap: [UUID: QuestionGenerationStage] = [:]
                    let beforeWave = forgedCount
                    let strategy: BatchStrategy = chosenBatchSize > 1 ? .fixedBatch(chosenBatchSize) : .single

                    _ = try await dependencies.generation.generate(
                        activeRequest,
                        configuration: configuration,
                        excluding: signatures,
                        batchStrategy: strategy,
                        events: { event in
                            try await MainActor.run {
                                try Task.checkCancellation()
                                switch event {
                                case .activity(let id, let stage):
                                    activeMap[id] = stage
                                    activeGenerating = activeMap.values.filter { $0 == .generating }.count
                                    activeReviewing = activeMap.values.filter { $0 == .reviewing }.count
                                case .stage:
                                    break
                                case .approved(let approved):
                                    let saved = try QuestionInventory.save(approved, request: activeRequest, context: modelContext)
                                    forgedCount += saved.count
                                    recentForged.insert(contentsOf: saved, at: 0)
                                    dependencies.persistence.noteSave()
                                }
                            }
                        }
                    )
                    let waveSaved = forgedCount - beforeWave
                    remainingTarget -= max(waveSaved, waveCount)
                }
                statusMessage = String(localized: "Prepared \(forgedCount) questions. They are saved and syncing to your other devices via iCloud.")
            } catch is CancellationError {
                statusMessage = String(localized: "Preparation stopped. \(forgedCount) approved questions remain saved.")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
