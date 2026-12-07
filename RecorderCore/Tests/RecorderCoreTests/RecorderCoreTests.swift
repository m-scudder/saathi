import XCTest
@testable import RecorderCore

final class RecorderCoreTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testSilenceAccumulator() {
        var acc = SilenceAccumulator(thresholdDBFS: -50, silentFractionToDrop: 0.95)
        acc.add(rmsDBFS: -70, frameCount: 960)
        acc.add(rmsDBFS: -20, frameCount: 40)
        XCTAssertEqual(acc.silentFraction, 0.96, accuracy: 1e-9)
        XCTAssertTrue(acc.isSilent)
        acc.add(rmsDBFS: -20, frameCount: 100)
        XCTAssertFalse(acc.isSilent)
    }

    func testRMS() {
        let loud: [Float] = Array(repeating: 0.5, count: 100)
        loud.withUnsafeBufferPointer { XCTAssertEqual(SilenceAccumulator.rmsDBFS($0), -6.02, accuracy: 0.01) }
        let zero: [Float] = Array(repeating: 0, count: 100)
        zero.withUnsafeBufferPointer { XCTAssertEqual(SilenceAccumulator.rmsDBFS($0), -160) }
    }

    func testMetadataRoundTrip() throws {
        let meta = ChunkMetadata(
            chunkId: UUID(), sessionId: UUID(), sequence: 3,
            startedAt: t0, endedAt: t0.addingTimeInterval(300.123), durationSec: 300.123,
            isSilent: false, silentFraction: 0.2, watchBatteryAtStart: 0.8, watchBatteryAtEnd: 0.79
        )
        let dict = try WireCoding.dictionary(kind: .chunk, transferId: meta.chunkId, payload: meta)
        XCTAssertEqual(WireCoding.kind(of: dict), .chunk)
        XCTAssertEqual(WireCoding.transferId(of: dict), meta.chunkId)
        let decoded = try WireCoding.payload(ChunkMetadata.self, from: dict)
        XCTAssertEqual(decoded.chunkId, meta.chunkId)
        XCTAssertEqual(decoded.endedAt.timeIntervalSince1970, meta.endedAt.timeIntervalSince1970, accuracy: 0.001)
    }

    func testTelemetryJSONLinesSkipsTornLine() throws {
        var data = try WireCoding.jsonLine(TelemetryEntry(timestamp: t0, batteryLevel: 0.5, isRecording: true, pendingTransfers: 2, trigger: "timer"))
        data.append(contentsOf: Array("{\"timest".utf8))
        let entries = WireCoding.telemetryEntries(fromJSONLines: data)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.pendingTransfers, 2)
    }

    func testGaps() {
        let s = UUID()
        let session = SessionSpan(sessionId: s, start: t0, end: t0.addingTimeInterval(3600))
        let chunks = [
            ChunkSpan(sessionId: s, start: t0, end: t0.addingTimeInterval(300)),
            // 15 min hole -> gap
            ChunkSpan(sessionId: s, start: t0.addingTimeInterval(1200), end: t0.addingTimeInterval(1500)),
            // 5 min hole -> no gap
            ChunkSpan(sessionId: s, start: t0.addingTimeInterval(1800), end: t0.addingTimeInterval(2100)),
            // then nothing until session end at 3600 (25 min) -> gap
        ]
        let gaps = GapAnalysis.gaps(sessions: [session], chunks: chunks, now: t0.addingTimeInterval(10_000))
        XCTAssertEqual(gaps.count, 2)
        XCTAssertEqual(gaps[0].duration, 900, accuracy: 0.001)
        XCTAssertEqual(gaps[1].duration, 1500, accuracy: 0.001)
    }

    func testOpenSessionDoesNotReportInFlightChunkAsGap() {
        let s = UUID()
        let session = SessionSpan(sessionId: s, start: t0, end: nil)
        let chunks = [ChunkSpan(sessionId: s, start: t0, end: t0.addingTimeInterval(300))]
        // now = 14 min after last chunk end; minus in-flight chunk = 9 min -> no gap
        let gaps = GapAnalysis.gaps(sessions: [session], chunks: chunks, now: t0.addingTimeInterval(300 + 840))
        XCTAssertTrue(gaps.isEmpty)
    }

    func testDrain() {
        let samples = [
            BatterySample(timestamp: t0, level: 1.00, isRecording: true),
            BatterySample(timestamp: t0.addingTimeInterval(3600), level: 0.90, isRecording: true),
            BatterySample(timestamp: t0.addingTimeInterval(7200), level: 0.80, isRecording: false), // stop
            BatterySample(timestamp: t0.addingTimeInterval(14400), level: 0.78, isRecording: true), // start after 2h idle
            BatterySample(timestamp: t0.addingTimeInterval(18000), level: 0.95, isRecording: false), // charged: skipped
        ]
        let d = BatteryAnalysis.drain(samples: samples)
        XCTAssertEqual(d.recordingPercentPerHour ?? -1, 10, accuracy: 1e-9)
        XCTAssertEqual(d.idlePercentPerHour ?? -1, 1, accuracy: 1e-9)
        XCTAssertEqual(d.recordingHoursMeasured, 2, accuracy: 1e-9)
    }

    func testDayKey() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(DayKey.string(for: t0, calendar: cal), "2027-01-15")
        let interval = DayKey.interval(for: "2027-01-15", calendar: cal)
        XCTAssertEqual(interval?.duration, 86_400)
    }
}
