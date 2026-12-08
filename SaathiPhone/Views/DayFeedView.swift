import RecorderCore
import SwiftData
import SwiftUI

/// The home screen: one day at a time — what was captured, Claude's digest,
/// to-dos, and the day's conversations as cards.
struct DayFeedView: View {
    @Environment(AppServices.self) private var services
    @State private var dayKey = DayKey.string(for: Date())
    @State private var showCalendar = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                DateStrip(selected: $dayKey)
                DayContent(dayKey: dayKey)
                    .id(dayKey)
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(Fmt.dayTitle(dayKey))
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showCalendar = true } label: { Label("Choose Day", systemImage: "calendar") }
                    .popover(isPresented: $showCalendar) {
                        DatePicker("Day", selection: selectedDate, in: ...Date(), displayedComponents: .date)
                            .datePickerStyle(.graphical)
                            .labelsHidden()
                            .padding()
                            .frame(minWidth: 320)
                            .presentationCompactAdaptation(.popover)
                    }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { services.router.showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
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

    private var selectedDate: Binding<Date> {
        Binding(
            get: { DayKey.interval(for: dayKey)?.start ?? Date() },
            set: { date in
                dayKey = DayKey.string(for: date)
                showCalendar = false
            }
        )
    }
}

// MARK: - Date strip

private struct DateStrip: View {
    @Binding var selected: String
    @Query private var chunks: [Chunk]
    @ScaledMetric(relativeTo: .headline) private var cellWidth: CGFloat = 42
    @ScaledMetric(relativeTo: .headline) private var cellHeight: CGFloat = 62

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
                        let hasRecording = recorded.contains(key)
                        Button { selected = key } label: {
                            VStack(spacing: 4) {
                                Text(day.formatted(.dateTime.weekday(.narrow)))
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(isSelected ? Color.white : Color.secondary)
                                Text(day.formatted(.dateTime.day()))
                                    .font(.headline)
                                Circle()
                                    .fill(hasRecording ? (isSelected ? Color.white : Color.accentColor) : .clear)
                                    .frame(width: 5, height: 5)
                            }
                            .frame(minWidth: cellWidth, minHeight: cellHeight)
                            .padding(.horizontal, 2)
                            .background(isSelected ? Color.accentFill : Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(day.formatted(date: .complete, time: .omitted))
                        .accessibilityValue(hasRecording ? "Has recordings" : "No recordings")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .id(key)
                    }
                }
            }
            .onAppear { proxy.scrollTo(selected, anchor: .trailing) }
            .onChange(of: selected) { _, key in
                withAnimation { proxy.scrollTo(key, anchor: .center) }
            }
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
    @State private var confirmRetranscribe = false

    init(dayKey: String) {
        self.dayKey = dayKey
        _segments = Query(filter: #Predicate<TranscriptSegment> { $0.dayKey == dayKey }, sort: \TranscriptSegment.startedAt)
    }

    var body: some View {
        Menu {
            Button {
                Task { await services.digests.generate(dayKey: dayKey) }
            } label: { Label("Update Summary", systemImage: "sparkles") }
            Button {
                confirmRetranscribe = true
            } label: { Label("Re-transcribe Day", systemImage: "waveform.badge.magnifyingglass") }
            ShareLink(item: export, preview: SharePreview("Saathi \(dayKey)")) {
                Label("Export Day (Audio + Transcript)", systemImage: "square.and.arrow.up")
            }
        } label: {
            Label("Day Options", systemImage: "ellipsis.circle")
        }
        .confirmationDialog("Re-transcribe \(Fmt.dayTitle(dayKey))?", isPresented: $confirmRetranscribe, titleVisibility: .visible) {
            Button("Re-transcribe", role: .destructive) { services.transcription.retranscribe(dayKey: dayKey) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces the day's \(segments.count) transcript lines with a new transcription. Summaries update afterwards.")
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
    @ScaledMetric(relativeTo: .largeTitle) private var emptyIconSize: CGFloat = 44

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

    /// The day's headline leads; the hours captured are supporting detail.
    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(digest?.headline ?? "\(Fmt.hours(recorded)) captured")
                    .font(.title2.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if isLive { LivePill() }
            }
            DayTimeline(dayKey: dayKey, chunks: chunks, isLive: isLive)
            chipRow
        }
        .card()
    }

    private var chipRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { chips }
            ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 6) { chips } }
        }
    }

    @ViewBuilder
    private var chips: some View {
        Chip(text: "\(Fmt.hours(spoken)) of speech", systemImage: "waveform", tint: .accentColor)
        Chip(text: "\(conversationCount) conversations", systemImage: "bubble.left.and.bubble.right", tint: .accentColor)
        if let digest, !digest.actionItems.isEmpty {
            Chip(text: "\(digest.actionItems.count) to-dos", systemImage: "checklist", tint: .accentColor)
        }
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
                    people: conversation.people,
                    topics: conversation.topics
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
                    detail: group.preview
                )
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "applewatch.radiowaves.left.and.right")
                .font(.system(size: emptyIconSize))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text(isToday ? "Nothing captured yet today" : "No recordings this day")
                .font(.headline)
            Text(isToday ? "Open Saathi on your Apple Watch and tap Start. Audio arrives here every few minutes." : "Pick another day above, or tap the calendar to go further back.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 50)
        .card()
    }
}

// MARK: - Day timeline

/// The day as a bar from first to last recording: speech in the accent color,
/// silence in gray, gaps empty. Tap anywhere to open the transcript there.
private struct DayTimeline: View {
    @Environment(AppServices.self) private var services
    let dayKey: String
    let chunks: [Chunk]
    let isLive: Bool
    @ScaledMetric(relativeTo: .caption) private var barHeight: CGFloat = 14

