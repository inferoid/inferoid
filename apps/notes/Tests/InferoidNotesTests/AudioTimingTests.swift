import AVFoundation
import XCTest
@testable import InferoidNotesKit

/// Transcript timing: the call side must stay in step with the clock and be read at the rate it really arrives at.
/// Seen 12-02: call audio labelled 48 kHz while arriving at about half that; the other person's lines ran at half
/// speed (07:46 for a 15:35 call) and their voice reached the speech model sped up.
final class AudioTimingTests: XCTestCase {
    private func tap(rate: Double, channels: UInt32 = 2) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved,
                                    mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                    mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
    }

    func testMeasuredRateSnapsToTheNearestStandardRate() {
        XCTAssertEqual(SystemAudioCapture.nearestStandardRate(23_950), 24_000)
        XCTAssertEqual(SystemAudioCapture.nearestStandardRate(47_800), 48_000)
        XCTAssertEqual(SystemAudioCapture.nearestStandardRate(16_090), 16_000)
        XCTAssertEqual(SystemAudioCapture.nearestStandardRate(44_000), 44_100)
    }

    func testOnlyARealRateDifferenceCountsAsAMismatch() {
        XCTAssertTrue(SystemAudioCapture.rateMismatch(measured: 24_000, labelled: 48_000))
        XCTAssertTrue(SystemAudioCapture.rateMismatch(measured: 16_000, labelled: 48_000))
        XCTAssertFalse(SystemAudioCapture.rateMismatch(measured: 47_400, labelled: 48_000))   // callback jitter
        XCTAssertTrue(SystemAudioCapture.rateMismatch(measured: 44_100, labelled: 48_000))    // 8.1%: plays 8% fast
        XCTAssertFalse(SystemAudioCapture.rateMismatch(measured: 46_000, labelled: 48_000))   // within 8%
        XCTAssertFalse(SystemAudioCapture.rateMismatch(measured: 24_000, labelled: 0))
    }

    func testCallAudioIsReadAtTheRateItReallyArrivesAt() {
        let t = tap(rate: 48_000)
        XCTAssertEqual(SystemAudioCapture.effectiveDescription(tap: t, deviceRate: 24_000, override: nil).mSampleRate, 24_000)
        XCTAssertEqual(SystemAudioCapture.effectiveDescription(tap: t, deviceRate: 24_000, override: 16_000).mSampleRate, 16_000)
        XCTAssertEqual(SystemAudioCapture.effectiveDescription(tap: t, deviceRate: nil, override: nil).mSampleRate, 48_000)
        XCTAssertEqual(SystemAudioCapture.effectiveDescription(tap: t, deviceRate: 24_000, override: nil).mChannelsPerFrame, 2)
    }

    func testLagIsClockTimeMinusAudioReceived() {
        let now = Date()
        let s = ChannelStats.Snapshot(lastCallback: now, lastSound: now, firstSample: now.addingTimeInterval(-10),
                                      total: 5 * Segmenter.rate)
        XCTAssertEqual(ChannelStats.lagSeconds(s, now: now), 5, accuracy: 0.001)
        let fresh = ChannelStats.Snapshot(lastCallback: now, lastSound: now, firstSample: nil, total: 0)
        XCTAssertEqual(ChannelStats.lagSeconds(fresh, now: now), 0)
    }

    func testClockRatioShowsAHalfSpeedChannel() {
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        let half = ChannelStats.Snapshot(lastCallback: first.addingTimeInterval(930), lastSound: first,
                                         firstSample: first, total: 465 * Segmenter.rate)
        XCTAssertEqual(ChannelStats.clockRatio(half)!, 0.5, accuracy: 0.001)
        let short = ChannelStats.Snapshot(lastCallback: first.addingTimeInterval(3), lastSound: first,
                                          firstSample: first, total: 3 * Segmenter.rate)
        XCTAssertNil(ChannelStats.clockRatio(short))
    }
}
