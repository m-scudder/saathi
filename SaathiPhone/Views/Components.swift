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

extension Color {
    /// Surfaces that carry white text (user bubbles, the selected day, prominent
    /// buttons). Stays deep in dark mode so white text keeps 5.3:1.
    static let accentFill = Color("AccentFill")
}

/// A small capsule label. The text stays `.primary` for contrast; the tint only
/// colors the icon and the capsule behind it.
struct Chip: View {
    let text: String
    var systemImage: String?
    var tint: Color = .accentColor
    var body: some View {
        Label {
            Text(text).lineLimit(1).foregroundStyle(.primary)
        } icon: {
            if let systemImage { Image(systemName: systemImage).foregroundStyle(tint) }
        }
        .labelStyle(.titleAndIcon)
        .font(.caption.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(tint.opacity(0.14), in: Capsule())
    }
}

/// Red means recording, and only recording.
struct LivePill: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false
    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(.red)
                .frame(width: 8, height: 8)
                .opacity(pulse && !reduceMotion ? 0.35 : 1)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)
            Text("Recording")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.red.opacity(0.14), in: Capsule())
        .onAppear { pulse = true }
        .accessibilityElement(children: .combine)
    }
}

/// Problems (errors and warnings) read as orange icon + secondary text, so the
/// text keeps its contrast and the meaning doesn't rest on color alone.
struct WarningText: View {
    let text: String
    var body: some View {
        Label {
            Text(text).foregroundStyle(.secondary)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .font(.caption)
    }
}

/// A grid of flowing chips.
struct FlowChips: View {
    let items: [String]
    var systemImage: String?
    var tint: Color = .accentColor
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { chips }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) { chips }
            }
        }
    }

    private var chips: some View {
        ForEach(items, id: \.self) { Chip(text: $0, systemImage: systemImage, tint: tint) }
    }
}

/// People are always teal with a person icon; topics are neutral.
struct PeopleAndTopics: View {
    var people: [String]
    var topics: [String] = []
    var body: some View {
        if !people.isEmpty { FlowChips(items: people, systemImage: "person.fill", tint: .teal) }
        if !topics.isEmpty { FlowChips(items: topics, tint: .secondary) }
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

/// The floating player above the tab bar (iOS 17–26.0) and in the transcript sheet.
struct MiniPlayerBar: View {
    @Environment(AppServices.self) private var services

    var body: some View {
        if services.player.isActive {
            MiniPlayerControls()
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// The player's contents, without chrome. On iOS 26.1+ the tab bar's bottom
/// accessory provides the glass around it.
struct MiniPlayerControls: View {
    @Environment(AppServices.self) private var services

    var body: some View {
        let player = services.player
        HStack(spacing: 4) {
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
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.leading, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Now playing, \(player.dayKey.map(Fmt.dayTitle) ?? "")")
            .accessibilityValue(player.currentDate?.formatted(date: .omitted, time: .shortened) ?? "")
            .accessibilityHint("Opens the transcript")

            controlButton("Back 15 seconds", "gobackward.15") { player.skip(-15) }
            controlButton(player.isPlaying ? "Pause" : "Play", player.isPlaying ? "pause.fill" : "play.fill", font: .title3) {
                player.togglePause()
            }
            controlButton("Forward 15 seconds", "goforward.15") { player.skip(15) }
            controlButton("Close player", "xmark", font: .footnote.weight(.bold)) { player.stop() }
                .foregroundStyle(.secondary)
        }
    }

    private func controlButton(_ title: String, _ symbol: String, font: Font = .body, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(font)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
    }
}
