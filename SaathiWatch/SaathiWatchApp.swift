import SwiftUI
import os

/// Wires the three components together and owns them for the app's lifetime.
@MainActor
@Observable
final class WatchAppModel {
    let transfers = TransferQueue()
    let telemetry = TelemetryLogger()
    let recorder: WatchRecorder

    init() {
        recorder = WatchRecorder(transfers: transfers, telemetry: telemetry)
        telemetry.snapshotProvider = { [unowned self] in
            .init(isRecording: self.recorder.isRecording, pendingTransfers: self.transfers.pendingCount)
        }
    }

    @ObservationIgnored private var launched = false

    func launch() {
        guard !launched else { return }
        launched = true
        Log.app.info("Launch")
        Battery.enableMonitoring()
        Alerts.configure()
        recorder.recoverAfterLaunch()
        transfers.activate() // pending queue is retried once activation completes
        telemetry.append(trigger: "launch")
        telemetry.startTimer()
    }

    func becameActive() {
        Log.app.info("Scene active")
        telemetry.append(trigger: "active")
        transfers.retryAll()
    }
}

@main
struct SaathiWatchApp: App {
    @State private var model = WatchAppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .task { model.launch() }
        }
        .onChange(of: scenePhase) { _, phase in
            Log.app.info("Scene phase -> \(String(describing: phase), privacy: .public)")
            if phase == .active { model.becameActive() }
        }
    }
}
