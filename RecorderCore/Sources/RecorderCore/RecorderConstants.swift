import Foundation

/// Every tunable number for milestone 1 lives here so a test run can be
/// re-configured in one place.
public enum RecorderConstants {
    // MARK: Audio format

    /// Output sample rate of every chunk file.
    public static let sampleRate: Double = 16_000
    /// Mono.
    public static let channelCount: Int = 1
    /// Target AAC bitrate in bits/second (~24 kbps ≈ 10.8 MB per hour).
    public static let aacBitRate: Int = 24_000
    /// File extension of chunk files (AAC in an MPEG-4 container).
    public static let chunkFileExtension = "m4a"

    // MARK: Chunking

    /// Length of one chunk. The writer rotates to a new file once this many
    /// seconds of audio have been written (rounded up to the next tap buffer).
    public static let chunkDuration: TimeInterval = 5 * 60

    /// Tap buffer size requested from AVAudioEngine (frames at the hardware rate).
    public static let tapBufferSize: UInt32 = 4_096

    // MARK: Silence detection

    /// A tap buffer whose RMS level is below this (dBFS) counts as silent.
    /// -50 dBFS is a quiet room; raise towards -40 to drop more, lower to keep more.
    public static let silenceThresholdDBFS: Float = -50
    /// A chunk is dropped as silent when more than this fraction of its
    /// frames were in silent buffers.
    public static let silentFrameFractionToDrop: Double = 0.95

    // MARK: Telemetry

    /// How often the Watch appends a telemetry line while the app is running.
    public static let telemetryInterval: TimeInterval = 5 * 60

    // MARK: Phone analysis

    /// A gap is a period longer than this with no chunk while a session was active.
    public static let gapThreshold: TimeInterval = 10 * 60
    /// Telemetry sample pairs further apart than this are ignored for drain rates.
    public static let maxDrainPairInterval: TimeInterval = 24 * 60 * 60
}
