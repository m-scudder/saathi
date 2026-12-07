import RecorderCore
import SwiftData
import SwiftUI

@main
struct SaathiPhoneApp: App {
    @State private var store: ChunkStore

    init() {
        let store = ChunkStore()
        // Activate in init, not in a view: the system may launch the app in
        // the background just to deliver a transfer, with no UI created.
        store.activate()
        _store = State(initialValue: store)
        Log.app.info("Launch")
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
        }
        .modelContainer(store.container)
    }
}

struct RootView: View {
    var body: some View {
        TabView {
            NavigationStack { TodayView() }
                .tabItem { Label("Today", systemImage: "waveform") }
            NavigationStack { DaysView() }
                .tabItem { Label("Days", systemImage: "calendar") }
            NavigationStack { BatteryView(dayKey: DayKey.string(for: Date())) }
                .tabItem { Label("Battery", systemImage: "battery.75percent") }
        }
    }
}
