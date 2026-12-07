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
        @Bindable var router = services.router
        if !services.settings.hasCompletedOnboarding {
            OnboardingView()
        } else {
            TabView(selection: $router.tab) {
                tab { DayFeedView() }
                    .tabItem { Label("Today", systemImage: "sun.max") }
                    .tag(Router.Tab.today)
                tab { SearchView() }
                    .tabItem { Label("Search", systemImage: "magnifyingglass") }
                    .tag(Router.Tab.search)
                tab { AskView() }
                    .tabItem { Label("Ask", systemImage: "sparkles") }
                    .tag(Router.Tab.ask)
                tab { DeviceView() }
                    .tabItem { Label("Watch", systemImage: "applewatch") }
                    .tag(Router.Tab.device)
            }
            .sheet(item: $router.moment) { moment in
                TranscriptView(dayKey: moment.dayKey, focus: moment.date)
                    .environment(services)
            }
            .sheet(isPresented: $router.showSettings) {
                SettingsView().environment(services)
            }
            .environment(\.openURL, OpenURLAction { url in
                services.router.open(url) ? .handled : .systemAction
            })
            .onOpenURL { _ = services.router.open($0) }
            .animation(.snappy, value: services.player.isActive)
        }
    }

    /// Each tab gets its own navigation stack and the mini player above the tab bar.
    private func tab<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        NavigationStack { content() }
            .safeAreaInset(edge: .bottom) { MiniPlayerBar() }
    }
}
