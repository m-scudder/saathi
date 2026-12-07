@preconcurrency import AVFoundation
import Foundation
import os
import RecorderCore

/// A finalized chunk file, handed from the audio thread to the main actor.
struct FinishedChunk: Sendable {
    let id: UUID
    let sessionId: UUID
    let sequence: Int
    let url: URL
    let startedAt: Date
    let endedAt: Date
    let durationSec: Double
    let silentFraction: Double
    let isSilent: Bool
}

/// Converts tap buffers to 16 kHz mono, writes them to AAC `.m4a` files and
/// rotates to a new file every `RecorderConstants.chunkDuration` seconds.
///
/// ## Why AVAudioEngine + AVAudioFile instead of overlapping AVAudioRecorders
///
/// *Gapless by construction.* There is exactly one capture stream (the input
/// node tap). Every buffer it produces is written to exactly one file: the
/// buffer that crosses the 5-minute boundary goes into the current file, the
/// file is closed, and the *next* buffer opens the next file. No sample can
/// fall between two files, and none is written twice.
///
/// Two overlapping `AVAudioRecorder`s ("start next before stopping previous")
/// cannot promise that: each recorder starts and stops asynchronously with
/// tens to hundreds of milliseconds of jitter, so you get either a small hole
/// or a duplicated overlap that later has to be trimmed, and watchOS does not
/// guarantee two recorders may hold the microphone at the same time.
///
/// *One pass for silence detection.* The same buffers feed the RMS meter, so
/// the silence decision is about exactly the samples that are in the file.
///
/// ## Threading
/// `append(_:)` is called on the engine's tap thread (not the real-time render
/// thread, so file I/O is allowed there). `finish()` is called from the main
/// actor after the tap has been removed. A lock serializes the two, so the
/// class is `@unchecked Sendable`.
final class ChunkWriter: @unchecked Sendable {
    struct Callbacks: Sendable {
        /// A new chunk file was opened. (id, sequence, startedAt)
        var chunkStarted: @Sendable (UUID, Int, Date) -> Void
        /// A chunk file was closed by rotation (not by `finish()`).
        var chunkFinished: @Sendable (FinishedChunk) -> Void
        /// Conversion or writing failed; the writer stops accepting audio.
        var failed: @Sendable (String) -> Void
    }

    private final class OpenChunk {
        let id: UUID
        let sequence: Int
        let url: URL
        var file: AVAudioFile?
        let startedAt: Date
        var framesWritten: AVAudioFramePosition = 0
        var silence = SilenceAccumulator()

        init(id: UUID, sequence: Int, url: URL, file: AVAudioFile, startedAt: Date) {
            self.id = id
            self.sequence = sequence
            self.url = url
            self.file = file
            self.startedAt = startedAt
        }
    }

    private let lock = NSLock()
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let fileSettings: [String: Any]
    private let chunkFrames: AVAudioFramePosition
    private let callbacks: Callbacks
    private let sessionId: UUID

    // Guarded by `lock`.
    private var current: OpenChunk?
    private var nextSequence = 0
    /// Start time for the next chunk: the previous chunk's end, so chunk
    /// timestamps stay contiguous instead of drifting with callback jitter.
    private var nextChunkStart: Date?
    private var isClosed = false

