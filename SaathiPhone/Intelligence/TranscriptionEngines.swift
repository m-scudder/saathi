@preconcurrency import AVFoundation
import Foundation
import os
@preconcurrency import Speech

/// One line of transcript relative to the start of a chunk file.
struct TranscriptLine: Sendable, Equatable {
    var offset: Double
    var duration: Double
    var text: String
    var confidence: Double
    var source: String
}

protocol TranscriptionEngine: Sendable {
    func transcribe(fileURL: URL) async throws -> [TranscriptLine]
}

enum TranscriptionError: LocalizedError {
    case speechNotAuthorized
    case localeUnsupported(String)
    case onDeviceUnavailable(String)
    case recognizerUnavailable(String)
    case missingCloudKey
    case cloud(Int, String)
    case whisperModelMissing
    case whisperLoadFailed(String)

    var errorDescription: String? {
        switch self {
        case .speechNotAuthorized:
            "Speech recognition permission is off. Enable it in Settings › Privacy › Speech Recognition."
        case .localeUnsupported(let id):
            "This iPhone has no speech recognizer for \(id)."
        case .onDeviceUnavailable(let id):
            "On-device recognition for \(id) isn't available on this iPhone. Download the language in Settings › General › Keyboard › Dictation Languages, or turn off \"Keep audio on this iPhone\"."
        case .recognizerUnavailable(let id):
            "The \(id) recognizer is temporarily unavailable."
        case .missingCloudKey:
            "Add an API key for cloud transcription in Settings."
        case .cloud(let code, let message):
            "Cloud transcription failed (\(code)): \(message)"
        case .whisperModelMissing:
            "Download the Whisper model in Settings › Transcription to start transcribing."
        case .whisperLoadFailed(let message):
            "The Whisper model couldn't be loaded: \(message). Try deleting and downloading it again in Settings."
        }
    }

    /// Errors that will hit every chunk: stop the queue instead of marking chunks failed.
    var isBlocking: Bool {
        switch self {
        case .speechNotAuthorized, .localeUnsupported, .onDeviceUnavailable, .missingCloudKey: true
        case .recognizerUnavailable, .whisperModelMissing, .whisperLoadFailed: true
        case .cloud(let code, _): code == 401 || code == 403 || code == 429
        }
    }
}

enum TranscriptionEngines {
    static func make(_ config: TranscriptionConfig) throws -> any TranscriptionEngine {
        switch config.engine {
        case .appleOnDevice:
            return AppleSpeechEngine(localeIdentifiers: config.localeIdentifiers, requireOnDevice: config.requireOnDevice)
        case .cloud:
            guard let key = config.cloudKey, let url = URL(string: config.cloudBaseURL) else {
                throw TranscriptionError.missingCloudKey
            }
            return CloudTranscriptionEngine(baseURL: url, model: config.cloudModel, apiKey: key)
        case .whisperOnDevice:
            guard let folder = config.whisperModelFolder else {
                throw TranscriptionError.whisperModelMissing
            }
            return WhisperOnDeviceEngine(modelFolder: folder, variant: config.whisperVariant, language: config.whisperLanguage)
        }
    }
}

// MARK: - Apple Speech

/// Apple's Speech framework. Each recognizer handles one language, so for
/// Hinglish the "auto" setting runs both hi-IN and en-IN on every window and
/// keeps the one with the higher confidence. Audio is fed in 50-second
/// windows because server-based recognition caps a request at about a minute.
struct AppleSpeechEngine: TranscriptionEngine {
    let localeIdentifiers: [String]
    let requireOnDevice: Bool

    static let windowSeconds: Double = 50
    /// A pause longer than this starts a new transcript line.
    static let lineBreakPause: Double = 1.2
    static let maxWordsPerLine = 28

    func transcribe(fileURL: URL) async throws -> [TranscriptLine] {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw TranscriptionError.speechNotAuthorized
        }
        let recognizers = try usableRecognizers()
        let file = try AVAudioFile(forReading: fileURL)
        let format = file.processingFormat
        let windowFrames = AVAudioFrameCount(format.sampleRate * Self.windowSeconds)
        var lines: [TranscriptLine] = []
        var position: AVAudioFramePosition = 0

