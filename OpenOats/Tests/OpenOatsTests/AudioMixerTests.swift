import XCTest
@testable import OpenOatsKit

final class AudioMixerTests: XCTestCase {

    func testMixSumsSamples() {
        let a: [Float] = [0.3, 0.5, -0.2]
        let b: [Float] = [0.1, 0.4, 0.3]
        let mixed = AudioMixer.mixSamples(a, b)
        XCTAssertEqual(mixed.count, 3)
        XCTAssertEqual(mixed[0], 0.4, accuracy: 0.001)
        XCTAssertEqual(mixed[1], 0.9, accuracy: 0.001)
        XCTAssertEqual(mixed[2], 0.1, accuracy: 0.001)
    }

    func testMixClipsAtBounds() {
        let a: [Float] = [0.8, -0.9]
        let b: [Float] = [0.5, -0.5]
        let mixed = AudioMixer.mixSamples(a, b)
        XCTAssertEqual(mixed[0], 1.0, accuracy: 0.001)
        XCTAssertEqual(mixed[1], -1.0, accuracy: 0.001)
    }

    func testMixDifferentLengthsUsesMinimum() {
        let a: [Float] = [0.1, 0.2, 0.3]
        let b: [Float] = [0.4, 0.5]
        let mixed = AudioMixer.mixSamples(a, b)
        XCTAssertEqual(mixed.count, 2)
    }
}
