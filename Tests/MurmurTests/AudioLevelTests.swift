import XCTest

/// Pins the meter mapping both apps draw from.
final class AudioLevelTests: XCTestCase {
    func testMapsTheSpeechRangeToZeroThroughOne() {
        XCTAssertEqual(AudioLevel.normalized(db: AudioLevel.decibels(rms: 0)), 0)
        XCTAssertEqual(AudioLevel.normalized(db: -30), 0.5, accuracy: 0.001)
        XCTAssertEqual(AudioLevel.normalized(db: AudioLevel.decibels(rms: 1)), 1)
    }

    func testRisesFasterThanItFalls() {
        XCTAssertEqual(AudioLevel.smoothed(1, from: 0), 0.6, accuracy: 0.001)
        XCTAssertEqual(AudioLevel.smoothed(0, from: 1), 0.8, accuracy: 0.001)
    }
}
