import RecorderCore
import SwiftUI

// MARK: - Card

struct CardModifier: ViewModifier {
    var padding: CGFloat = 16
    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

extension View {
    func card(padding: CGFloat = 16) -> some View { modifier(CardModifier(padding: padding)) }
}

struct SectionTitle: View {
    let title: String
    var systemImage: String?
    var body: some View {
        HStack(spacing: 6) {
            if let systemImage { Image(systemName: systemImage) }
            Text(title)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.secondary)
        .textCase(.uppercase)
        .padding(.horizontal, 4)
        .padding(.top, 8)
    }
}

struct Chip: View {
    let text: String
    var systemImage: String?
    var tint: Color = .accentColor
    var body: some View {
        Label {
            Text(text).lineLimit(1)
        } icon: {
            if let systemImage { Image(systemName: systemImage) }
        }
        .labelStyle(.titleAndIcon)
        .font(.caption.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(tint.opacity(0.12), in: Capsule())
        .foregroundStyle(tint)
    }
}

struct LivePill: View {
    @State private var pulse = false
    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(.red)
                .frame(width: 8, height: 8)
                .opacity(pulse ? 0.35 : 1)
                .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)
            Text("Recording")
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.red.opacity(0.12), in: Capsule())
        .foregroundStyle(.red)
        .onAppear { pulse = true }
    }
}

/// A grid of flowing chips.
struct FlowChips: View {
    let items: [String]
    var tint: Color = .accentColor
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { ForEach(items, id: \.self) { Chip(text: $0, tint: tint) } }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) { ForEach(items, id: \.self) { Chip(text: $0, tint: tint) } }
            }
        }
    }
}

// MARK: - Answer text with citation links

/// Renders Claude's markdown answer; "[YYYY-MM-DD HH:mm]" citations become
/// tappable links that open the transcript at that moment.
struct AnswerText: View {
    let text: String
    var body: some View {
        Text(attributed)
            .textSelection(.enabled)
            .tint(.accentColor)
    }

    private var attributed: AttributedString {
        let linked = Router.linkCitations(text)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: linked, options: options)) ?? AttributedString(text)
    }
}

// MARK: - Formatting

enum Fmt {
    static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    static func range(_ a: Date, _ b: Date) -> String { "\(time(a)) – \(time(b))" }

    static func dayTitle(_ dayKey: String) -> String {
        guard let start = DayKey.interval(for: dayKey)?.start else { return dayKey }
        if Calendar.current.isDateInToday(start) { return "Today" }
        if Calendar.current.isDateInYesterday(start) { return "Yesterday" }
        return start.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }

    static func hours(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h \(String(format: "%02d", minutes % 60))m"
    }
}

/// Highlights occurrences of `query` in `text`.
func highlighted(_ text: String, query: String) -> AttributedString {
    var result = AttributedString(text)
    let terms = query.split(whereSeparator: \.isWhitespace).map(String.init).filter { $0.count >= 2 }
    for term in terms {
        var searchRange = result.startIndex..<result.endIndex
        while let found = result[searchRange].range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) {
            result[found].backgroundColor = Color.yellow.opacity(0.35)
            result[found].font = Font.body.bold()
            searchRange = found.upperBound..<result.endIndex
        }
    }
    return result
}

// MARK: - Mini player

struct MiniPlayerBar: View {
    @Environment(AppServices.self) private var services

    var body: some View {
        let player = services.player
        if player.isActive {
            HStack(spacing: 14) {
                Button {
                    if let day = player.dayKey, let date = player.currentDate {
                        services.router.moment = .init(dayKey: day, date: date)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(player.dayKey.map(Fmt.dayTitle) ?? "")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(player.currentDate?.formatted(date: .omitted, time: .standard) ?? "—")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)

                Button { player.skip(-15) } label: { Image(systemName: "gobackward.15") }
                Button { player.togglePause() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.title3)
                }
                Button { player.skip(15) } label: { Image(systemName: "goforward.15") }
                Button { player.stop() } label: { Image(systemName: "xmark").font(.footnote.weight(.bold)) }
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
