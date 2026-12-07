import RecorderCore
import SwiftData
import SwiftUI

/// The home screen: one day at a time — what was captured, Claude's digest,
/// to-dos, and the day's conversations as cards.
struct DayFeedView: View {
    @Environment(AppServices.self) private var services
    @State private var dayKey = DayKey.string(for: Date())

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                DateStrip(selected: $dayKey)
                DayContent(dayKey: dayKey)
                    .id(dayKey)
            }
            .padding(.horizontal)
            .padding(.bottom, 80)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(Fmt.dayTitle(dayKey))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { services.router.showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Settings")
            }
            ToolbarItem(placement: .topBarTrailing) {
                DayMenu(dayKey: dayKey)
            }
        }
        .refreshable {
            services.transcription.kick(force: true)
            services.digests.autoRefresh(days: [dayKey])
        }
    }
}

// MARK: - Date strip

private struct DateStrip: View {
    @Binding var selected: String
    @Query private var chunks: [Chunk]

    private var days: [Date] {
        let today = Calendar.current.startOfDay(for: Date())
        return (0..<21).reversed().compactMap { Calendar.current.date(byAdding: .day, value: -$0, to: today) }
    }

    var body: some View {
        let recorded = Set(chunks.map(\.dayKey))
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(days, id: \.self) { day in
                        let key = DayKey.string(for: day)
                        let isSelected = key == selected
                        Button { selected = key } label: {
                            VStack(spacing: 4) {
                                Text(day.formatted(.dateTime.weekday(.narrow)))
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(isSelected ? Color.white.opacity(0.8) : Color.secondary)
                                Text(day.formatted(.dateTime.day()))
                                    .font(.headline)
                                Circle()
                                    .fill(recorded.contains(key) ? (isSelected ? Color.white : Color.accentColor) : .clear)
                                    .frame(width: 5, height: 5)
                            }
                            .frame(width: 42, height: 62)
                            .background(isSelected ? Color.accentColor : Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                        .id(key)
                    }
                }
            }
            .onAppear { proxy.scrollTo(selected, anchor: .trailing) }
        }
    }
}

// MARK: - Day menu

private struct DayMenu: View {
    @Environment(AppServices.self) private var services
    let dayKey: String
    @Query private var chunks: [Chunk]
    @Query private var sessions: [RecordingSession]
    @Query private var samples: [TelemetrySample]
    @Query private var segments: [TranscriptSegment]

