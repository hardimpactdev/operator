import XCTest
@testable import DictationHarness

/// The Live Activity's measured RMS windows and its publisher.
@MainActor
final class RecordingMeterTests: XCTestCase {
    func testRecordingLiveClearsBarsOnPauseResumeAndEnd() {
        RecordingLive.sync(recording: false, paused: false, elapsed: 0)
        let floor = RecordingLive.contentForCheck().bars
        for tick in 0...20 {
            let now = Double(tick) * 0.025
            RecordingLive.ingest([(end: now, rms: 0.1)], paused: false, now: now)
            RecordingLive.sample(level: 0.05, audioAge: 0, paused: false, now: now)
        }
        XCTAssertNotEqual(RecordingLive.contentForCheck().bars, floor)
        RecordingLive.ingest([], paused: true, now: 0.52)
        RecordingLive.sample(level: 0, audioAge: 0, paused: true, now: 0.52)
        XCTAssertNil(RecordingLive.contentForCheck(paused: true).bars)
        RecordingLive.sample(level: 0, audioAge: 0, paused: false, now: 0.54)
        XCTAssertEqual(RecordingLive.contentForCheck().bars, floor)
        RecordingLive.sync(recording: false, paused: false, elapsed: 0)
        XCTAssertEqual(RecordingLive.contentForCheck().bars, floor)
    }

    func testPauseBetweenWordsSurvivesWindowPlacement() {
        for offset in [0.0, 0.007, 0.017] {
            var windows = LoudnessWindows()
            for tick in 0..<24 {
                let speaking = tick < 6 || tick >= 16
                windows.add(end: offset + Double(tick) * 0.025, rms: speaking ? 0.08 : 0)
            }
            let samples = windows.newest(24)
            XCTAssertTrue(samples.prefix(6).allSatisfy { $0 > 0 })
            XCTAssertTrue(samples[6..<16].allSatisfy { $0 == 0 })
            XCTAssertTrue(samples.suffix(8).allSatisfy { $0 > 0 })
        }
    }

    func testSilenceAtTheFloorIsNotSpeechAndPublishesNothing() {
        // A window at exactly the floor (-48 dBFS, value 0) is silence, not level 1.
        XCTAssertEqual(SpeechLevel.level([0, 0, 0, 0, 0, 0, 0, 0]), 0)
        XCTAssertEqual(SpeechLevel.level([]), 0)
        XCTAssertEqual(SpeechLevel.level([0, 0, 1]), 1, "just above the floor is the first level")
        XCTAssertEqual(SpeechLevel.level([100]), 4)
        // A floor-only envelope yields bars at the floor, and the next snapshot is identical, so
        // `sync` (which sends only change) publishes nothing after the one dots snapshot.
        RecordingLive.sync(recording: false, paused: false, elapsed: 0)
        for tick in 0..<40 {
            let now = Double(tick) * 0.02
            RecordingLive.ingest([(end: now, rms: 0)], paused: false, now: now)
            RecordingLive.sample(level: 0, audioAge: 0, paused: false, now: now)
        }
        let dots = Array(repeating: UInt8((VoiceMotion.width * RecordingLive.heightScale).rounded()), count: VoiceMotion.count)
        let first = RecordingLive.contentForCheck()
        XCTAssertEqual(first.bars, dots)
        RecordingLive.ingest([(end: 0.8, rms: 0)], paused: false, now: 0.8)
        RecordingLive.sample(level: 0, audioAge: 0, paused: false, now: 0.8)
        let second = RecordingLive.contentForCheck()
        XCTAssertEqual(second.bars, first.bars)
        RecordingLive.sync(recording: false, paused: false, elapsed: 0)
    }

    func testWindowsUseAFixedDecibelScale() {
        XCTAssertEqual(LoudnessWindows.value(rms: 0), 0)
        XCTAssertEqual(LoudnessWindows.value(rms: 0.002), 0, "room noise (-54 dBFS) draws dots")
        XCTAssertEqual(Int(LoudnessWindows.value(rms: 0.056)), 64, accuracy: 2, "close speech (-25 dBFS)")
        XCTAssertEqual(LoudnessWindows.value(rms: 0.5), 100, "shouting reaches the top")
        // No peak normalisation: a softer voice stays lower.
        XCTAssertLessThan(LoudnessWindows.value(rms: 0.02), LoudnessWindows.value(rms: 0.06))
    }

    func testWindowsKeepEveryMeasuredMomentAndExpireStaleAudio() {
        var w = LoudnessWindows()
        let levels: [Float] = [0.01, 0.1, 0.03, 0.2]
        for (i, rms) in levels.enumerated() { w.add(end: 10 + Double(i + 1) * 0.025, rms: rms) }
        XCTAssertEqual(w.newest(4), levels.map { LoudnessWindows.value(rms: $0) })
        XCTAssertEqual(w.pairs(2), [max(w.newest(4)[0], w.newest(4)[1]), max(w.newest(4)[2], w.newest(4)[3])])
        w.expireStale(now: 10.2)
        XCTAssertEqual(w.newest(4).last, LoudnessWindows.value(rms: 0.2), "fresh audio stays")
        w.expireStale(now: 10.6)
        XCTAssertEqual(w.newest(4), [0, 0, 0, 0], "a stalled microphone falls to the floor")
    }
}