    private var range: ClosedRange<Date>? {
        guard let first = chunks.first?.startedAt, let last = chunks.map(\.endedAt).max() else { return nil }
        let calendar = Calendar.current
        let start = calendar.dateInterval(of: .hour, for: first)?.start ?? first
        let endBase = isLive ? max(last, Date()) : last
        let end = calendar.dateInterval(of: .hour, for: endBase)?.end ?? endBase
        return start...max(end, start.addingTimeInterval(3600))
    }

    var body: some View {
        if let range {
            VStack(spacing: 4) {
                GeometryReader { geo in
                    Canvas { context, size in
                        let span = range.upperBound.timeIntervalSince(range.lowerBound)
                        let track = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 4)
                        context.fill(track, with: .color(Color(.tertiarySystemFill)))
                        context.clip(to: track)
                        for chunk in chunks {
                            let x0 = chunk.startedAt.timeIntervalSince(range.lowerBound) / span * size.width
                            let x1 = chunk.endedAt.timeIntervalSince(range.lowerBound) / span * size.width
                            let rect = CGRect(x: x0, y: 0, width: max(1, x1 - x0), height: size.height)
                            context.fill(Path(rect), with: .color(chunk.isSilent ? Color(.systemGray3) : Color.accentColor))
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        let fraction = min(max(location.x / geo.size.width, 0), 1)
                        let span = range.upperBound.timeIntervalSince(range.lowerBound)
                        open(at: range.lowerBound.addingTimeInterval(fraction * span))
                    }
                }
                .frame(height: barHeight)

                HStack {
                    Text(Fmt.time(range.lowerBound))
                    Spacer()
                    Text(isLive ? "Now" : Fmt.time(range.upperBound))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Day timeline")
            .accessibilityValue("Recorded from \(Fmt.time(range.lowerBound)) to \(isLive ? "now" : Fmt.time(range.upperBound))")
            .accessibilityHint("Opens the transcript")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { open(at: chunks.first { !$0.isSilent }?.startedAt ?? range.lowerBound) }
        }
    }

    private func open(at date: Date) {
        services.router.moment = .init(dayKey: dayKey, date: date)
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
                    .accessibilityHidden(true)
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
        var text = "\(queue.pendingCount) clip\(queue.pendingCount == 1 ? "" : "s") left"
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
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if running { ProgressView().controlSize(.small) }
            }

            if let digest = record?.digest {
                Text(digest.overview)
                    .font(.body)
                    .foregroundStyle(.primary)
                PeopleAndTopics(people: digest.people)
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
                Text("Written by AI from your transcript, so details can be wrong. Tap a to-do or conversation to hear the moment.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if running {
                Text("Reading the day's transcript…")
                    .foregroundStyle(.secondary)
            } else if !digests.isReady {
                Text(services.settings.assistantEngine == .claude
                    ? "Connect Claude to get a daily summary, to-dos and conversation cards."
                    : "Download the on-device model to get a daily summary, to-dos and conversation cards.")
                    .foregroundStyle(.secondary)
                Button(services.settings.assistantEngine == .claude ? "Add Claude API Key" : "Download Model in Settings") { services.router.showSettings = true }
                    .buttonStyle(.borderedProminent)
                    .tint(.accentFill)
            } else if hasTranscript {
                Text("Turn this day's transcript into a summary with conversations and to-dos.")
                    .foregroundStyle(.secondary)
                Button("Summarize This Day") { Task { await digests.generate(dayKey: dayKey) } }
                    .buttonStyle(.borderedProminent)
                    .tint(.accentFill)
            } else {
                Text("A summary appears once audio has been transcribed.")
                    .foregroundStyle(.secondary)
            }

            if let error = digests.errors[dayKey] {
                WarningText(text: error)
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
            Label("To-dos & Commitments", systemImage: "checklist")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .accessibilityAddTraits(.isHeader)
            ForEach(items) { item in
                Button {
                    if let date = DayDigest.date(item.time, on: dayKey) {
                        services.router.moment = .init(dayKey: dayKey, date: date)
                    }
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "circle").foregroundStyle(.secondary).padding(.top, 2)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.text).font(.subheadline).foregroundStyle(.primary)
                            Text(caption(item)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Opens the transcript where this was said")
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

/// Tapping the card opens the transcript; the play button starts audio. For
/// VoiceOver the card is one button with a "Play" action.
struct ConversationCard: View {
    @Environment(AppServices.self) private var services
    let dayKey: String
    let start: Date?
    let end: Date?
    let title: String
    let detail: String
    var people: [String] = []
    var topics: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let start, let end {
                    Text(Fmt.range(start, end))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if start != nil {
                    Button(action: play) {
                        Image(systemName: "play.circle.fill")
                            .font(.title2)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .padding(-10)
                    .accessibilityLabel("Play")
                }
            }
            Text(title).font(.headline)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(4)
            PeopleAndTopics(people: Array(people.prefix(4)), topics: Array(topics.prefix(3)))
        }
        .card()
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityHint("Opens the transcript")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
        .accessibilityAction(named: "Play") { play() }
    }

    private var accessibilityText: String {
        var parts = [title]
        if let start, let end { parts.append(Fmt.range(start, end)) }
        parts.append(detail)
        if !people.isEmpty { parts.append("With " + people.joined(separator: ", ")) }
        return parts.joined(separator: ". ")
    }

    private func open() {
        if let start { services.router.moment = .init(dayKey: dayKey, date: start) }
    }

    private func play() {
        if let start { services.player.play(dayKey: dayKey, at: start) }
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
