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

/// Apple's Speech framework.
///
/// The chunk is first split into utterances with a simple energy-based voice
/// detector, and each utterance is recognized as its own short request. Feeding
/// long windows doesn't work well: on-device recognition restarts after a
/// pause and reports only part of the audio as the final result.
/// Short requests also give one transcript line per utterance with accurate
/// times. Each recognizer handles one language, so "auto" runs hi-IN and en-IN
/// on every utterance and keeps the more confident result.
struct AppleSpeechEngine: TranscriptionEngine {
    let localeIdentifiers: [String]
    let requireOnDevice: Bool

    func transcribe(fileURL: URL) async throws -> [TranscriptLine] {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw TranscriptionError.speechNotAuthorized
        }
        let recognizers = try usableRecognizers()
        let file = try AVAudioFile(forReading: fileURL)
        let format = file.processingFormat
        guard file.length > 0,
              let audio = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length))
        else { return [] }
        try file.read(into: audio)
        guard let samples = audio.floatChannelData?[0] else { return [] }
        let count = Int(audio.frameLength)
        let rate = format.sampleRate

        let ranges = VoiceActivity.utterances(samples: UnsafeBufferPointer(start: samples, count: count), sampleRate: rate)
        Log.transcription.info("\(fileURL.lastPathComponent, privacy: .public): \(ranges.count) utterances")

        var lines: [TranscriptLine] = []
        for range in ranges {
            try Task.checkCancellation()
            guard let piece = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(range.count)) else { continue }
            piece.frameLength = AVAudioFrameCount(range.count)
            for channel in 0..<Int(format.channelCount) {
                if let src = audio.floatChannelData?[channel], let dst = piece.floatChannelData?[channel] {
                    dst.update(from: src + range.lowerBound, count: range.count)
                }
            }

            var best: TranscriptLine?
            for (id, recognizer) in recognizers {
                guard let candidate = try await recognize(buffer: piece, recognizer: recognizer, localeIdentifier: id) else { continue }
                if best == nil || candidate.confidence > best!.confidence {
                    best = candidate
                }
            }
            if var line = best {
                line.offset = Double(range.lowerBound) / rate
                line.duration = Double(range.count) / rate
                lines.append(line)
            }
        }
        return lines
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

    /// Recognizes one short utterance. Returns nil when nothing was recognized.
    private func recognize(buffer: AVAudioPCMBuffer, recognizer: SFSpeechRecognizer, localeIdentifier: String) async throws -> TranscriptLine? {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = requireOnDevice
        request.taskHint = .dictation
        request.addsPunctuation = true
        request.append(buffer)
        request.endAudio()

        let source = "apple:\(localeIdentifier)"
        let lines: [TranscriptLine] = try await withCheckedThrowingContinuation { continuation in
            let gate = ResumeOnce(continuation)
            let collector = FinalCollector()
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    collector.add(result.bestTranscription)
                }
                if let error {
                    let ns = error as NSError
                    // Keep anything recognized before the error. "No speech
                    // detected" (1110) and similar just mean an empty utterance.
                    let text = collector.text
                    if !text.isEmpty || [203, 1110, 301].contains(ns.code) {
                        if text.isEmpty { Log.transcription.debug("No speech (\(ns.domain, privacy: .public) \(ns.code))") }
                        gate.resume(returning: text.isEmpty ? [] : [collector.line(source: source)])
                    } else {
                        Log.transcription.error("Recognition error \(ns.domain, privacy: .public) \(ns.code): \(ns.localizedDescription, privacy: .public)")
                        gate.resume(throwing: error)
                    }
                    return
                }
                // A request can produce more than one final result (recognition
                // restarts after a pause), so finish shortly after the first
                // final one; finals that arrive meanwhile are included.
                if result?.isFinal == true {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.7) {
                        gate.resume(returning: [collector.line(source: source)])
                    }
                }
            }
            gate.retain(recognizer, task, collector)
            // Safety net: never wait forever for a task that ends without a callback.
            DispatchQueue.global().asyncAfter(deadline: .now() + 45) {
                task.cancel()
                gate.resume(returning: collector.text.isEmpty ? [] : [collector.line(source: source)])
            }
        }
        return lines.first.flatMap { $0.text.isEmpty ? nil : $0 }
    }
}

/// Accumulates every final transcription a recognition task reports.
private final class FinalCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [String] = []
    private var confidences: [Double] = []

    func add(_ transcription: SFTranscription) {
        let text = transcription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        parts.append(text)
        confidences += transcription.segments.map { Double($0.confidence) }
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        return parts.joined(separator: " ")
    }

    func line(source: String) -> TranscriptLine {
        lock.lock(); defer { lock.unlock() }
        let confidence = confidences.isEmpty ? 0 : confidences.reduce(0, +) / Double(confidences.count)
        return TranscriptLine(offset: 0, duration: 0, text: parts.joined(separator: " "), confidence: confidence, source: source)
    }
}

/// Energy-based voice activity detection: finds the stretches of a chunk that
/// contain sound well above the chunk's own noise floor.
enum VoiceActivity {
    static let frameSeconds = 0.1
    /// Pauses shorter than this stay inside one utterance.
    static let maxPause = 0.8
    static let minSpeech = 0.4
    static let padding = 0.25
    /// Longer stretches are split at their quietest point so each request stays short.
    static let maxUtterance = 25.0

    static func utterances(samples: UnsafeBufferPointer<Float>, sampleRate: Double) -> [Range<Int>] {
        let frameLength = max(1, Int(sampleRate * frameSeconds))
        let frameCount = samples.count / frameLength
        guard frameCount > 0 else { return [] }

        var db = [Float](repeating: -120, count: frameCount)
        for f in 0..<frameCount {
            var sum: Float = 0
            let base = f * frameLength
            for i in base..<(base + frameLength) { sum += samples[i] * samples[i] }
            db[f] = 10 * log10(sum / Float(frameLength) + 1e-12)
        }
        // Noise floor = 20th percentile; speech must be clearly above it.
        let floor = db.sorted()[frameCount / 5]
        let threshold = max(floor + 9, -55)
        let voiced = db.map { $0 > threshold }

        let maxGap = Int(maxPause / frameSeconds)
        var runs: [Range<Int>] = []
        var start: Int?
        var lastVoiced = -1
        for f in 0..<frameCount where voiced[f] {
            if let s = start, f - lastVoiced > maxGap {
                runs.append(s..<(lastVoiced + 1))
                start = f
            } else if start == nil {
                start = f
            }
            lastVoiced = f
        }
        if let s = start { runs.append(s..<(lastVoiced + 1)) }

        let minFrames = Int(minSpeech / frameSeconds)
        let padFrames = Int(padding / frameSeconds)
        let maxFrames = Int(maxUtterance / frameSeconds)
        var result: [Range<Int>] = []
        for run in runs where run.count >= minFrames {
            var lower = max(0, run.lowerBound - padFrames)
            let upper = min(frameCount, run.upperBound + padFrames)
            while upper - lower > maxFrames {
                // Split at the quietest frame in the last 40% of the allowed length.
                let window = (lower + maxFrames * 6 / 10)..<(lower + maxFrames)
                let cut = window.min { db[$0] < db[$1] } ?? (lower + maxFrames)
                result.append((lower * frameLength)..<(cut * frameLength))
                lower = cut
            }
            result.append((lower * frameLength)..<min(samples.count, upper * frameLength))
        }
        return result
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
