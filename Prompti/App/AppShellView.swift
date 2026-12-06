import SwiftUI

enum AppTab: Hashable {
    case today
    case practice
    case studio
    case review
    case progress
}

struct AppShellView: View {
    @Environment(AppDependencies.self) private var dependencies
    @State private var selectedTab: AppTab
    @State private var practiceFlow = PracticeFlow()

    init() {
        #if DEBUG
        let initialTab: AppTab = ProcessInfo.processInfo.arguments.contains("-prompti-practice") ? .practice : .today
        #else
        let initialTab: AppTab = .today
        #endif
        _selectedTab = State(initialValue: initialTab)
    }

    var body: some View {
        @Bindable var practiceFlow = practiceFlow

        #if os(macOS)
        NavigationSplitView {
            List(selection: Binding(get: { Optional(selectedTab) }, set: { if let value = $0 { selectedTab = value } })) {
                Label("Today", systemImage: "sun.max.fill").tag(AppTab.today)
                Label("Practice", systemImage: "text.book.closed.fill").tag(AppTab.practice)
                Label("Question Studio", systemImage: "cpu").tag(AppTab.studio)
                Label("Review", systemImage: "arrow.counterclockwise.circle.fill").tag(AppTab.review)
                Label("Progress", systemImage: "chart.bar.fill").tag(AppTab.progress)
            }
            .navigationTitle("Prompti")
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 8) {
                    Image(systemName: dependencies.persistenceMode == .iCloud ? "icloud.fill" : "internaldrive")
                        .foregroundStyle(Color.promptAccent)
                    Text(LocalizedStringKey(dependencies.persistence.status))
                        .font(.caption)
                        .foregroundStyle(Color.promptMuted)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        } detail: {
            switch selectedTab {
            case .today:
                NavigationStack { HomeView(selectedTab: $selectedTab) }
            case .practice:
                NavigationStack(path: $practiceFlow.path) {
                    PracticeSetupView()
                        .navigationDestination(for: PracticeRoute.self) { route in
                            practiceDestination(route)
                        }
                }
            case .studio:
                NavigationStack { QuestionStudioView() }
            case .review:
                NavigationStack { ReviewView(selectedTab: $selectedTab) }
            case .progress:
                NavigationStack { ProgressDashboardView(selectedTab: $selectedTab) }
            }
        }
        .environment(practiceFlow)
        .onDisappear { _ = practiceFlow.cancel() }
        #else
        TabView(selection: $selectedTab) {
            Tab("Today", systemImage: "sun.max.fill", value: .today) {
                NavigationStack { HomeView(selectedTab: $selectedTab) }
            }
            Tab("Practice", systemImage: "text.book.closed.fill", value: .practice) {
                NavigationStack(path: $practiceFlow.path) {
                    PracticeSetupView()
                        .navigationDestination(for: PracticeRoute.self) { route in
                            practiceDestination(route)
                        }
                }
            }
            Tab("Review", systemImage: "arrow.counterclockwise.circle.fill", value: .review) {
                NavigationStack { ReviewView(selectedTab: $selectedTab) }
            }
            Tab("Progress", systemImage: "chart.bar.fill", value: .progress) {
                NavigationStack { ProgressDashboardView(selectedTab: $selectedTab) }
            }
        }
        .environment(practiceFlow)
        .onDisappear { _ = practiceFlow.cancel() }
        #endif
    }

    @ViewBuilder
    private func practiceDestination(_ route: PracticeRoute) -> some View {
        switch route {
        case .generation(let id):
            if let session = practiceFlow.session(for: id), let request = session.request {
                GenerationView(request: request, session: session) {
                    let origin = practiceFlow.cancel()
                    if origin == .quickQuestion {
                        selectedTab = .today
                    }
                }
            } else {
                MissingPracticeView {
                    _ = practiceFlow.cancel()
                }
            }
        case .session(let id):
            if let session = practiceFlow.session(for: id) {
                PracticeSessionView(session: session) {
                    let origin = practiceFlow.finish()
                    if origin == .quickQuestion {
                        selectedTab = .today
                    }
                }
            } else {
                MissingPracticeView {
                    _ = practiceFlow.cancel()
                }
            }
        }
    }
}

private struct MissingPracticeView: View {
    let action: () -> Void

    var body: some View {
        PromptiRecoveryView(symbol: "exclamationmark.triangle", title: "Practice unavailable",
                            message: "This practice set is no longer available.",
                            actionTitle: "Return to practice", action: action)
    }
}
