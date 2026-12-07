import Foundation

/// Accumulates per-buffer loudness for one chunk and decides whether the
/// chunk is silent. Pure value type so it can be unit-tested and used from
/// the audio tap thread without isolation concerns.
public struct SilenceAccumulator: Sendable, Equatable {
    public let thresholdDBFS: Float
    public let silentFractionToDrop: Double

    public private(set) var totalFrames: Int = 0
    public private(set) var silentFrames: Int = 0

    public init(
        thresholdDBFS: Float = RecorderConstants.silenceThresholdDBFS,
        silentFractionToDrop: Double = RecorderConstants.silentFrameFractionToDrop
    ) {
        self.thresholdDBFS = thresholdDBFS
        self.silentFractionToDrop = silentFractionToDrop
    }

    /// Adds one buffer's worth of samples.
    public mutating func add(samples: UnsafeBufferPointer<Float>) {
        guard !samples.isEmpty else { return }
        add(rmsDBFS: Self.rmsDBFS(samples), frameCount: samples.count)
    }

    /// Adds a pre-computed level for `frameCount` frames.
    public mutating func add(rmsDBFS: Float, frameCount: Int) {
        totalFrames += frameCount
        if rmsDBFS < thresholdDBFS { silentFrames += frameCount }
    }

    public var silentFraction: Double {
        totalFrames == 0 ? 1 : Double(silentFrames) / Double(totalFrames)
    }

    public var isSilent: Bool { silentFraction > silentFractionToDrop }

    public mutating func reset() {
        totalFrames = 0
        silentFrames = 0
    }

    /// RMS of `samples` in dBFS (full scale = 1.0). Returns -160 for digital silence.
    public static func rmsDBFS(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return -160 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        let rms = (sum / Float(samples.count)).squareRoot()
        guard rms > 0 else { return -160 }
        return max(-160, 20 * log10(rms))
    }
}
