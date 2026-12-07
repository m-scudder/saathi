import Foundation
import Observation
import os
import RecorderCore
import SwiftData

/// Claude's structured summary of a day.
struct DayDigest: Codable, Sendable, Equatable {
    struct Conversation: Codable, Sendable, Equatable, Identifiable {
        /// "HH:mm:ss" (24h, local) taken from transcript timestamps.
        var start: String
        var end: String
        var title: String
        var summary: String
        var people: [String]
        var topics: [String]
        var id: String { "\(start)-\(title)" }
    }

    struct ActionItem: Codable, Sendable, Equatable, Identifiable {
        var text: String
        /// "me", a person's name, or "".
        var owner: String
        /// Free-text due date as said ("Friday", "tomorrow"), or "".
        var due: String
        /// "HH:mm:ss" when it came up.
        var time: String
        var id: String { "\(time)-\(text)" }
    }

    var headline: String
    var overview: String
    var conversations: [Conversation]
    var actionItems: [ActionItem]
    var decisions: [String]
    var people: [String]

    enum CodingKeys: String, CodingKey {
        case headline, overview, conversations, decisions, people
        case actionItems = "action_items"
    }

    /// JSON schema for structured outputs (every object closed, every field required).
    /// Parsed from text rather than a nested literal to keep type-checking fast.
    static let schema: JSONValue = {
        do {
            return try JSONValue.parse(schemaJSON)
        } catch {
            preconditionFailure("Bad digest schema: \(error)")
        }
    }()