    init(dayKey: String) {
        self.dayKey = dayKey
        _segments = Query(filter: #Predicate<TranscriptSegment> { $0.dayKey == dayKey }, sort: \TranscriptSegment.startedAt)
    }

    var body: some View {
        Menu {
            Button {
                Task { await services.digests.generate(dayKey: dayKey) }
            } label: { Label("Update summary", systemImage: "sparkles") }
            Button {
                services.transcription.retranscribe(dayKey: dayKey)
            } label: { Label("Re-transcribe day", systemImage: "waveform.badge.magnifyingglass") }
            ShareLink(item: export, preview: SharePreview("Saathi \(dayKey)")) {
                Label("Export day (audio + transcript)", systemImage: "square.and.arrow.up")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }

    private var export: DayExport {
        DayExport.make(
            summary: DaySummary(dayKey: dayKey, allChunks: chunks, allSessions: sessions, allSamples: samples),
            transcript: segments,
            digest: services.digests.digest(for: dayKey)?.digest
        )
    }
}

// MARK: - Day content

private struct DayContent: View {
    @Environment(AppServices.self) private var services
    let dayKey: String

    @Query private var chunks: [Chunk]
    @Query private var segments: [TranscriptSegment]
    @Query private var digests: [DayDigestRecord]
    @Query private var sessions: [RecordingSession]

    init(dayKey: String) {
        self.dayKey = dayKey
        _chunks = Query(filter: #Predicate<Chunk> { $0.dayKey == dayKey }, sort: \Chunk.startedAt)
        _segments = Query(filter: #Predicate<TranscriptSegment> { $0.dayKey == dayKey }, sort: \TranscriptSegment.startedAt)
        _digests = Query(filter: #Predicate<DayDigestRecord> { $0.dayKey == dayKey })
        _sessions = Query(filter: #Predicate<RecordingSession> { $0.endedAt == nil })
    }

    private var digestRecord: DayDigestRecord? { digests.first }
    private var digest: DayDigest? { digestRecord?.digest }
    private var isToday: Bool { dayKey == DayKey.string(for: Date()) }
    private var isLive: Bool {
        guard isToday, !sessions.isEmpty, let last = chunks.last else { return false }
        return Date().timeIntervalSince(last.endedAt) < 15 * 60
    }
    private var recorded: TimeInterval { chunks.reduce(0) { $0 + $1.durationSec } }
    private var spoken: TimeInterval { chunks.filter { !$0.isSilent }.reduce(0) { $0 + $1.durationSec } }

    var body: some View {
        if chunks.isEmpty {
            emptyState
        } else {
            header
            ProcessingStatus(dayKey: dayKey, hasTranscript: !segments.isEmpty)
            SummaryCard(dayKey: dayKey, record: digestRecord, newLines: newLines, hasTranscript: !segments.isEmpty)
            if let digest, !digest.actionItems.isEmpty {
                ActionItemsCard(dayKey: dayKey, items: digest.actionItems)
            }
            conversations
        }
    }

    private var newLines: Int {
        guard let record = digestRecord else { return segments.count }
        return segments.filter { $0.endedAt > record.coveredThrough }.count
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(Fmt.hours(recorded))
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                Spacer()
                if isLive { LivePill() }
            }
            Text("captured · \(Fmt.hours(spoken)) with sound")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Chip(text: "\(conversationCount) conversations", systemImage: "bubble.left.and.bubble.right")
                if let digest, !digest.actionItems.isEmpty {
                    Chip(text: "\(digest.actionItems.count) to-dos", systemImage: "checklist", tint: .orange)
                }
                if let first = chunks.first?.startedAt, let last = chunks.last?.endedAt {
                    Chip(text: Fmt.range(first, last), systemImage: "clock", tint: .secondary)
                }
            }
        }
        .card()
    }

    private var conversationCount: Int {
        digest?.conversations.count ?? ConversationGrouping.groups(segments).count
    }

    @ViewBuilder
    private var conversations: some View {
        if let digest, !digest.conversations.isEmpty {
            SectionTitle(title: "Conversations", systemImage: "bubble.left.and.bubble.right")
            ForEach(digest.conversations) { conversation in
                ConversationCard(
                    dayKey: dayKey,
                    start: DayDigest.date(conversation.start, on: dayKey),
                    end: DayDigest.date(conversation.end, on: dayKey),
                    title: conversation.title,
                    detail: conversation.summary,
                    tags: conversation.people + conversation.topics
                )
            }
        } else if !segments.isEmpty {
            SectionTitle(title: "Moments", systemImage: "waveform")
            ForEach(ConversationGrouping.groups(segments)) { group in
                ConversationCard(
                    dayKey: dayKey,
                    start: group.start,
                    end: group.end,
                    title: "\(group.lineCount) lines",
                    detail: group.preview,
                    tags: []
                )
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "applewatch.radiowaves.left.and.right")
                .font(.system(size: 44))
                .foregroundStyle(Color.accentColor)
            Text(isToday ? "Nothing captured yet today" : "No recordings this day")
                .font(.headline)
            Text(isToday ? "Open Saathi on your Apple Watch and tap Start. Audio arrives here every few minutes." : "Pick another day above.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 50)
        .card()
    }
}

// MARK: - Processing status

private struct ProcessingStatus: View {
    @Environment(AppServices.self) private var services
    let dayKey: String
    let hasTranscript: Bool

    var body: some View {
        let queue = services.transcription
        if let error = queue.blockingError {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Transcription paused").font(.subheadline.weight(.semibold))
                    Text(error).font(.caption).foregroundStyle(.secondary)
                    Button("Open Settings") { services.router.showSettings = true }
                        .font(.caption.weight(.semibold))
                }
            }
            .card()
        } else if queue.pendingCount > 0 {
            HStack(spacing: 10) {
                if queue.isRunning { ProgressView() } else { Image(systemName: "hourglass").foregroundStyle(.secondary) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(queue.isRunning ? "Transcribing…" : "Waiting to transcribe")
                        .font(.subheadline.weight(.semibold))
                    Text(statusDetail(queue))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !queue.isRunning {
                    Button("Start") { queue.kick(force: true) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            .card(padding: 12)
        }
    }

    private func statusDetail(_ queue: TranscriptionQueue) -> String {
        var text = "\(queue.pendingCount) audio chunk\(queue.pendingCount == 1 ? "" : "s") left"
        if let current = queue.currentChunkStart { text += " · now at \(Fmt.time(current))" }
        if !queue.isRunning && services.settings.transcribeOnlyWhileCharging { text += " · runs while charging" }
        return text
    }
}

// MARK: - Summary card

private struct SummaryCard: View {
    @Environment(AppServices.self) private var services
    let dayKey: String
    let record: DayDigestRecord?
    let newLines: Int
    let hasTranscript: Bool

    var body: some View {
        let digests = services.digests
        let running = digests.running.contains(dayKey)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Summary", systemImage: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Spacer()
                if running { ProgressView().controlSize(.small) }
            }

            if let digest = record?.digest {
                Text(digest.headline)
                    .font(.title3.weight(.semibold))
                Text(digest.overview)
                    .font(.body)
                    .foregroundStyle(Color.primary.opacity(0.85))
                if !digest.people.isEmpty {
                    FlowChips(items: digest.people, tint: .purple)
                }
                if !digest.decisions.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Decisions").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(digest.decisions, id: \.self) { Text("• \($0)").font(.subheadline) }
                    }
                }
                HStack {
                    Text("Updated \(record?.generatedAt.formatted(.relative(presentation: .named)) ?? "")" + (newLines > 0 ? " · \(newLines) new lines" : ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if newLines > 0 && !running {
                        Button("Update") { Task { await digests.generate(dayKey: dayKey) } }
                            .font(.caption.weight(.semibold))
                    }
                }
            } else if running {
                Text("Reading the day's transcript…")
                    .foregroundStyle(.secondary)
            } else if services.settings.anthropicKey == nil {
                Text("Connect Claude to get a daily summary, to-dos and conversation cards.")
                    .foregroundStyle(.secondary)
                Button("Add Claude API key") { services.router.showSettings = true }
                    .buttonStyle(.borderedProminent)
            } else if hasTranscript {
                Text("Turn today's transcript into a summary with conversations and to-dos.")
                    .foregroundStyle(.secondary)
                Button("Summarize this day") { Task { await digests.generate(dayKey: dayKey) } }
                    .buttonStyle(.borderedProminent)
            } else {
                Text("A summary appears once audio has been transcribed.")
                    .foregroundStyle(.secondary)
            }

            if let error = digests.errors[dayKey] {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .card()
    }
}

// MARK: - Action items

private struct ActionItemsCard: View {
    @Environment(AppServices.self) private var services
    let dayKey: String
    let items: [DayDigest.ActionItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("To-dos & commitments", systemImage: "checklist")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            ForEach(items) { item in
                Button {
                    if let date = DayDigest.date(item.time, on: dayKey) {
                        services.router.moment = .init(dayKey: dayKey, date: date)
                    }
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "circle").foregroundStyle(.orange).padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.text).font(.subheadline).foregroundStyle(.primary)
                            Text(caption(item)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .card()
    }

    private func caption(_ item: DayDigest.ActionItem) -> String {
        var parts: [String] = []
        if !item.owner.isEmpty { parts.append(item.owner == "me" ? "You" : item.owner) }
        if !item.due.isEmpty { parts.append("due \(item.due)") }
        if let date = DayDigest.date(item.time, on: dayKey) { parts.append("said at \(Fmt.time(date))") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Conversation card

struct ConversationCard: View {
    @Environment(AppServices.self) private var services
    let dayKey: String
    let start: Date?
    let end: Date?
    let title: String
    let detail: String
    let tags: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let start, let end {
                    Text(Fmt.range(start, end))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let start {
                    Button {
                        services.player.play(dayKey: dayKey, at: start)
                    } label: {
                        Image(systemName: "play.circle.fill").font(.title2)
                    }
                    .accessibilityLabel("Play")
                }
            }
            Text(title).font(.headline)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(4)
            if !tags.isEmpty {
                FlowChips(items: Array(tags.prefix(6)), tint: .teal)
            }
        }
        .card()
        .contentShape(Rectangle())
        .onTapGesture {
            if let start { services.router.moment = .init(dayKey: dayKey, date: start) }
        }
    }
}

// MARK: - Grouping without a digest

/// Splits a day's lines into "moments" wherever 5+ minutes pass without speech.
enum ConversationGrouping {
    struct Group: Identifiable {
        var start: Date
        var end: Date
        var lineCount: Int
        var preview: String
        var id: Date { start }
    }

    static func groups(_ segments: [TranscriptSegment], gap: TimeInterval = 5 * 60) -> [Group] {
        var groups: [Group] = []
        var current: [TranscriptSegment] = []
        func flush() {
            guard let first = current.first, let last = current.last else { return }
            let preview = current.prefix(3).map(\.text).joined(separator: " ")
            groups.append(Group(start: first.startedAt, end: last.endedAt, lineCount: current.count, preview: preview))
            current.removeAll()
        }
        for segment in segments {
            if let last = current.last, segment.startedAt.timeIntervalSince(last.endedAt) > gap { flush() }
            current.append(segment)
        }
        flush()
        return groups
    }
}
