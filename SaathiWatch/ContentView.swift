import RecorderCore
import SwiftUI

struct ContentView: View {
    let model: WatchAppModel

    private var recorder: WatchRecorder { model.recorder }
    private var transfers: TransferQueue { model.transfers }

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                startStopButton

                TimelineView(.periodic(from: .now, by: 1)) { context in
                    VStack(spacing: 4) {
                        Text(elapsedText(at: context.date))
                            .font(.system(.title2, design: .rounded).monospacedDigit())
                        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
                            row("Chunks", "\(recorder.chunksCaptured)" + (recorder.silentChunksDropped > 0 ? " (\(recorder.silentChunksDropped) silent)" : ""))
                            row("Battery", batteryText)
                            row("Pending", "\(transfers.pendingCount)")
                            row("Last sync", lastSyncText(at: context.date))
                        }
                        .font(.footnote)
                    }
                }

                if let error = recorder.lastError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                } else if let reason = recorder.lastStopReason, !reason.isUserInitiated, recorder.status == .idle {
                    Text("Last stop: \(reason.displayText)")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private var startStopButton: some View {
        Button {
            if recorder.isRecording {
                recorder.stop(reason: .user)
            } else {
                Task { await recorder.start() }
            }
        } label: {
            Text(buttonTitle)
                .font(.title3.bold())
                .frame(maxWidth: .infinity, minHeight: 64)
        }
        .tint(recorder.isRecording ? .red : .green)
        .disabled(recorder.status == .starting || recorder.status == .stopping)
    }

    private var buttonTitle: String {
        switch recorder.status {
        case .idle: "Start"
        case .starting: "Starting…"
        case .recording: "Stop"
        case .stopping: "Stopping…"
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value)
        }
    }

    private func elapsedText(at now: Date) -> String {
        guard recorder.isRecording, let start = recorder.sessionStartedAt else { return "00:00:00" }
        let total = Int(now.timeIntervalSince(start))
        return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    private var batteryText: String {
        let level = Battery.level
        guard level >= 0 else { return "—" }
        return "\(Int((level * 100).rounded()))%" + (Battery.isCharging ? " ⚡︎" : "")
    }

    private func lastSyncText(at now: Date) -> String {
        guard let last = transfers.lastSyncAt else { return "never" }
        let minutes = Int(now.timeIntervalSince(last) / 60)
        if minutes < 1 { return "just now" }
        if minutes < 60 { return "\(minutes)m ago" }
        return last.formatted(date: .omitted, time: .shortened)
    }
}