    init(inputFormat: AVAudioFormat, sessionId: UUID, callbacks: Callbacks) throws {
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: RecorderConstants.sampleRate,
            channels: AVAudioChannelCount(RecorderConstants.channelCount),
            interleaved: false
        ) else { throw WriterError.formatUnavailable }
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw WriterError.converterUnavailable(inputFormat.description)
        }
        // If the hardware gives us stereo, fold it down rather than keep only channel 0.
        converter.downmix = true

        self.outputFormat = outputFormat
        self.converter = converter
        self.callbacks = callbacks
        self.sessionId = sessionId
        self.chunkFrames = AVAudioFramePosition(RecorderConstants.chunkDuration * RecorderConstants.sampleRate)
        self.fileSettings = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: RecorderConstants.sampleRate,
            AVNumberOfChannelsKey: RecorderConstants.channelCount,
            AVEncoderBitRateKey: RecorderConstants.aacBitRate,
        ]
        Log.writer.info("Writer ready: input \(inputFormat.description, privacy: .public) -> 16 kHz mono AAC \(RecorderConstants.aacBitRate) bps, chunk \(RecorderConstants.chunkDuration)s")
    }

    enum WriterError: Error, CustomStringConvertible {
        case formatUnavailable
        case converterUnavailable(String)
        case conversionFailed(String)

        var description: String {
            switch self {
            case .formatUnavailable: "Could not create 16 kHz mono format"
            case .converterUnavailable(let f): "No converter from \(f)"
            case .conversionFailed(let e): "Conversion failed: \(e)"
            }
        }
    }

    // MARK: - Tap thread

    func append(_ buffer: AVAudioPCMBuffer) {
        var finished: FinishedChunk?
        var failure: String?

        lock.lock()
        // The pool guarantees any autoreleased reference to a closed
        // AVAudioFile is gone (so its container is finalized) before the
        // main actor is told the chunk is ready to transfer.
        autoreleasepool {
            (finished, failure) = appendLocked(buffer)
        }
        lock.unlock()

        if let finished { callbacks.chunkFinished(finished) }
        if let failure { callbacks.failed(failure) }
    }

    private func appendLocked(_ buffer: AVAudioPCMBuffer) -> (FinishedChunk?, String?) {
        guard !isClosed else { return (nil, nil) }
        do {
            guard let converted = try convert(buffer), converted.frameLength > 0 else { return (nil, nil) }

            if current == nil {
                current = try openChunk(firstBufferDuration: Double(converted.frameLength) / RecorderConstants.sampleRate)
            }
            guard let chunk = current else { return (nil, nil) }

            // No local strong reference to the file: `close` must be able to
            // release the last one.
            try chunk.file?.write(from: converted)
            chunk.framesWritten += AVAudioFramePosition(converted.frameLength)
            if let samples = converted.floatChannelData?[0] {
                chunk.silence.add(samples: UnsafeBufferPointer(start: samples, count: Int(converted.frameLength)))
            }

            if chunk.framesWritten >= chunkFrames {
                // Rotate: close this file now; the next buffer opens the next one.
                current = nil
                return (closeChunk(chunk), nil)
            }
            return (nil, nil)
        } catch {
            isClosed = true
            let message = String(describing: error)
            Log.writer.error("Write failed, closing writer: \(message, privacy: .public)")
            // Keep what was written so far; it is a valid file once closed.
            let partial = current.map(closeChunk)
            current = nil
            return (partial, message)
        }
    }

    // MARK: - Main actor (after the tap is removed)

    /// Closes the open chunk, if any, and returns it. Further `append` calls are ignored.
    func finish() -> FinishedChunk? {
        lock.lock()
        defer { lock.unlock() }
        isClosed = true
        guard let chunk = current else { return nil }
        current = nil
        return autoreleasepool { closeChunk(chunk) }
    }

    // MARK: - Private (lock held)

    private func convert(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer? {
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }

        // Streaming pattern: hand the converter this one buffer, then report
        // `.noDataNow` (not `.endOfStream`) so its resampler keeps its state
        // between tap callbacks and the output stays continuous.
        // The feed is a reference box so the input block captures no mutable
        // locals (the block type may be imported as @Sendable).
        let feed = InputFeed(buffer)
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            guard let next = feed.take() else {
                inputStatus.pointee = .noDataNow
                return nil
            }
            inputStatus.pointee = .haveData
            return next
        }
        if status == .error {
            throw WriterError.conversionFailed(conversionError?.localizedDescription ?? "unknown")
        }
        return output
    }

    private func openChunk(firstBufferDuration: Double) throws -> OpenChunk {
        let id = UUID()
        let sequence = nextSequence
        nextSequence += 1
        let url = WatchStorage.newChunkURL(id: id)
        let file = try AVAudioFile(
            forWriting: url,
            settings: fileSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let startedAt = nextChunkStart ?? Date().addingTimeInterval(-firstBufferDuration)
        Log.writer.info("Opened chunk #\(sequence) \(id.uuidString, privacy: .public)")
        callbacks.chunkStarted(id, sequence, startedAt)
        return OpenChunk(id: id, sequence: sequence, url: url, file: file, startedAt: startedAt)
    }

    private func closeChunk(_ chunk: OpenChunk) -> FinishedChunk {
        // AVAudioFile finalizes the MPEG-4 container (writes the moov atom)
        // when it is deallocated. `OpenChunk` holds the only reference, so
        // dropping it inside an autorelease pool closes the file right here.
        autoreleasepool { chunk.file = nil }

        let duration = Double(chunk.framesWritten) / RecorderConstants.sampleRate
        let endedAt = chunk.startedAt.addingTimeInterval(duration)
        nextChunkStart = endedAt
        let finished = FinishedChunk(
            id: chunk.id,
            sessionId: sessionId,
            sequence: chunk.sequence,
            url: chunk.url,
            startedAt: chunk.startedAt,
            endedAt: endedAt,
            durationSec: duration,
            silentFraction: chunk.silence.silentFraction,
            isSilent: chunk.silence.isSilent
        )
        Log.writer.info("Closed chunk #\(chunk.sequence) \(String(format: "%.1f", duration), privacy: .public)s silent=\(String(format: "%.3f", chunk.silence.silentFraction), privacy: .public)")
        return finished
    }
}

/// Hands exactly one buffer to an `AVAudioConverter` input block.
/// Only touched synchronously inside `convert(to:error:withInputFrom:)`.
private final class InputFeed: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    func take() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}
