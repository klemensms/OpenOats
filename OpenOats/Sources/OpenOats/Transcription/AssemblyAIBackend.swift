import Foundation
import os

// MARK: - Speaker Identifier

/// Identifies which AssemblyAI speaker label corresponds to the local user
/// by comparing mic vs system audio energy for each segment's time range.
struct SpeakerIdentifier: Sendable {
    struct Result: Sendable {
        let label: String
        let isLocalUser: Bool
    }

    private var micBuffer: [(offset: Int, samples: [Float])] = []
    private var sysBuffer: [(offset: Int, samples: [Float])] = []
    private var localUserLabel: String?

    mutating func feedMicBuffer(_ samples: [Float], at offset: Int) {
        micBuffer.append((offset, samples))
        let maxSamples = 60 * 16000
        trimBuffer(&micBuffer, maxSamples: maxSamples)
    }

    mutating func feedSystemBuffer(_ samples: [Float], at offset: Int) {
        sysBuffer.append((offset, samples))
        let maxSamples = 60 * 16000
        trimBuffer(&sysBuffer, maxSamples: maxSamples)
    }

    mutating func identifySpeaker(label: String, from startSample: Int, to endSample: Int) -> Result {
        if let localLabel = localUserLabel {
            return Result(label: label, isLocalUser: label == localLabel)
        }

        let micRMS = rms(from: micBuffer, start: startSample, end: endSample)
        let sysRMS = rms(from: sysBuffer, start: startSample, end: endSample)

        if micRMS > sysRMS * 2.0 && micRMS > 0.01 {
            localUserLabel = label
            return Result(label: label, isLocalUser: true)
        }

        return Result(label: label, isLocalUser: false)
    }

    private func rms(from buffer: [(offset: Int, samples: [Float])], start: Int, end: Int) -> Float {
        var sum: Float = 0
        var count = 0
        for entry in buffer {
            let entryEnd = entry.offset + entry.samples.count
            guard entryEnd > start && entry.offset < end else { continue }
            let lo = max(0, start - entry.offset)
            let hi = min(entry.samples.count, end - entry.offset)
            for i in lo..<hi {
                sum += entry.samples[i] * entry.samples[i]
                count += 1
            }
        }
        guard count > 0 else { return 0 }
        return sqrt(sum / Float(count))
    }

    private func trimBuffer(_ buffer: inout [(offset: Int, samples: [Float])], maxSamples: Int) {
        var total = buffer.reduce(0) { $0 + $1.samples.count }
        while total > maxSamples, !buffer.isEmpty {
            total -= buffer.removeFirst().samples.count
        }
    }
}

// MARK: - AssemblyAI Backend

/// Cloud transcription backend using AssemblyAI's real-time streaming WebSocket API
/// with speaker diarization.
/// @unchecked Sendable: mutable state is guarded by sequential access from transcribe() calls.
final class AssemblyAIBackend: TranscriptionBackend, @unchecked Sendable {
    let displayName = "AssemblyAI"

    /// Display name for the local user in transcripts.
    var localUserName = "You"

    private let apiKey: String
    private let logger = Logger(subsystem: "com.openoats", category: "AssemblyAIBackend")

    private var webSocketTask: URLSessionWebSocketTask?
    private var session: URLSession?
    private var isPrepared = false
    private var speakerIdentifier = SpeakerIdentifier()
    private var pendingTranscripts: [String] = []
    private var totalSamplesSent: Int = 0

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    func checkStatus() -> BackendStatus {
        if apiKey.isEmpty {
            return .needsDownload(prompt: "AssemblyAI requires an API key. Set it in Settings → Transcription.")
        }
        return .ready
    }

    func prepare(onStatus: @Sendable (String) -> Void, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        onStatus("Connecting to AssemblyAI...")

        var components = URLComponents(string: "wss://api.assemblyai.com/v2/realtime/ws")!
        components.queryItems = [
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "encoding", value: "pcm_s16le"),
            URLQueryItem(name: "speaker_labels", value: "true"),
        ]

        var request = URLRequest(url: components.url!)
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")

        let urlSession = URLSession(configuration: .default)
        let task = urlSession.webSocketTask(with: request)
        task.resume()

