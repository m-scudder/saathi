import Charts
import RecorderCore
import SwiftData
import SwiftUI

/// Watch battery % over one day, with recording sessions shaded, plus the
/// computed drain rate while recording vs idle.
struct BatteryView: View {
    @State private var dayKey: String

    @Query private var chunks: [Chunk]
    @Query private var sessions: [RecordingSession]
    @Query(sort: \TelemetrySample.timestamp) private var samples: [TelemetrySample]

    init(dayKey: String) {
        _dayKey = State(initialValue: dayKey)
    }

    var body: some View {
        let summary = DaySummary(dayKey: dayKey, allChunks: chunks, allSessions: sessions, allSamples: samples)
        let points = summary.samples.filter { $0.batteryLevel >= 0 }

        List {
            Section {
                if points.isEmpty {
                    ContentUnavailableView("No telemetry for \(dayKey)", systemImage: "battery.0percent")
                } else {
                    chart(summary: summary, points: points)
                        .frame(height: 260)
                        .padding(.vertical, 8)
                }
            } header: {
                dayPicker
            } footer: {
                Text("Shaded areas and large red points: recording. Small gray points: idle. The Watch takes a reading every 5 minutes while Saathi runs, and at every start and stop.")
            }

            Section("Drain") {
                row("While recording", summary.drain.recordingPercentPerHour, summary.drain.recordingHoursMeasured)
                row("While idle", summary.drain.idlePercentPerHour, summary.drain.idleHoursMeasured)
            }
        }
        .navigationTitle("Battery")
    }

    private func chart(summary: DaySummary, points: [TelemetrySample]) -> some View {
        Chart {
            ForEach(summary.recordingPeriods) { period in
                RectangleMark(
                    xStart: .value("Start", period.start),
                    xEnd: .value("End", period.end),
                    yStart: .value("Min", 0),
                    yEnd: .value("Max", 100)
                )
                .foregroundStyle(.red.opacity(0.12))
            }
            ForEach(points) { sample in
                LineMark(
                    x: .value("Time", sample.timestamp),
                    y: .value("Battery %", sample.batteryLevel * 100)
                )
                .interpolationMethod(.linear)
                PointMark(
                    x: .value("Time", sample.timestamp),
                    y: .value("Battery %", sample.batteryLevel * 100)
                )
                .symbolSize(sample.isRecording ? 24 : 12)
                .foregroundStyle(sample.isRecording ? Color.red : Color.gray)
            }
        }
        .chartYScale(domain: 0...100)
        .chartYAxisLabel("%")
    }

    private var dayPicker: some View {
        HStack {
            Button { shift(-1) } label: { Image(systemName: "chevron.left").frame(minWidth: 44, minHeight: 44) }
                .accessibilityLabel("Previous day")
            Spacer()
            Text(Fmt.dayTitle(dayKey)).font(.headline)
            Spacer()
            Button { shift(1) } label: { Image(systemName: "chevron.right").frame(minWidth: 44, minHeight: 44) }
                .accessibilityLabel("Next day")
                .disabled(dayKey >= DayKey.string(for: Date()))
        }
        .buttonStyle(.borderless)
    }

    private func shift(_ days: Int) {
        guard let start = DayKey.interval(for: dayKey)?.start,
              let next = Calendar.current.date(byAdding: .day, value: days, to: start.addingTimeInterval(3600))
        else { return }
        dayKey = DayKey.string(for: next)
    }

    private func row(_ title: String, _ value: Double?, _ hours: Double) -> some View {
        LabeledContent(title) {
            if let value {
                Text(String(format: "%.1f %%/h over %.1f h", value, hours))
            } else {
                Text("No data")
            }
        }
    }
}