    private static let schemaJSON = #"""
{
  "type": "object",
  "additionalProperties": false,
  "required": [
    "headline",
    "overview",
    "conversations",
    "action_items",
    "decisions",
    "people"
  ],
  "properties": {
    "headline": {
      "type": "string",
      "description": "One line, at most 12 words, capturing the day."
    },
    "overview": {
      "type": "string",
      "description": "3-6 sentences: what the day was about, from the wearer's perspective."
    },
    "conversations": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "required": [
          "start",
          "end",
          "title",
          "summary",
          "people",
          "topics"
        ],
        "properties": {
          "start": {
            "type": "string",
            "description": "HH:mm:ss from the transcript"
          },
          "end": {
            "type": "string",
            "description": "HH:mm:ss from the transcript"
          },
          "title": {
            "type": "string"
          },
          "summary": {
            "type": "string",
            "description": "2-4 sentences"
          },
          "people": {
            "type": "array",
            "items": {
              "type": "string"
            }
          },
          "topics": {
            "type": "array",
            "items": {
              "type": "string"
            }
          }
        }
      }
    },
    "action_items": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "required": [
          "text",
          "owner",
          "due",
          "time"
        ],
        "properties": {
          "text": {
            "type": "string"
          },
          "owner": {
            "type": "string",
            "description": "\"me\" for the wearer, a name, or empty"
          },
          "due": {
            "type": "string",
            "description": "as said, or empty"
          },
          "time": {
            "type": "string",
            "description": "HH:mm:ss when it was said"
          }
        }
      }
    },
    "decisions": {
      "type": "array",
      "items": {
        "type": "string"
      }
    },
    "people": {
      "type": "array",
      "items": {
        "type": "string"
      }
    }
  }
}
"""#
}

extension DayDigest {
    /// Converts an "HH:mm[:ss]" string from the digest to a date on `dayKey`.
    static func date(_ time: String, on dayKey: String) -> Date? {
        let parts = time.split(separator: ":").compactMap { Int($0) }
        guard parts.count >= 2, let day = DayKey.interval(for: dayKey)?.start else { return nil }
        return Calendar.current.date(bySettingHour: parts[0], minute: parts[1], second: parts.count > 2 ? parts[2] : 0, of: day)
    }
}

/// Plain-text transcript of a day as sent to Claude.
enum TranscriptFormatter {
    static func time(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    /// "[HH:mm:ss] text" lines, with a marker wherever more than 10 minutes pass without speech.
    static func lines(_ segments: [TranscriptSegment]) -> [String] {
        var out: [String] = []
        var previousEnd: Date?
        for s in segments {
            if let previousEnd, s.startedAt.timeIntervalSince(previousEnd) > 600 {
                out.append("--- no speech \(time(previousEnd))–\(time(s.startedAt)) ---")
            }
            out.append("[\(time(s.startedAt))] \(s.text)")
            previousEnd = s.endedAt
        }
        return out
    }
}

/// Generates and stores day digests with Claude.
@MainActor
@Observable
final class DigestService {
    private(set) var running: Set<String> = []
    private(set) var errors: [String: String] = [:]

    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private let settings: AppSettings
    private var context: ModelContext { container.mainContext }

    /// Each Claude request gets at most this much transcript; longer days are summarized in parts.
    static let maxCharsPerRequest = 350_000

    static let systemPrompt = """
    You write a daily digest for the owner of an always-on Apple Watch voice recorder. \
    The input is an automatic speech-recognition transcript of everything the watch heard that day, \
    one line per utterance with a [HH:mm:ss] local timestamp. Speech is Hindi, English, or mixed Hinglish; \
    Hindi may appear in Devanagari or romanized, and recognition errors, half sentences, other people's \
    voices, and TV or background audio are common. Speakers are not labelled.

    Write in clear English (keep names and Hindi terms romanized). Be faithful: only state what the \
    transcript supports, and treat uncertain readings as uncertain instead of guessing. Skip background \
    noise, TV and media. Group the day into distinct conversations or episodes, using timestamps from the \
    transcript for start and end. Capture commitments, requests and reminders as action items, with "me" \
    as owner when the wearer committed to something. If little meaningful speech exists, say so briefly \
    rather than padding.
    """

    init(container: ModelContainer, settings: AppSettings) {
        self.container = container
        self.settings = settings
    }

    func digest(for dayKey: String) -> DayDigestRecord? {
        try? context.fetch(FetchDescriptor<DayDigestRecord>(predicate: #Predicate { $0.dayKey == dayKey })).first
    }

    private func segments(for dayKey: String) -> [TranscriptSegment] {
        (try? context.fetch(FetchDescriptor<TranscriptSegment>(
            predicate: #Predicate { $0.dayKey == dayKey },
            sortBy: [SortDescriptor(\.startedAt)]
        ))) ?? []
    }

    /// Lines newer than the current digest.
    func newLineCount(for dayKey: String) -> Int {
        let all = segments(for: dayKey)
        guard let record = digest(for: dayKey) else { return all.count }
        return all.filter { $0.endedAt > record.coveredThrough }.count
    }

    /// Called after transcription; refreshes digests that are worth refreshing.
    func autoRefresh(days: Set<String>) {
        guard settings.autoSummarize, settings.anthropicKey != nil else { return }
        let today = DayKey.string(for: Date())
        for day in days where !running.contains(day) && errors[day] == nil {
            let fresh = newLineCount(for: day)
            let record = digest(for: day)
            let age = record.map { Date().timeIntervalSince($0.generatedAt) } ?? .infinity
            let worthIt: Bool
            if record == nil {
                worthIt = fresh >= 15
            } else if day == today {
                // While the day is going, refresh at most every 90 minutes.
                worthIt = fresh >= 40 && age > 90 * 60
            } else {
                worthIt = fresh > 0 && age > 10 * 60
            }
            if worthIt {
                Task { await generate(dayKey: day) }
            }
        }
    }

    func generate(dayKey: String) async {
        guard !running.contains(dayKey) else { return }
        guard let key = settings.anthropicKey else {
            errors[dayKey] = "Add your Claude API key in Settings to generate summaries."
            return
        }
        let segments = segments(for: dayKey)
        guard let last = segments.last else {
            errors[dayKey] = "No transcript yet for this day."
            return
        }
        running.insert(dayKey)
        errors[dayKey] = nil
        defer { running.remove(dayKey) }

        let client = ClaudeClient(apiKey: key, model: settings.claudeModel.rawValue)
        let lines = TranscriptFormatter.lines(segments)
        let parts = Self.split(lines, maxChars: Self.maxCharsPerRequest)
        Log.digest.info("Generating digest for \(dayKey, privacy: .public): \(segments.count) lines in \(parts.count) part(s)")

        do {
            var digests: [DayDigest] = []
            for (i, part) in parts.enumerated() {
                let label = parts.count > 1 ? " (part \(i + 1) of \(parts.count))" : ""
                digests.append(try await requestDigest(client: client, dayKey: dayKey, label: label, transcript: part.joined(separator: "\n")))
            }
            var merged = Self.merge(digests)
            if digests.count > 1 {
                let combined = try await requestOverview(client: client, dayKey: dayKey, partDigests: digests)
                merged.headline = combined.headline
                merged.overview = combined.overview
            }
            if let existing = digest(for: dayKey) { context.delete(existing) }
            context.insert(DayDigestRecord(dayKey: dayKey, digest: merged, coveredThrough: last.endedAt, segmentCount: segments.count, model: client.model))
            try context.save()
            Log.digest.info("Digest saved for \(dayKey, privacy: .public)")
        } catch {
            Log.digest.error("Digest failed for \(dayKey, privacy: .public): \(error.localizedDescription, privacy: .public)")
            errors[dayKey] = error.localizedDescription
        }
    }

    func clearError(_ dayKey: String) { errors[dayKey] = nil }

    private func requestDigest(client: ClaudeClient, dayKey: String, label: String, transcript: String) async throws -> DayDigest {
        let weekday = DayKey.interval(for: dayKey).map { $0.start.formatted(.dateTime.weekday(.wide)) } ?? ""
        let prompt = """
        Transcript for \(weekday) \(dayKey)\(label):

        <transcript>
        \(transcript)
        </transcript>

        Write the digest for this transcript.
        """
        return try await structured(client: client, prompt: prompt)
    }

    private func requestOverview(client: ClaudeClient, dayKey: String, partDigests: [DayDigest]) async throws -> DayDigest {
        let parts = partDigests.enumerated().map { "Part \($0.offset + 1): \($0.element.headline)\n\($0.element.overview)" }.joined(separator: "\n\n")
        let prompt = """
        These are digests of consecutive parts of \(dayKey). Write one headline and one overview for the \
        whole day. Return empty arrays for the other fields.

        \(parts)
        """
        return try await structured(client: client, prompt: prompt)
    }

    private func structured(client: ClaudeClient, prompt: String) async throws -> DayDigest {
        let body: [String: JSONValue] = [
            "system": .string(Self.systemPrompt),
            "messages": [["role": "user", "content": .string(prompt)]],
            "output_config": [
                "effort": "medium",
                "format": ["type": "json_schema", "schema": DayDigest.schema],
            ],
        ]
        let message = try await client.send(body: body, maxTokens: 32_000)
        switch message.stopReason {
        case "refusal": throw ClaudeClient.ClaudeError.refusal(nil)
        case "max_tokens": throw ClaudeClient.ClaudeError.truncated
        default: break
        }
        return try JSONDecoder().decode(DayDigest.self, from: Data(message.text.utf8))
    }

    static func split(_ lines: [String], maxChars: Int) -> [[String]] {
        var parts: [[String]] = [[]]
        var size = 0
        for line in lines {
            if size + line.count > maxChars, !(parts.last?.isEmpty ?? true) {
                parts.append([])
                size = 0
            }
            parts[parts.count - 1].append(line)
            size += line.count + 1
        }
        return parts
    }

    static func merge(_ digests: [DayDigest]) -> DayDigest {
        guard var merged = digests.first else {
            return DayDigest(headline: "", overview: "", conversations: [], actionItems: [], decisions: [], people: [])
        }
        for d in digests.dropFirst() {
            merged.conversations += d.conversations
            merged.actionItems += d.actionItems
            merged.decisions += d.decisions
            merged.people += d.people.filter { !merged.people.contains($0) }
        }
        return merged
    }
}