        self.session = urlSession
        self.webSocketTask = task
        self.isPrepared = true

        // Start the receive loop
        startReceiving()

        onStatus("Connected to AssemblyAI")
        onProgress(1.0)
    }

    func transcribe(_ samples: [Float], locale: Locale, previousContext: String? = nil) async throws -> String {
        guard isPrepared, let webSocketTask else {
            throw TranscriptionBackendError.notPrepared
        }

        // Convert Float32 samples to PCM16 (Int16) and base64 encode
        let pcmData = samplesToPCM16(samples)
        let base64String = pcmData.base64EncodedString()

        let json: [String: Any] = ["audio_data": base64String]
        let jsonData = try JSONSerialization.data(withJSONObject: json)
        let jsonString = String(data: jsonData, encoding: .utf8) ?? "{}"

        let message = URLSessionWebSocketTask.Message.string(jsonString)
        try await webSocketTask.send(message)

        totalSamplesSent += samples.count

        // Return any pending transcripts that arrived via the receive loop
        let result = pendingTranscripts.joined(separator: " ")
        pendingTranscripts.removeAll()
        return result
    }

    func clearModelCache() {
        // Cloud backend — no local model cache to clear.
    }

    // MARK: - Speaker Identification

    /// Feed microphone audio buffer for speaker identification.
    func feedMicBuffer(_ samples: [Float], at offset: Int) {
        speakerIdentifier.feedMicBuffer(samples, at: offset)
    }

    /// Feed system audio buffer for speaker identification.
    func feedSystemBuffer(_ samples: [Float], at offset: Int) {
        speakerIdentifier.feedSystemBuffer(samples, at: offset)
    }

    // MARK: - WebSocket Lifecycle

    /// Disconnect from the AssemblyAI WebSocket.
    func disconnect() {
        if let webSocketTask {
            // Send terminate message per AssemblyAI protocol
            let terminateMessage = "{\"terminate_session\": true}"
            webSocketTask.send(.string(terminateMessage)) { [weak self] error in
                if let error {
                    self?.logger.warning("Error sending terminate: \(error.localizedDescription)")
                }
            }
            webSocketTask.cancel(with: .normalClosure, reason: nil)
        }
        self.webSocketTask = nil
        self.session?.invalidateAndCancel()
        self.session = nil
        self.isPrepared = false
    }

    // MARK: - Private

    private func startReceiving() {
        guard let webSocketTask else { return }

        webSocketTask.receive { [weak self] result in
            guard let self else { return }

            switch result {
            case .success(let message):
                self.handleMessage(message)
                self.startReceiving() // Continue listening
            case .failure(let error):
                self.logger.error("WebSocket receive error: \(error.localizedDescription)")
            }
        }
    }

    private func handleMessage(_ message: URLSessionWebSocketTask.Message) {
        guard case .string(let text) = message,
              let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        let messageType = json["message_type"] as? String

        // Only process FinalTranscript messages
        guard messageType == "FinalTranscript" else { return }

        guard let words = json["words"] as? [[String: Any]] else { return }

        var segments: [(speaker: String, text: String)] = []

        for word in words {
            guard let text = word["text"] as? String,
                  let speaker = word["speaker"] as? String else { continue }

            let startMs = word["start"] as? Int ?? 0
            let endMs = word["end"] as? Int ?? 0

            // Convert milliseconds to sample offsets (16kHz)
            let startSample = startMs * 16
            let endSample = endMs * 16

            let result = speakerIdentifier.identifySpeaker(
                label: speaker,
                from: startSample,
                to: endSample
            )

            let displayName = result.isLocalUser ? localUserName : "Speaker \(result.label)"

            if let last = segments.last, last.speaker == displayName {
                segments[segments.count - 1].text += " \(text)"
            } else {
                segments.append((speaker: displayName, text: text))
            }
        }

        let transcript = segments.map { "\($0.speaker): \($0.text)" }.joined(separator: "\n")
        if !transcript.isEmpty {
            pendingTranscripts.append(transcript)
        }
    }

    private func samplesToPCM16(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            var int16 = Int16(clamped * Float(Int16.max))
            data.append(Data(bytes: &int16, count: 2))
        }
        return data
    }
}
