import RecorderCore
import SwiftData
import SwiftUI

@main
struct SaathiPhoneApp: App {
    @State private var services: AppServices
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let services = AppServices()
        // Activate in init, not in a view: the system may launch the app in
        // the background just to deliver a transfer, with no UI created.
        // Background-task registration must also happen before launch ends.
        services.launch()
        _services = State(initialValue: services)
        Log.app.info("Launch")
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(services)
                .environment(services.store)
        }
        .modelContainer(services.store.container)
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: services.enteredForeground()
            case .background: services.enteredBackground()
            default: break
            }
        }
    }
}

struct RootView: View {
    @Environment(AppServices.self) private var services

    var body: some View {
        if !services.settings.hasCompletedOnboarding {
            OnboardingView()
        } else {
            tabs
                .sheet(item: Bindable(services.router).moment) { moment in
                    TranscriptView(dayKey: moment.dayKey, focus: moment.date)
                        .environment(services)
                }
                .sheet(isPresented: Bindable(services.router).showSettings) {
                    SettingsView().environment(services)
                }
                .environment(\.openURL, OpenURLAction { url in
                    services.router.open(url) ? .handled : .systemAction
                })
                .onOpenURL { _ = services.router.open($0) }
                .animation(.snappy, value: services.player.isActive)
        }
    }

    /// Three tabs: Today, Search, Ask. Watch status lives in Settings.
    @ViewBuilder
    private var tabs: some View {
        @Bindable var router = services.router
        if #available(iOS 26.1, *) {
            // System search tab, and the mini player as the tab bar's accessory.
            TabView(selection: $router.tab) {
                Tab("Today", systemImage: "sun.max.fill", value: Router.Tab.today) {
                    NavigationStack { DayFeedView() }
                }
                Tab("Ask", systemImage: "sparkles", value: Router.Tab.ask) {
                    NavigationStack { AskView() }
                }
                Tab(value: Router.Tab.search, role: .search) {
                    NavigationStack { SearchView() }
                }
            }
            .tabViewBottomAccessory(isEnabled: services.player.isActive) {
                MiniPlayerControls().padding(.horizontal, 8)
            }
        } else {
            TabView(selection: $router.tab) {
                legacyTab { DayFeedView() }
                    .tabItem { Label("Today", systemImage: "sun.max.fill") }
                    .tag(Router.Tab.today)
                legacyTab { SearchView() }
                    .tabItem { Label("Search", systemImage: "magnifyingglass") }
                    .tag(Router.Tab.search)
                legacyTab { AskView() }
                    .tabItem { Label("Ask", systemImage: "sparkles") }
                    .tag(Router.Tab.ask)
            }
        }
    }

    /// Each tab gets its own navigation stack and the mini player above the tab bar.
    private func legacyTab<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        NavigationStack { content() }
            .safeAreaInset(edge: .bottom) { MiniPlayerBar() }
    }
}
