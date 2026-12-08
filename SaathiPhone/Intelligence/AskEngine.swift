import Foundation
import Observation
import os
import RecorderCore
import SwiftData

/// "Ask about your day": a Claude tool-use loop over the local transcript
/// store. Claude decides what to look up (search, read a time range, read a
/// day's digest); the tools run here on the phone against SwiftData, and only
/// the lines Claude asks for are sent.
@MainActor
@Observable
final class AskEngine {
    struct Item: Identifiable, Equatable {
        enum Kind: Equatable {
            case user
            case assistant
            /// "Searching transcripts for …"
            case activity
            case error
        }
        let id = UUID()
        var kind: Kind
        var text: String
    }

    private(set) var items: [Item] = []
    private(set) var isWorking = false

    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private var history: [JSONValue] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    private var context: ModelContext { container.mainContext }

    static let maxIterations = 10

    static let systemPrompt = """
    You are Saathi, a personal memory assistant. The user wears an Apple Watch that records their day; \
    the audio is transcribed automatically (Hindi, English and mixed Hinglish, with recognition errors \
    and unlabelled speakers) and summarised per day. Answer the user's questions about what they heard, \
    said, discussed, agreed to or need to do, using the tools to look things up — never answer from \
    assumption. Search with several phrasings, including Hindi words in both Devanagari and romanized \
    form when relevant, and read the surrounding transcript before concluding.

    Cite the moments you rely on as [YYYY-MM-DD HH:mm] exactly in that format; the app turns them into \
    links that play the audio. Be concise and direct. If the transcripts don't contain the answer, say so \
    plainly and suggest what the user could search for.
    """

    init(container: ModelContainer, settings: AppSettings) {
        self.container = container
        self.settings = settings
    }

    func reset() {
        task?.cancel()
        items = []
        history = []
        isWorking = false
    }

    func stop() {
        task?.cancel()
    }

    func ask(_ question: String) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isWorking else { return }
        guard let key = settings.anthropicKey else {
            items.append(Item(kind: .error, text: "Add your Claude API key in Settings to ask questions."))
            return
        }
        items.append(Item(kind: .user, text: question))
        // The current time goes in the user turn (not the system prompt) so
        // the cached prefix stays stable across days.
        let now = Date().formatted(.dateTime.weekday(.wide).year().month().day().hour().minute())
        history.append(["role": "user", "content": .string("(Now: \(now), time zone \(TimeZone.current.identifier))\n\n\(question)")])

        isWorking = true
        let client = ClaudeClient(apiKey: key, model: settings.claudeModel.rawValue)
        task = Task { [weak self] in
            await self?.run(client: client)
            self?.isWorking = false
        }
    }

    private func run(client: ClaudeClient) async {
        for _ in 0..<Self.maxIterations {
            if Task.isCancelled { return }
            let answerIndex = items.count
            items.append(Item(kind: .assistant, text: ""))

            let body: [String: JSONValue] = [
                "system": .string(Self.systemPrompt),
                "tools": .array(AskTools.definitions),
                "messages": .array(history),
                "output_config": ["effort": "medium"],
                "cache_control": ["type": "ephemeral"],
            ]
            let message: ClaudeClient.Message
            do {
                message = try await client.send(body: body) { [weak self] delta in
                    guard let self, answerIndex < self.items.count else { return }
                    self.items[answerIndex].text += delta
                }
            } catch {
                dropEmptyAnswer(at: answerIndex)
                if !(error is CancellationError) {
                    items.append(Item(kind: .error, text: error.localizedDescription))
                }
                // Keep history valid: the last turn is the user's, so it can be retried by asking again.
                rollBackToLastUserTurn()
                return
            }

            // Replace streamed text with the final text (identical unless a fallback model took over).
            if answerIndex < items.count { items[answerIndex].text = message.text }
            dropEmptyAnswer(at: answerIndex)
            history.append(["role": "assistant", "content": .array(message.contentForHistory)])

            switch message.stopReason {
            case "tool_use":
                var results: [JSONValue] = []
                for call in message.toolUses {
                    items.append(Item(kind: .activity, text: AskTools.activityText(name: call.name, input: call.input)))
                    let output: String
                    var isError = false
                    if let input = call.input {
                        do {
                            output = try AskTools.run(name: call.name, input: input, context: context)
                        } catch {
                            output = "Error: \(error.localizedDescription)"
                            isError = true
                        }
                    } else {
                        output = "INVALID_JSON: the tool input was not valid JSON. Call the tool again."
                        isError = true
                    }
                    results.append([
                        "type": "tool_result",
                        "tool_use_id": .string(call.id),
                        "content": .string(output),
                        "is_error": .bool(isError),
                    ])
                }
                history.append(["role": "user", "content": .array(results)])
            case "refusal":
                items.append(Item(kind: .error, text: "Claude declined to answer this."))
                return
            case "max_tokens":
                items.append(Item(kind: .error, text: "The answer was cut off."))
                return
            default:
                return
            }
        }
        items.append(Item(kind: .error, text: "Stopped after \(Self.maxIterations) lookups. Try a more specific question."))
    }

    private func dropEmptyAnswer(at index: Int) {
        if index < items.count, items[index].kind == .assistant, items[index].text.isEmpty {
            items.remove(at: index)
        }
    }

    private func rollBackToLastUserTurn() {
        // Remove a trailing assistant tool_use turn without results, if any.
        while let last = history.last, last["role"]?.string == "assistant" {
            history.removeLast()
        }
        // A trailing user turn made only of tool results can't stand alone either.
        if let last = history.last, last["content"]?.array?.first?["type"]?.string == "tool_result" {
            history.removeLast()
            rollBackToLastUserTurn()
        }
    }
}

