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
                        if let elapsed = elapsedText(at: context.date) {
                            Text(elapsed)
                                .font(.system(.title2, design: .rounded).monospacedDigit())
                                .accessibilityLabel("Recording for \(elapsed)")
                        } else {
                            Text("Not recording")
                                .font(.headline)
                                .foregroundStyle(.secondary)
                        }
                        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
                            row("Clips", "\(recorder.chunksCaptured)" + (recorder.silentChunksDropped > 0 ? " (\(recorder.silentChunksDropped) silent)" : ""))
                            GridRow {
                                Text("Battery").foregroundStyle(.secondary)
                                batteryView
                            }
                            .accessibilityElement(children: .combine)
                            row("To sync", "\(transfers.pendingCount)")
                            row("Last sync", lastSyncText(at: context.date))
                        }
                        .font(.footnote)
                    }
                }

                if let error = recorder.lastError {
                    problem(error)
                } else if let reason = recorder.lastStopReason, !reason.isUserInitiated, recorder.status == .idle {
                    problem("Last stop: \(reason.displayText)")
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
        .accessibilityElement(children: .combine)
    }

    /// Red belongs to the Stop button; problems are an orange icon with plain text.
    private func problem(_ text: String) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .font(.footnote)
    }

    private func elapsedText(at now: Date) -> String? {
        guard recorder.isRecording, let start = recorder.sessionStartedAt else { return nil }
        let total = Int(now.timeIntervalSince(start))
        return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    @ViewBuilder
    private var batteryView: some View {
        let level = Battery.level
        if level < 0 {
            Text("—").accessibilityLabel("Unknown")
        } else {
            HStack(spacing: 3) {
                Text("\(Int((level * 100).rounded()))%")
                if Battery.isCharging {
                    Image(systemName: "bolt.fill")
                        .foregroundStyle(.green)
                        .accessibilityLabel("Charging")
                }
            }
        }
    }

    private func lastSyncText(at now: Date) -> String {
        guard let last = transfers.lastSyncAt else { return "Never" }
        let minutes = Int(now.timeIntervalSince(last) / 60)
        if minutes < 1 { return "Just now" }
        if minutes < 60 { return "\(minutes)m ago" }
        return last.formatted(date: .omitted, time: .shortened)
    }
}
