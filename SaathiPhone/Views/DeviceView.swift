import RecorderCore
import SwiftData
import SwiftUI

/// Watch link, recording health and battery: the milestone-1 numbers.
struct DeviceView: View {
    @Environment(ChunkStore.self) private var store
    @Query private var chunks: [Chunk]
    @Query private var sessions: [RecordingSession]
    @Query(sort: \TelemetrySample.timestamp) private var samples: [TelemetrySample]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let summary = DaySummary(
                dayKey: DayKey.string(for: context.date),
                allChunks: chunks, allSessions: sessions, allSamples: samples, now: context.date
            )
            List {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(summary.totalRecorded.hms)
                            .font(.system(size: 44, weight: .bold, design: .rounded))
                        Text("recorded today")
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("Kept (non-silent)", value: summary.keptDuration.hms)
                    LabeledContent("Silent chunks dropped", value: "\(summary.silentCount)")
                    LabeledContent("Gaps > 10 min", value: summary.gaps.isEmpty ? "none" : "\(summary.gaps.count) · \(summary.gapTotal.hms)")
                    LabeledContent("Last chunk received") {
                        if let last = summary.lastChunkReceivedAt {
                            Text(last, style: .relative) + Text(" ago")
                        } else {
                            Text("—")
                        }
                    }
                }

                Section("Battery drain") {
                    LabeledContent("While recording", value: rate(summary.drain.recordingPercentPerHour, hours: summary.drain.recordingHoursMeasured))
                    LabeledContent("While idle", value: rate(summary.drain.idlePercentPerHour, hours: summary.drain.idleHoursMeasured))
                    if let drain = summary.drain.recordingPercentPerHour, drain > 0 {
                        LabeledContent("Projected 100% → 0%", value: "\((100 / drain * 3600).hms)")
                    }
                }

                if !summary.gaps.isEmpty {
                    Section("Gaps") {
                        ForEach(summary.gaps) { gap in
                            LabeledContent {
                                Text(gap.duration.hms)
                            } label: {
                                Text("\(gap.start.formatted(date: .omitted, time: .shortened)) – \(gap.end.formatted(date: .omitted, time: .shortened))")
                            }
                        }
                    }
                }

                Section("Sessions") {
                    if summary.sessions.isEmpty {
                        Text("No recording sessions today").foregroundStyle(.secondary)
                    }
                    ForEach(summary.sessions) { session in
                        VStack(alignment: .leading) {
                            Text("\(session.startedAt.formatted(date: .omitted, time: .shortened)) – \(session.endedAt?.formatted(date: .omitted, time: .shortened) ?? "running")")
                            if let reason = session.stopReason {
                                Text("Stopped: \(reason)").font(.caption).foregroundStyle(reason == StopReason.user.rawValue ? Color.secondary : Color.orange)
                            }
                        }
                    }
                }

                Section("Details") {
                    NavigationLink {
                        BatteryView(dayKey: DayKey.string(for: Date()))
                    } label: { Label("Battery chart", systemImage: "battery.75percent") }
                    NavigationLink {
                        DaysView()
                    } label: { Label("Recordings by day", systemImage: "waveform") }
                }

                Section("Watch link") {
                    LabeledContent("Paired", value: store.link.isPaired ? "yes" : "no")
                    LabeledContent("Watch app installed", value: store.link.isWatchAppInstalled ? "yes" : "no")
                    LabeledContent("Session activated", value: store.link.activated ? "yes" : "no")
                }
            }
            .navigationTitle("Watch & battery")
            .toolbar {
                if !summary.chunks.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        ShareLink(item: DayExport.make(summary: summary), preview: SharePreview("Saathi \(summary.dayKey)")) {
                            Label("Export", systemImage: "square.and.arrow.up")
                        }
                    }
                }
            }
        }
    }

    private func rate(_ value: Double?, hours: Double) -> String {
        guard let value else { return "no data yet" }
        return String(format: "%.1f %%/h  (%.1f h measured)", value, hours)
    }
}