// MARK: - Tools

enum AskTools {
    static let definitions: [JSONValue] = {
        do {
            return try JSONValue.parse(definitionsJSON).array ?? []
        } catch {
            preconditionFailure("Bad tool definitions: \(error)")
        }
    }()

    private static let definitionsJSON = #"""
    [
      {
        "name": "list_days",
        "description": "Lists the most recent recorded days with hours recorded, number of transcript lines and the day's headline if summarised. Use to orient yourself or to find which days exist.",
        "eager_input_streaming": true,
        "input_schema": {"type": "object", "properties": {"limit": {"type": "integer", "description": "How many days, newest first (default 14, max 60)."}}}
      },
      {
        "name": "get_day_digest",
        "description": "Returns the stored summary of a day: headline, overview, conversations with times, action items, decisions and people. Fast way to answer questions about a whole day; read the transcript for details.",
        "eager_input_streaming": true,
        "input_schema": {"type": "object", "properties": {"date": {"type": "string", "description": "YYYY-MM-DD"}}, "required": ["date"]}
      },
      {
        "name": "search_transcripts",
        "description": "Keyword search over transcript lines. Returns matching lines (date, time, text), best matches first, with the line before and after for context. Several keywords are OR-ed and lines matching more of them rank higher. Search for distinctive words: names, places, numbers, topics. Try Hindi spellings in Devanagari and romanized forms.",
        "eager_input_streaming": true,
        "input_schema": {"type": "object", "properties": {
          "query": {"type": "string", "description": "Space-separated keywords."},
          "from_date": {"type": "string", "description": "Optional YYYY-MM-DD lower bound."},
          "to_date": {"type": "string", "description": "Optional YYYY-MM-DD upper bound (inclusive)."}
        }, "required": ["query"]}
      },
      {
        "name": "get_transcript",
        "description": "Returns the transcript of one day between two times, one line per utterance with timestamps. Use to read a conversation in full once you know roughly when it happened.",
        "eager_input_streaming": true,
        "input_schema": {"type": "object", "properties": {
          "date": {"type": "string", "description": "YYYY-MM-DD"},
          "from_time": {"type": "string", "description": "HH:mm (24h)"},
          "to_time": {"type": "string", "description": "HH:mm (24h)"}
        }, "required": ["date", "from_time", "to_time"]}
      }
    ]
    """#

    struct ToolError: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    static func activityText(name: String, input: JSONValue?) -> String {
        switch name {
        case "search_transcripts": "Searching for “\(input?["query"]?.string ?? "")”"
        case "get_transcript": "Reading \(input?["date"]?.string ?? "") \(input?["from_time"]?.string ?? "")–\(input?["to_time"]?.string ?? "")"
        case "get_day_digest": "Reading summary of \(input?["date"]?.string ?? "")"
        case "list_days": "Looking at recent days"
        default: name
        }
    }

    @MainActor
    static func run(name: String, input: JSONValue, context: ModelContext) throws -> String {
        switch name {
        case "list_days":
            return listDays(limit: Int(input["limit"]?.number ?? 14), context: context)
        case "get_day_digest":
            guard let date = input["date"]?.string else { throw ToolError(message: "date is required") }
            return dayDigest(date: date, context: context)
        case "search_transcripts":
            guard let query = input["query"]?.string else { throw ToolError(message: "query is required") }
            return search(query: query, from: input["from_date"]?.string, to: input["to_date"]?.string, context: context)
        case "get_transcript":
            guard let date = input["date"]?.string, let from = input["from_time"]?.string, let to = input["to_time"]?.string else {
                throw ToolError(message: "date, from_time and to_time are required")
            }
            return try transcript(date: date, from: from, to: to, context: context)
        default:
            throw ToolError(message: "Unknown tool \(name)")
        }
    }

    @MainActor
    private static func listDays(limit: Int, context: ModelContext) -> String {
        let chunks = (try? context.fetch(FetchDescriptor<Chunk>())) ?? []
        let byDay = Dictionary(grouping: chunks, by: \.dayKey)
        let digests = Dictionary(
            ((try? context.fetch(FetchDescriptor<DayDigestRecord>())) ?? []).map { ($0.dayKey, $0) },
            uniquingKeysWith: { a, _ in a }
        )
        let days = byDay.keys.sorted(by: >).prefix(max(1, min(limit, 60)))
        guard !days.isEmpty else { return "No recordings yet." }
        return days.map { day in
            let hours = (byDay[day] ?? []).reduce(0) { $0 + $1.durationSec } / 3600
            let lines = (try? context.fetchCount(FetchDescriptor<TranscriptSegment>(predicate: #Predicate { $0.dayKey == day }))) ?? 0
            let headline = digests[day]?.digest?.headline ?? "(not summarised)"
            return "\(day): \(String(format: "%.1f", hours)) h recorded, \(lines) transcript lines — \(headline)"
        }.joined(separator: "\n")
    }

    @MainActor
    private static func dayDigest(date: String, context: ModelContext) -> String {
        guard let record = try? context.fetch(FetchDescriptor<DayDigestRecord>(predicate: #Predicate { $0.dayKey == date })).first,
              let digest = record.digest
        else { return "No summary stored for \(date). Use search_transcripts or get_transcript instead." }
        let json = (try? JSONValue.from(digest).compactString) ?? ""
        return "Summary generated \(record.generatedAt.formatted()) covering speech until \(TranscriptFormatter.time(record.coveredThrough)):\n\(json)"
    }

    static let maxSearchResults = 40

    @MainActor
    private static func search(query: String, from: String?, to: String?, context: ModelContext) -> String {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init).filter { $0.count >= 2 }
        guard !terms.isEmpty else { return "Give at least one keyword of two or more characters." }
        let lower = from ?? "0000-00-00"
        let upper = to ?? "9999-99-99"
        let inRange = #Predicate<TranscriptSegment> { segment in
            segment.dayKey >= lower && segment.dayKey <= upper
        }
        let descriptor = FetchDescriptor<TranscriptSegment>(predicate: inRange, sortBy: [SortDescriptor(\TranscriptSegment.startedAt)])
        let candidates: [TranscriptSegment] = (try? context.fetch(descriptor)) ?? []

        var scored: [(index: Int, score: Int)] = []
        for (i, segment) in candidates.enumerated() {
            let score = terms.reduce(0) { $0 + (segment.text.localizedStandardContains($1) ? 1 : 0) }
            if score > 0 { scored.append((i, score)) }
        }
        guard !scored.isEmpty else { return "No lines match \(terms.joined(separator: ", "))." }
        let top = scored
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.index > $1.index }
            .prefix(maxSearchResults)
            .sorted { $0.index < $1.index }

        func line(_ s: TranscriptSegment) -> String {
            "[\(s.dayKey) \(TranscriptFormatter.time(s.startedAt))] \(s.text)"
        }
        var out = ["\(scored.count) matching lines; showing \(top.count):"]
        for hit in top {
            let s = candidates[hit.index]
            if hit.index > 0 { out.append("  before: \(candidates[hit.index - 1].text)") }
            out.append("→ " + line(s))
            if hit.index + 1 < candidates.count { out.append("  after: \(candidates[hit.index + 1].text)") }
        }
        return out.joined(separator: "\n")
    }

    /// Caps one transcript read so a single tool result stays a sensible size.
    static let maxTranscriptChars = 120_000

    @MainActor
    private static func transcript(date: String, from: String, to: String, context: ModelContext) throws -> String {
        guard let start = DayDigest.date(from, on: date), let end = DayDigest.date(to, on: date) else {
            throw ToolError(message: "Use date YYYY-MM-DD and times HH:mm")
        }
        let inWindow = #Predicate<TranscriptSegment> { segment in
            segment.dayKey == date && segment.startedAt >= start && segment.startedAt <= end
        }
        let descriptor = FetchDescriptor<TranscriptSegment>(predicate: inWindow, sortBy: [SortDescriptor(\TranscriptSegment.startedAt)])
        let segments: [TranscriptSegment] = (try? context.fetch(descriptor)) ?? []
        guard !segments.isEmpty else { return "No transcript between \(from) and \(to) on \(date)." }
        var out: [String] = []
        var size = 0
        for line in TranscriptFormatter.lines(segments) {
            if size + line.count > maxTranscriptChars {
                out.append("[truncated: transcript continues after this point; request a later from_time]")
                break
            }
            out.append(line)
            size += line.count + 1
        }
        return out.joined(separator: "\n")
    }
}