        while position < file.length {
            try Task.checkCancellation()
            let count = min(windowFrames, AVAudioFrameCount(file.length - position))
            file.framePosition = position
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { break }
            try file.read(into: buffer, frameCount: count)
            let windowOffset = Double(position) / format.sampleRate

            var best: [TranscriptLine] = []
            var bestScore = -1.0
            for (id, recognizer) in recognizers {
                let candidate = try await recognize(buffer: buffer, recognizer: recognizer, localeIdentifier: id)
                let score = Self.score(candidate)
                if score > bestScore {
                    best = candidate
                    bestScore = score
                }
            }
            lines += best.map { line in
                var shifted = line
                shifted.offset += windowOffset
                return shifted
            }
            position += AVAudioFramePosition(count)
        }
        return lines
    }

    /// Character-weighted mean confidence; an empty result scores 0.
    static func score(_ lines: [TranscriptLine]) -> Double {
        let chars = lines.reduce(0) { $0 + $1.text.count }
        guard chars > 0 else { return 0 }
        return lines.reduce(0) { $0 + $1.confidence * Double($1.text.count) } / Double(chars)
    }

    /// The recognizers that can run now. In "auto" (several languages) a
    /// language that isn't installed is skipped; it's an error only if none can run.
    private func usableRecognizers() throws -> [(String, SFSpeechRecognizer)] {
        var usable: [(String, SFSpeechRecognizer)] = []
        var firstError: TranscriptionError?
        for id in localeIdentifiers {
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: id)) else {
                firstError = firstError ?? .localeUnsupported(id)
                continue
            }
            if requireOnDevice && !recognizer.supportsOnDeviceRecognition {
                firstError = firstError ?? .onDeviceUnavailable(id)
                continue
            }
            guard recognizer.isAvailable else {
                firstError = firstError ?? .recognizerUnavailable(id)
                continue
            }
            usable.append((id, recognizer))
        }
        if usable.isEmpty { throw firstError ?? TranscriptionError.localeUnsupported("(none)") }
        if let firstError { Log.transcription.notice("Skipping a language: \(firstError.localizedDescription, privacy: .public)") }
        return usable
    }

    private func recognize(buffer: AVAudioPCMBuffer, recognizer: SFSpeechRecognizer, localeIdentifier: String) async throws -> [TranscriptLine] {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = requireOnDevice
        request.taskHint = .dictation
        request.addsPunctuation = true
        request.append(buffer)
        request.endAudio()

        let source = localeIdentifier
        return try await withCheckedThrowingContinuation { continuation in
            let gate = ResumeOnce(continuation)
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    let ns = error as NSError
                    // "No speech detected" and similar: an empty window, not a failure.
                    if [203, 1110, 301].contains(ns.code) {
                        gate.resume(returning: [])
                    } else {
                        gate.resume(throwing: error)
                    }
                    return
                }
                guard let result, result.isFinal else { return }
                gate.resume(returning: Self.lines(from: result.bestTranscription, source: source))
            }
            // Keep the recognizer and task alive until the callback fires.
            gate.retain(recognizer, task)
        }
    }

    static func lines(from transcription: SFTranscription, source: String) -> [TranscriptLine] {
        var lines: [TranscriptLine] = []
        var words: [String] = []
        var start = 0.0, end = 0.0, confidenceSum = 0.0

        func flush() {
            guard !words.isEmpty else { return }
            lines.append(TranscriptLine(
                offset: start, duration: max(0.1, end - start),
                text: words.joined(separator: " "),
                confidence: confidenceSum / Double(words.count),
                source: source
            ))
            words.removeAll()
            confidenceSum = 0
        }

        for segment in transcription.segments {
            let pause = segment.timestamp - end
            if !words.isEmpty && (pause > lineBreakPause || words.count >= maxWordsPerLine) {
                flush()
            }
            if words.isEmpty { start = segment.timestamp }
            words.append(segment.substring)
            confidenceSum += Double(segment.confidence)
            end = segment.timestamp + segment.duration
        }
        flush()
        return lines
    }
}

