import XCTest
@testable import OpenOatsKit

final class AssemblyAIBackendTests: XCTestCase {

    // MARK: - AssemblyAIBackend

    func testDisplayName() {
        let backend = AssemblyAIBackend(apiKey: "test-key")
        XCTAssertEqual(backend.displayName, "AssemblyAI")
    }

    func testCheckStatusWithoutApiKey() {
        let backend = AssemblyAIBackend(apiKey: "")
        let status = backend.checkStatus()
        XCTAssertEqual(status, .needsDownload(prompt: "AssemblyAI requires an API key. Set it in Settings → Transcription."))
    }

    func testCheckStatusWithApiKey() {
        let backend = AssemblyAIBackend(apiKey: "sk-test-12345")
        let status = backend.checkStatus()
        XCTAssertEqual(status, .ready)
    }

    // MARK: - SpeakerIdentifier

    func testSpeakerIdentificationHighMicEnergy() {
        var identifier = SpeakerIdentifier()

        // Feed mic buffer with high energy (loud speech)
        let highEnergySamples = [Float](repeating: 0.5, count: 1600)
        identifier.feedMicBuffer(highEnergySamples, at: 0)

        // Feed system buffer with low energy (quiet or silent)
        let lowEnergySamples = [Float](repeating: 0.01, count: 1600)
        identifier.feedSystemBuffer(lowEnergySamples, at: 0)

        // Mic RMS (~0.5) is much greater than sys RMS (~0.01) * 2.0 and > 0.01
        let result = identifier.identifySpeaker(label: "A", from: 0, to: 1600)
        XCTAssertTrue(result.isLocalUser, "Speaker should be identified as local user when mic energy is much higher than system energy")
        XCTAssertEqual(result.label, "A")
    }

    func testSpeakerIdentificationLowMicEnergy() {
        var identifier = SpeakerIdentifier()

        // Feed mic buffer with low energy (not speaking)
        let lowEnergySamples = [Float](repeating: 0.001, count: 1600)
        identifier.feedMicBuffer(lowEnergySamples, at: 0)

        // Feed system buffer with higher energy (remote speaker audio)
        let higherEnergySamples = [Float](repeating: 0.3, count: 1600)
        identifier.feedSystemBuffer(higherEnergySamples, at: 0)

        // Mic RMS (~0.001) is NOT > sys RMS (~0.3) * 2.0
        let result = identifier.identifySpeaker(label: "B", from: 0, to: 1600)
        XCTAssertFalse(result.isLocalUser, "Speaker should NOT be identified as local user when mic energy is low")
        XCTAssertEqual(result.label, "B")
    }

    func testSpeakerCalibrationReusesMapping() {
        var identifier = SpeakerIdentifier()

        // First: calibrate — high mic energy labels "A" as local user
        let highEnergySamples = [Float](repeating: 0.5, count: 1600)
        identifier.feedMicBuffer(highEnergySamples, at: 0)

        let lowEnergySamples = [Float](repeating: 0.01, count: 1600)
        identifier.feedSystemBuffer(lowEnergySamples, at: 0)

        let firstResult = identifier.identifySpeaker(label: "A", from: 0, to: 1600)
        XCTAssertTrue(firstResult.isLocalUser, "Initial calibration should identify speaker A as local user")

        // Second: feed ambiguous energy (both low) — label "A" should still be local user
        let ambiguousSamples = [Float](repeating: 0.005, count: 1600)
        identifier.feedMicBuffer(ambiguousSamples, at: 1600)
        identifier.feedSystemBuffer(ambiguousSamples, at: 1600)

        let secondResult = identifier.identifySpeaker(label: "A", from: 1600, to: 3200)
        XCTAssertTrue(secondResult.isLocalUser, "Once calibrated, speaker A should remain local user even with ambiguous energy")

        // Third: label "B" should NOT be local user
        let thirdResult = identifier.identifySpeaker(label: "B", from: 1600, to: 3200)
        XCTAssertFalse(thirdResult.isLocalUser, "Speaker B should not be local user after A was calibrated as local")
    }
}
