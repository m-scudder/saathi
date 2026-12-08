import Foundation
import os

/// Minimal Claude Messages API client over URLSession (there is no official
/// Swift SDK). Always streams (long day transcripts in, long answers out),
/// and accumulates the stream into the final message so content blocks —
/// including thinking and fallback blocks — can be echoed back verbatim in
/// tool-use loops.
struct ClaudeClient: Sendable {
    static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    static let apiVersion = "2026-10-21"
    /// Server-side fallback: if a safety classifier declines, the API re-runs
    /// the request on Anthropic's recommended fallback model.
    static let fallbackBeta = "server-side-fallback-2026-07-01"

    let apiKey: String
    let model: String

    struct Message: Sendable {
        var content: [JSONValue]
        var stopReason: String?
        var model: String?
        var usage: JSONValue?

        var text: String {
            content.filter { $0["type"]?.string == "text" }.compactMap { $0["text"]?.string }.joined()
        }

        struct ToolUse: Sendable {
            var id: String
            var name: String
            /// nil when the streamed input was not valid JSON.
            var input: JSONValue?
        }

        var toolUses: [ToolUse] {
            content.compactMap { block in
                guard block["type"]?.string == "tool_use", let id = block["id"]?.string, let name = block["name"]?.string else { return nil }
                return ToolUse(id: id, name: name, input: block["input"] == .some(.null) ? nil : block["input"])
            }
        }
    }

    enum ClaudeError: LocalizedError {
        case http(Int, String)
        case stream(String)
        case refusal(String?)
        case truncated

        var errorDescription: String? {
            switch self {
            case .http(let code, let message):
                switch code {
                case 401: "Claude API key is invalid. Check it in Settings."
                case 429: "Claude rate limit reached. Try again in a minute."
                case 529: "Claude is overloaded right now. Try again shortly."
                default: "Claude API error \(code): \(message)"
                }
            case .stream(let m): "Claude stream error: \(m)"
            case .refusal(let category): "Claude declined this request" + (category.map { " (\($0))" } ?? "") + "."
            case .truncated: "Claude's answer was cut off (max tokens)."
            }
        }
    }

    /// Sends one request and returns the complete message.
    /// - Parameters:
    ///   - body: everything except `model`, `stream`, `max_tokens` and `fallbacks`, which are added here.
    ///   - onText: called on the main actor with each text delta, in order.
    func send(
        body: [String: JSONValue],
        maxTokens: Int = 64_000,
        onText: (@MainActor @Sendable (String) -> Void)? = nil
    ) async throws -> Message {
        var payload = body
        payload["model"] = .string(model)
        payload["max_tokens"] = .number(Double(maxTokens))
        payload["stream"] = true
        payload["fallbacks"] = "default"

        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        request.setValue(Self.fallbackBeta, forHTTPHeaderField: "anthropic-beta")
        request.httpBody = try JSONValue.object(payload).encoded()

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            let message = (try? JSONValue.parse(data))?["error"]?["message"]?.string ?? String(decoding: data, as: UTF8.self)
            Log.claude.error("HTTP \(status): \(message, privacy: .public)")
            throw ClaudeError.http(status, message)
        }

        var blocks: [Int: JSONValue] = [:]
        var partialJSON: [Int: String] = [:]
        var stopReason: String?
        var servedModel: String?
        var usage: JSONValue?

        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard !json.isEmpty, let event = try? JSONValue.parse(json) else { continue }

            switch event["type"]?.string {
            case "message_start":
                servedModel = event["message"]?["model"]?.string
                usage = event["message"]?["usage"]
            case "content_block_start":
                guard let index = event["index"]?.int, let block = event["content_block"] else { break }
                blocks[index] = block
            case "content_block_delta":
                guard let index = event["index"]?.int, let delta = event["delta"] else { break }
                switch delta["type"]?.string {
                case "text_delta":
                    let text = delta["text"]?.string ?? ""
                    Self.append(text, to: "text", of: index, in: &blocks)
                    if let onText { await onText(text) }
                case "thinking_delta":
                    Self.append(delta["thinking"]?.string ?? "", to: "thinking", of: index, in: &blocks)
                case "signature_delta":
                    Self.append(delta["signature"]?.string ?? "", to: "signature", of: index, in: &blocks)
                case "input_json_delta":
                    partialJSON[index, default: ""] += delta["partial_json"]?.string ?? ""
                default:
                    break
                }
            case "content_block_stop":
                guard let index = event["index"]?.int, let raw = partialJSON.removeValue(forKey: index) else { break }
                // Eager input streaming: the API does not validate the
                // accumulated input, so parse it here and mark failures.
                if raw.isEmpty {
                    blocks[index]?["input"] = .object([:])
                } else if let parsed = try? JSONValue.parse(raw), parsed.object != nil {
                    blocks[index]?["input"] = parsed
                } else {
                    Log.claude.error("Invalid tool input JSON for block \(index)")
                    blocks[index]?["input"] = .null
                }
            case "message_delta":
                if let reason = event["delta"]?["stop_reason"]?.string { stopReason = reason }
                if let u = event["usage"] { usage = u }
            case "error":
                throw ClaudeError.stream(event["error"]?["message"]?.string ?? "unknown")
            default:
                break
            }
        }

        let content = blocks.keys.sorted().compactMap { blocks[$0] }
        Log.claude.info("Message done: model=\(servedModel ?? "?", privacy: .public) stop=\(stopReason ?? "?", privacy: .public) usage=\(usage?.compactString ?? "-", privacy: .public)")
        return Message(content: content, stopReason: stopReason, model: servedModel, usage: usage)
    }
}

extension ClaudeClient {
    /// Appends a streamed delta to a string field of a content block
    /// (read, then write, so the two accesses to `blocks` don't overlap).
    fileprivate static func append(_ delta: String, to field: String, of index: Int, in blocks: inout [Int: JSONValue]) {
        guard var block = blocks[index] else { return }
        block[field] = .string((block[field]?.string ?? "") + delta)
        blocks[index] = block
    }
}

extension ClaudeClient.Message {
    /// The content to append to the conversation as the assistant turn.
    /// Tool-use blocks whose input failed to parse get an empty object (the
    /// API requires an object), and their tool_result reports the error.
    var contentForHistory: [JSONValue] {
        content.map { block in
            guard block["type"]?.string == "tool_use", (block["input"] ?? .null) == .null else { return block }
            var fixed = block
            fixed["input"] = .object([:])
            return fixed
        }
    }
}