/// Resumes a continuation exactly once (recognition callbacks can fire more
/// than once) and keeps the recognizer/task alive meanwhile.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[TranscriptLine], any Error>?
    private var retained: [AnyObject] = []

    init(_ continuation: CheckedContinuation<[TranscriptLine], any Error>) {
        self.continuation = continuation
    }

    func retain(_ objects: AnyObject...) {
        lock.lock()
        defer { lock.unlock() }
        if continuation != nil { retained += objects }
    }

    func resume(returning value: [TranscriptLine]) {
        take()?.resume(returning: value)
    }

    func resume(throwing error: any Error) {
        take()?.resume(throwing: error)
    }

    private func take() -> CheckedContinuation<[TranscriptLine], any Error>? {
        lock.lock()
        defer { lock.unlock() }
        let c = continuation
        continuation = nil
        retained.removeAll()
        return c
    }
}

// MARK: - Cloud (OpenAI-compatible /audio/transcriptions)

/// Any service exposing the OpenAI-style `POST {base}/audio/transcriptions`
/// endpoint (OpenAI Whisper / gpt-4o-transcribe, Groq Whisper, self-hosted
/// whisper servers…). Whisper-family models handle Hindi-English mixing far
/// better than single-language recognizers. Audio leaves the phone.
struct CloudTranscriptionEngine: TranscriptionEngine {
    let baseURL: URL
    let model: String
    let apiKey: String

    static let prompt = "A conversation in Hindi and English, often mixed (Hinglish)."

    func transcribe(fileURL: URL) async throws -> [TranscriptLine] {
        do {
            return try await request(fileURL: fileURL, responseFormat: "verbose_json")
        } catch TranscriptionError.cloud(400, let message) where message.localizedCaseInsensitiveContains("response_format") {
            // Some models (e.g. gpt-4o-transcribe) only return plain JSON without segments.
            return try await request(fileURL: fileURL, responseFormat: "json")
        }
    }

    private func request(fileURL: URL, responseFormat: String) async throws -> [TranscriptLine] {
        let boundary = "saathi-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", model)
        field("response_format", responseFormat)
        field("prompt", Self.prompt)
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(fileURL.lastPathComponent)\"\r\nContent-Type: audio/mp4\r\n\r\n".utf8))
        body.append(try Data(contentsOf: fileURL))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: baseURL.appendingPathComponent("audio/transcriptions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await URLSession.shared.upload(for: request, from: body)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONValue.parse(data)
        guard (200..<300).contains(status) else {
            let message = json?["error"]?["message"]?.string ?? String(decoding: data.prefix(300), as: UTF8.self)
            throw TranscriptionError.cloud(status, message)
        }

        let source = "cloud:\(model)"
        if let segments = json?["segments"]?.array, !segments.isEmpty {
            return segments.compactMap { seg in
                guard let text = seg["text"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
                let start = seg["start"]?.number ?? 0
                let end = seg["end"]?.number ?? start
                // avg_logprob (≤ 0) → rough 0...1 confidence.
                let confidence = seg["avg_logprob"]?.number.map { exp($0) } ?? 0.8
                return TranscriptLine(offset: start, duration: max(0.1, end - start), text: text, confidence: confidence, source: source)
            }
        }
        let text = (json?["text"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let duration = (try? AVAudioFile(forReading: fileURL)).map { Double($0.length) / $0.fileFormat.sampleRate } ?? 300
        return [TranscriptLine(offset: 0, duration: duration, text: text, confidence: 0.8, source: source)]
    }
}

// MARK: - Permission

enum SpeechPermission {
    static var status: SFSpeechRecognizerAuthorizationStatus { SFSpeechRecognizer.authorizationStatus() }

    /// Wraps the callback API outside any actor, so the system can call it on its own queue.
    static func request() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    static var description: String {
        switch status {
        case .authorized: "Allowed"
        case .denied: "Denied — enable in iOS Settings"
        case .restricted: "Restricted on this device"
        case .notDetermined: "Not asked yet"
        @unknown default: "Unknown"
        }
    }
}
