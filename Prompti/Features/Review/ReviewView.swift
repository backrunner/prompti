import SwiftData
import SwiftUI

private enum ReviewMode: String, CaseIterable, Identifiable {
    case mistakes = "Mistakes"
    case skipped = "Skipped"
    case history = "History"
    case reported = "Reported"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .mistakes: "arrow.counterclockwise"
        case .skipped: "forward.fill"
        case .history: "clock.arrow.circlepath"
        case .reported: "exclamationmark.bubble.fill"
        }
    }
}

private enum ReviewDateFilter: String, CaseIterable, Identifiable {
    case all = "Any time"
    case week = "Last 7 days"
    case month = "Last 30 days"

    var id: String { rawValue }

    var dayCount: Int? {
        switch self {
        case .all: nil
        case .week: 7
        case .month: 30
        }
    }
}

private struct ReviewFilterOption: Identifiable {
    let id: String
    let title: String
}

private struct ReviewStatus {
    let title: String
    let symbol: String
    let tint: Color
}

private struct ReviewPractice: Hashable {
    let id = UUID()
    let records: [QuestionRecord]

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct ReviewView: View {
    @Binding var selectedTab: AppTab
    @Environment(\.modelContext) private var modelContext
    @Environment(AppDependencies.self) private var dependencies
    @Query(sort: \QuestionRecord.createdAt, order: .reverse) private var questions: [QuestionRecord]
    @Query(sort: \AttemptRecord.createdAt, order: .reverse) private var attempts: [AttemptRecord]

    @State private var mode = ReviewMode.mistakes
    @State private var destinationFilter = "all"
    @State private var languageFilter = "all"
    @State private var sceneFilter = "all"
    @State private var dateFilter = ReviewDateFilter.all
    @State private var selectedPractice: ReviewPractice?
    @State private var pendingClearIDs = Set<UUID>()
    @State private var isConfirmingClear = false
    @State private var deletionFailed = false

    private var canDeleteRecords: Bool { mode == .mistakes || mode == .history }

    private var attemptsByQuestion: [UUID: [AttemptRecord]] {
        Dictionary(grouping: AttemptRecord.unique(in: attempts), by: \AttemptRecord.questionID)
    }

    private var modeQuestions: [QuestionRecord] {
        let grouped = attemptsByQuestion
        return QuestionRecord.canonical(in: questions).filter { question in
            let history = grouped[question.id] ?? []
            let isReported = question.isQuarantined || history.contains { $0.result == .reported }
            switch mode {
            case .mistakes:
                return !isReported && AttemptRecord.latestScoredResult(in: history) == .incorrect
            case .skipped:
                return !isReported && history.contains { $0.result == .skipped }
            case .history:
                return !isReported && !history.isEmpty
            case .reported:
                return isReported
            }
        }
    }

    private var visibleQuestions: [QuestionRecord] {
        modeQuestions.filter(matchesFilters)
    }

    private var practiceableQuestions: [QuestionRecord] {
        guard mode == .mistakes || mode == .skipped else { return [] }
        return visibleQuestions.filter { !$0.isQuarantined }
    }

    private var destinationOptions: [ReviewFilterOption] {
        Dictionary(grouping: questions, by: \QuestionRecord.destinationID)
            .compactMap { id, questions in
                questions.first.map { ReviewFilterOption(id: id, title: $0.localizedDestinationName) }
            }
            .sorted { $0.title < $1.title }
    }

    private var languageOptions: [ReviewFilterOption] {
        Set(questions.map(\.languageCode))
            .map { code in
                ReviewFilterOption(
                    id: code,
                    title: Locale.current.localizedString(forLanguageCode: code) ?? code.uppercased()
                )
            }
            .sorted { $0.title < $1.title }
    }

    private var sceneOptions: [ReviewFilterOption] {
        Dictionary(grouping: questions, by: \.sceneTitle)
            .compactMap { title, records in
                records.first.map { ReviewFilterOption(id: title, title: $0.localizedSceneTitle) }
            }
            .sorted { $0.title < $1.title }
    }

    private var activeFilterCount: Int {
        [destinationFilter, languageFilter, sceneFilter].count(where: { $0 != "all" })
            + (dateFilter == .all ? 0 : 1)
    }

    var body: some View {
        ZStack {
            PromptiBackground()
            VStack(spacing: 14) {
                Picker("Review mode", selection: $mode) {
                    ForEach(ReviewMode.allCases) { item in
                        Text(LocalizedStringKey(item.rawValue))
                            .accessibilityIdentifier("review.mode.\(item.id.lowercased())")
                            .tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, PromptiSpacing.page)

                if activeFilterCount > 0 {
                    HStack {
                        Label(activeFilterSummary, systemImage: "line.3.horizontal.decrease.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.promptMuted)
                        Spacer()
                        Button("Clear", action: clearFilters)
                            .font(.caption.bold())
                    }
                    .padding(.horizontal, PromptiSpacing.page)
                }

                content
            }
            .padding(.top, 8)
        }
        .navigationTitle("Review")
        .accessibilityIdentifier("review.root")
        .toolbar { filterToolbar }
        .alert("Clear these records?", isPresented: $isConfirmingClear) {
            Button("Cancel", role: .cancel) { pendingClearIDs.removeAll() }
            Button("Clear all", role: .destructive) {
                deleteRecords(questionIDs: pendingClearIDs)
                pendingClearIDs.removeAll()
            }
        } message: {
            Text("Delete all attempts for these \(pendingClearIDs.count) questions? They will be removed from Mistakes and History, and your progress will be recalculated. This cannot be undone.")
        }
        .alert("Could not delete records", isPresented: $deletionFailed) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Your records are still saved. Please try again.")
        }
        .navigationDestination(item: $selectedPractice) { session in
            PracticeSessionView(records: session.records)
        }
        .onDisappear { dependencies.tts.stop() }
        .safeAreaInset(edge: .bottom) {
            if !practiceableQuestions.isEmpty {
                Button {
                    selectedPractice = ReviewPractice(records: practiceableQuestions)
                } label: {
                    Label(
                        mode == .mistakes ? "Practice all mistakes" : "Practice skipped questions",
                        systemImage: mode.symbol
                    )
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, PromptiSpacing.page)
                .padding(.top, 10)
                .padding(.bottom, 8)
                .background(PromptiActionScrim())
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if visibleQuestions.isEmpty {
            PromptiEmptyState(
                symbol: emptyState.symbol,
                title: emptyState.title,
                message: emptyState.message
            )
            .frame(maxHeight: .infinity, alignment: .center)

            if activeFilterCount == 0, mode != .reported {
                Button("Start practicing", systemImage: "play.fill") {
                    selectedTab = .practice
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .padding(.horizontal, PromptiSpacing.page)
                .frame(maxWidth: 560)
            }
        } else {
            List {
                ForEach(visibleQuestions) { question in
                    reviewRow(question)
                        .listRowInsets(EdgeInsets(top: 0, leading: PromptiSpacing.page,
                                                 bottom: 12, trailing: PromptiSpacing.page))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if canDeleteRecords {
                                Button("Delete", systemImage: "trash", role: .destructive) {
                                    deleteRecords(questionIDs: [question.id])
                                }
                                .tint(Color.promptDestructiveAction)
                                .accessibilityIdentifier("review.delete.\(question.id.uuidString)")
                            }
                        }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .contentMargins(.vertical, 0, for: .scrollContent)
            .scrollIndicators(.hidden)
            .promptiScrollEdges()
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("review.list")
        }
    }

    private func reviewRow(_ question: QuestionRecord) -> some View {
        let status = status(for: question)
        return HStack(alignment: .center, spacing: 12) {
            Group {
                if mode == .reported {
                    reviewCardBody(question, status: status)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("review.question.\(question.id.uuidString)")
                } else {
                    Button {
                        selectedPractice = ReviewPractice(records: [question])
                    } label: {
                        reviewCardBody(question, status: status)
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("review.question.\(question.id.uuidString)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if mode != .reported {
                let listenID = "review.\(question.id.uuidString)"
                let active = dependencies.tts.activeID == listenID && (dependencies.tts.isSpeaking || dependencies.tts.isLoading)
                Button {
                    let parsed = question.question
                    let spokenText = parsed.kind == .multipleChoice ? parsed.prompt : (parsed.sampleAnswer ?? parsed.correctAnswer)
                    let country = dependencies.catalog.destinations.first(where: { $0.id == question.destinationID })?.country
                    let config = dependencies.settings.tts
                    let apiKey = config.mode == .openAICompatible ? dependencies.secureStore.readTTSKey(for: config) : nil
                    dependencies.tts.toggleSpeak(
                        id: listenID,
                        text: spokenText,
                        languageCode: question.languageCode,
                        country: country,
                        rate: dependencies.settings.speechRate,
                        configuration: config,
                        apiKey: apiKey
                    )
                } label: {
                    Label(active ? "Stop audio" : "Listen", systemImage: active ? "stop.fill" : "speaker.wave.2.fill")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(GlassIconButtonStyle())
                .accessibilityIdentifier("review.listen.\(question.id.uuidString)")
            }
        }
        .padding(18)
        .foregroundStyle(Color.promptText)
        .promptiSurface()
    }

    private func reviewCardBody(_ question: QuestionRecord, status: ReviewStatus) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label(question.localizedSceneTitle, systemImage: question.question.kind.symbol)
                Spacer()
                Text(question.localizedDestinationName)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.promptMuted)

            Text(question.prompt)
                .font(.body.weight(.semibold))
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack {
                Label(LocalizedStringKey(status.title), systemImage: status.symbol)
                    .font(.caption.bold())
                    .foregroundStyle(status.tint)
                Spacer()
                if mode != .reported {
                    Image(systemName: "chevron.right")
                        .font(.caption.bold())
                        .foregroundStyle(Color.promptMuted)
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var filterToolbar: some ToolbarContent {
        if canDeleteRecords {
            ToolbarItem(placement: .promptiTrailing) {
                Button {
                    pendingClearIDs = Set(visibleQuestions.map(\.id))
                    isConfirmingClear = true
                } label: {
                    if activeFilterCount == 0 {
                        Text("Clear all")
                    } else {
                        Text("Clear filtered")
                    }
                }
                .disabled(visibleQuestions.isEmpty)
                .accessibilityIdentifier("review.clearAll")
            }
        }
        ToolbarItem(placement: .promptiTrailing) {
            Menu {
                Picker("Destination", selection: $destinationFilter) {
                    Text("All destinations").tag("all")
                    ForEach(destinationOptions) { option in
                        Text(option.title).tag(option.id)
                    }
                }
                Picker("Language", selection: $languageFilter) {
                    Text("All languages").tag("all")
                    ForEach(languageOptions) { option in
                        Text(option.title).tag(option.id)
                    }
                }
                Picker("Scene", selection: $sceneFilter) {
                    Text("All scenes").tag("all")
                    ForEach(sceneOptions) { option in
                        Text(option.title).tag(option.id)
                    }
                }
                Picker("Date", selection: $dateFilter) {
                    ForEach(ReviewDateFilter.allCases) { item in
                        Text(LocalizedStringKey(item.rawValue)).tag(item)
                    }
                }
                if activeFilterCount > 0 {
                    Divider()
                    Button("Clear filters", systemImage: "xmark.circle", action: clearFilters)
                }
            } label: {
                Image(systemName: activeFilterCount > 0
                    ? "line.3.horizontal.decrease.circle.fill"
                    : "line.3.horizontal.decrease.circle")
            }
            .accessibilityLabel("Filter review")
            .accessibilityValue(activeFilterCount == 0 ? String(localized: "No active filters") : activeFilterSummary)
            .accessibilityIdentifier("review.filters")
        }
    }

    private var emptyState: (symbol: String, title: String, message: String) {
        if activeFilterCount > 0 {
            return ("line.3.horizontal.decrease.circle", "No matching questions", "Clear a filter or choose a broader review range.")
        }
        switch mode {
        case .mistakes:
            return ("checkmark.seal", "No mistakes waiting", "Questions you miss wait here until you answer them correctly. All attempts remain in History.")
        case .skipped:
            return ("forward.fill", "No skipped questions", "Questions you skip will wait here when you are ready to return.")
        case .history:
            return ("clock.arrow.circlepath", "No question history yet", "Complete a practice set to build your travel phrase history.")
        case .reported:
            return ("checkmark.shield", "No reported questions", "Questions you report are isolated and listed here for reference.")
        }
    }

    private func status(for question: QuestionRecord) -> ReviewStatus {
        let history = attemptsByQuestion[question.id] ?? []
        let latest = history.first
        switch mode {
        case .mistakes:
            if latest?.result == .correct {
                return ReviewStatus(title: "Recently mastered", symbol: "checkmark.seal.fill", tint: .promptSuccess)
            }
            return ReviewStatus(title: "Needs another look", symbol: "arrow.counterclockwise", tint: .promptWarning)
        case .skipped:
            return ReviewStatus(title: "Skipped earlier", symbol: "forward.fill", tint: .promptMuted)
        case .history:
            return ReviewStatus(title: "Practice this question", symbol: "play.fill", tint: .promptAccent)
        case .reported:
            let reason = history.first(where: { $0.result == .reported })
                .flatMap { ReportReason(rawValue: $0.reasonRaw) }?.title
            return ReviewStatus(
                title: reason ?? "Removed from future practice",
                symbol: "exclamationmark.shield.fill",
                tint: .promptWarning
            )
        }
    }

    private func matchesFilters(_ question: QuestionRecord) -> Bool {
        guard destinationFilter == "all" || question.destinationID == destinationFilter else { return false }
        guard languageFilter == "all" || question.languageCode == languageFilter else { return false }
        guard sceneFilter == "all" || question.sceneTitle == sceneFilter else { return false }
        guard let dayCount = dateFilter.dayCount else { return true }
        let cutoff = Calendar.current.date(byAdding: .day, value: -dayCount, to: .now) ?? .distantPast
        return (attemptsByQuestion[question.id] ?? []).contains { $0.createdAt >= cutoff }
    }

    private func clearFilters() {
        destinationFilter = "all"
        languageFilter = "all"
        sceneFilter = "all"
        dateFilter = .all
    }

    private func deleteRecords(questionIDs: Set<UUID>) {
        do {
            try ReviewRecordDeletion.delete(questionIDs: questionIDs, context: modelContext)
        } catch {
            deletionFailed = true
        }
    }

    private var activeFilterSummary: String {
        String.localizedStringWithFormat(
            String(localized: "%lld active filters"),
            activeFilterCount
        )
    }
}
