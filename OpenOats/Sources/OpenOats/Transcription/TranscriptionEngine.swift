import AVFoundation
import CoreAudio
import FluidAudio
import Observation
import os

/// Simple file logger for diagnostics — writes to /tmp/openoats.log
func diagLog(_ msg: String) {
    let line = "\(Date()): \(msg)\n"
    let path = "/tmp/openoats.log"
    if let fh = FileHandle(forWritingAtPath: path) {
        fh.seekToEndOfFile()
        fh.write(line.data(using: .utf8)!)
        fh.closeFile()
    } else {
        FileManager.default.createFile(atPath: path, contents: line.data(using: .utf8))
    }
}

enum TranscriptionEngineError: LocalizedError {
    case transcriberNotInitialized

    var errorDescription: String? {
        switch self {
        case .transcriberNotInitialized:
            "Transcription engine is not initialized. Please check your audio settings."
        }
    }
}

/// Orchestrates dual StreamingTranscriber instances for mic (you) and system audio (them).
@Observable
@MainActor
final class TranscriptionEngine {
    enum Mode {
        case live
        case scripted([Utterance])
    }

    // These properties are read from SwiftUI body during view evaluation.
    // SwiftUI's ViewBodyAccessor doesn't carry MainActor executor context
    // in Swift 6.2, so @MainActor-isolated @Observable properties trigger
    // a failing runtime check in SerialExecutor.isMainExecutor.getter
    // (EXC_BAD_ACCESS / KERN_PROTECTION_FAILURE).
    //
    // We use @ObservationIgnored nonisolated(unsafe) backing storage with
    // manual observation tracking to bypass the MainActor check while
    // keeping SwiftUI reactivity. Mutations only happen on MainActor.
    @ObservationIgnored nonisolated(unsafe) private var _isRunning = false
    var isRunning: Bool {
        get { access(keyPath: \.isRunning); return _isRunning }
        set { withMutation(keyPath: \.isRunning) { _isRunning = newValue } }
    }

    @ObservationIgnored nonisolated(unsafe) private var _assetStatus: String = "Ready"
    var assetStatus: String {
        get { access(keyPath: \.assetStatus); return _assetStatus }
        set { withMutation(keyPath: \.assetStatus) { _assetStatus = newValue } }
    }

    @ObservationIgnored nonisolated(unsafe) private var _lastError: String?
    var lastError: String? {
        get { access(keyPath: \.lastError); return _lastError }
        set { withMutation(keyPath: \.lastError) { _lastError = newValue } }
    }

    @ObservationIgnored nonisolated(unsafe) private var _needsModelDownload = false
    var needsModelDownload: Bool {
        get { access(keyPath: \.needsModelDownload); return _needsModelDownload }
        set { withMutation(keyPath: \.needsModelDownload) { _needsModelDownload = newValue } }
    }

    @ObservationIgnored nonisolated(unsafe) private var _downloadConfirmed = false
    var downloadConfirmed: Bool {
        get { access(keyPath: \.downloadConfirmed); return _downloadConfirmed }
        set { withMutation(keyPath: \.downloadConfirmed) { _downloadConfirmed = newValue } }
    }

    @ObservationIgnored nonisolated(unsafe) private var _downloadProgress: Double?
    /// Fraction complete (0…1) during model download, nil when not downloading.
    var downloadProgress: Double? {
        get { access(keyPath: \.downloadProgress); return _downloadProgress }
        set { withMutation(keyPath: \.downloadProgress) { _downloadProgress = newValue } }
    }

    private let systemCapture = SystemAudioCapture()
    private let micCapture = MicCapture()
    private let transcriptStore: TranscriptStore
    private let settings: AppSettings
    private let mode: Mode

    /// Audio level from mic for the UI meter.
    /// nonisolated is safe here — micCapture.audioLevel is thread-safe (NSLock).
    nonisolated var audioLevel: Float {
        switch mode {
        case .live:
            micCapture.audioLevel
        case .scripted:
            _isRunning ? 0.35 : 0
        }
    }

    /// Mute/unmute the microphone. When muted, mic audio is not transcribed
    /// and the audio level reads as 0. System audio continues normally.
    nonisolated var isMicMuted: Bool {
        get { micCapture.isMuted }
        set { micCapture.isMuted = newValue }
    }

    private var micTask: Task<Void, Never>?
    private var sysTask: Task<Void, Never>?
    /// Keeps the mic stream alive for the audio level meter when transcription isn't running.
    private var micKeepAliveTask: Task<Void, Never>?

    /// Separate backend instances for mic and system audio.
    /// Parakeet keeps mutable decoder state per manager, so mic and system audio
    /// need separate instances even when they share the same loaded model files.
    /// For Qwen3 (actor-based, thread-safe), both point to the same backend instance.
    private var micBackend: (any TranscriptionBackend)?
    private var systemBackend: (any TranscriptionBackend)?
    private var vadManager: VadManager?

    /// Audio recorder for tapping streams (set by ContentView when recording is enabled).
    var audioRecorder: AudioRecorder?

    /// Speaker diarization manager for system audio (nil when diarization is disabled).
    private var diarizationManager: DiarizationManager?

    /// Live transcript writer for AssemblyAI mode (nil when not using cloud transcription).
    private var liveTranscriptWriter: LiveTranscriptWriter?
    /// Audio mixer for merging mic + system streams in AssemblyAI mode.
    private var audioMixer: AudioMixer?
    /// Typed reference to AssemblyAI backend for disconnect/mic-feed (nil for local backends).
    private var assemblyAIBackend: AssemblyAIBackend?
    /// Session start time for elapsed timestamp calculations in AssemblyAI mode.
    private var sessionStartTime: Date?

    /// Tracks the resolved mic device ID currently in use.
    private var currentMicDeviceID: AudioDeviceID = 0

    /// Tracks whether user selected "System Default" (0) or a specific device.
    private var userSelectedDeviceID: AudioDeviceID = 0

    /// Listens for default input device changes at the OS level.
    private var defaultDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    /// Listens for default output device changes at the OS level.
    private var defaultOutputDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var micRestartTask: Task<Void, Never>?
    private var sysRestartTask: Task<Void, Never>?
    private var pendingMicDeviceID: AudioDeviceID?
    private var pendingSystemAudioRestart = false

    init(transcriptStore: TranscriptStore, settings: AppSettings, mode: Mode = .live) {
        self.transcriptStore = transcriptStore
        self.settings = settings
        self.mode = mode
        switch mode {
        case .live:
            self.needsModelDownload = Self.modelNeedsDownload(settings.transcriptionModel)
        case .scripted:
            self.needsModelDownload = false
        }
    }

    func refreshModelAvailability() {
        switch mode {
        case .live:
            needsModelDownload = Self.modelNeedsDownload(settings.transcriptionModel)
        case .scripted:
            needsModelDownload = false
        }
    }

    func start(
        locale: Locale,
        inputDeviceID: AudioDeviceID = 0,
        transcriptionModel: TranscriptionModel
    ) async {
        diagLog("[ENGINE-0] start() called, isRunning=\(isRunning)")
        guard !isRunning else { return }
        lastError = nil
        refreshModelAvailability()

        if case .scripted(let scriptedUtterances) = mode {
            downloadConfirmed = false
            assetStatus = "Transcribing (UI Test)"
            isRunning = true
            for utterance in scriptedUtterances {
                transcriptStore.append(utterance)
            }
            return
        }

        if let localeMismatchMessage = localeMismatchMessage(
            for: locale,
            transcriptionModel: transcriptionModel
        ) {
            lastError = localeMismatchMessage
            assetStatus = "Ready"
            return
        }

        // Block start if models need downloading and user hasn't confirmed
        if needsModelDownload && !downloadConfirmed {
            return
        }

        guard await ensureMicrophonePermission() else { return }

        isRunning = true

        // 1. Load transcription models via backend protocol
        let isDownloading = needsModelDownload
        assetStatus = isDownloading
            ? "Downloading \(transcriptionModel.displayName)..."
            : "Loading \(transcriptionModel.displayName)..."
        if isDownloading { downloadProgress = 0 }
        diagLog("[ENGINE-1] loading transcription model \(transcriptionModel.rawValue)...")
        do {
            let vocab = settings.transcriptionCustomVocabulary
            let apiKey = settings.assemblyAIApiKey
            let mic = transcriptionModel.makeBackend(customVocabulary: vocab, apiKey: apiKey)
            try await mic.prepare(
                onStatus: { [weak self] status in
                    Task { @MainActor in
                        self?.assetStatus = status
                    }
                },
                onProgress: { [weak self] fraction in
                    Task { @MainActor in
                        self?.downloadProgress = fraction
                    }
                }
            )
            self.micBackend = mic

            // Parakeet needs a separate backend for system audio (mutable decoder state).
            // Qwen3 is actor-based and thread-safe, so reuse the same instance.
            // AssemblyAI uses a merged stream with a single backend — no system backend needed.
            if transcriptionModel == .qwen3ASR06B || transcriptionModel == .assemblyAI {
                self.systemBackend = mic
            } else {
                let sys = transcriptionModel.makeBackend(customVocabulary: vocab, apiKey: apiKey)
                try await sys.prepare { _ in }
                self.systemBackend = sys
            }

            assetStatus = "Loading VAD model..."
            diagLog("[ENGINE-1b] loading VAD model...")
            let vad = try await VadManager()
            self.vadManager = vad

            // Optionally load speaker diarization model
            if settings.enableDiarization {
                assetStatus = "Loading diarization model..."
                diagLog("[ENGINE-1c] loading LS-EEND diarization model...")
                let dm = DiarizationManager()
                let variant = LSEENDVariant(rawValue: settings.diarizationVariant.rawValue) ?? .dihard3
                try await dm.load(variant: variant)
                self.diarizationManager = dm
                diagLog("[ENGINE-1c] diarization model loaded")
            } else {
                self.diarizationManager = nil
            }

            // Configure AssemblyAI-specific resources
            if transcriptionModel == .assemblyAI, let aaiBackend = mic as? AssemblyAIBackend {
                self.assemblyAIBackend = aaiBackend
                let transcriptsDir = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Obsidian/transcripts")
                let writer = LiveTranscriptWriter(outputDirectory: transcriptsDir, title: "Meeting")
                try writer.start()
                self.liveTranscriptWriter = writer
                self.sessionStartTime = .now
                diagLog("[ENGINE-1d] AssemblyAI backend configured, live transcript started")
            }

            needsModelDownload = false
            downloadConfirmed = false
            downloadProgress = nil
            assetStatus = "Models ready"
            diagLog("[ENGINE-2] transcription model loaded")
        } catch {
            let msg = "Failed to load models: \(error.localizedDescription)"
            diagLog("[ENGINE-2-FAIL] \(msg)")
            lastError = msg
            assetStatus = "Ready"
            isRunning = false
            downloadProgress = nil
            // Clear corrupt cache so the next attempt triggers a fresh download
            settings.transcriptionModel.makeBackend().clearModelCache()
            diagLog("[ENGINE-2-FAIL] cleared model cache for \(settings.transcriptionModel.rawValue)")
            needsModelDownload = true
            downloadConfirmed = false
            return
        }

        guard let vadManager else { return }

        // 2. Start mic capture
        userSelectedDeviceID = inputDeviceID
        guard let targetMicID = resolvedMicDeviceID(for: inputDeviceID) else {
            let msg = unavailableMicMessage(for: inputDeviceID)
            diagLog("[ENGINE-3-FAIL] \(msg)")
            lastError = msg
            assetStatus = "Ready"
            isRunning = false
            return
        }
        currentMicDeviceID = targetMicID
        // AEC (voice processing) conflicts with system audio capture on macOS —
        // both cause CoreAudio aggregate-device reconfiguration that can stall the
        // mic stream. Since system audio capture is always active during recording,
        // AEC must be disabled to prevent capture failures.
        let useAEC = false
        if settings.enableEchoCancellation {
            diagLog("[ENGINE-3] AEC disabled — conflicts with system audio capture")
        }

        if transcriptionModel == .assemblyAI {
            // AssemblyAI merged-stream mode: combine mic + system into one stream
            diagLog("[ENGINE-3] starting merged stream for AssemblyAI, targetMicID=\(String(describing: targetMicID))")
            await startMergedStream(
                locale: locale,
                vadManager: vadManager,
                micDeviceID: targetMicID
            )
        } else {
            // Existing dual-stream mode for local backends
            diagLog("[ENGINE-3] starting mic capture, targetMicID=\(String(describing: targetMicID)), aec=\(useAEC)")
            startMicStream(
                locale: locale,
                vadManager: vadManager,
                deviceID: targetMicID,
                echoCancellation: useAEC
            )

            // Check for immediate mic capture failure
            if let micError = micCapture.captureError {
                diagLog("[ENGINE-3-FAIL] mic capture error: \(micError)")
                lastError = micError
            }

            // Health check: if mic produces no audio within 5 seconds, retry once
            // without AEC before surfacing the error.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard let self, self.isRunning else { return }
                if !self.micCapture.hasCapturedFrames && self.micCapture.captureError == nil {
                    if useAEC {
                        diagLog("[ENGINE-HEALTH] no mic audio after 5s with AEC, retrying without")
                        self.micCapture.finishStream()
                        await self.micTask?.value
                        self.micTask = nil
                        self.micCapture.stop()
                        self.startMicStream(
                            locale: locale,
                            vadManager: vadManager,
                            deviceID: targetMicID,
                            echoCancellation: false
                        )
                    } else {
                        diagLog("[ENGINE-HEALTH] no mic audio after 5s")
                        self.lastError = "Microphone is not producing audio. Check your input device in System Settings."
                    }
                }
            }

            // 3. Start system audio capture
            await startSystemAudioStream(locale: locale, vadManager: vadManager)
        }

        assetStatus = "Transcribing (\(micBackend?.displayName ?? transcriptionModel.displayName))"
        diagLog("[ENGINE-6] all transcription tasks started")

        // Install CoreAudio listeners for live device routing changes
        installDefaultDeviceListener()
        installDefaultOutputDeviceListener()
    }

    /// Restart only the mic capture with a new device, keeping system audio and models intact.
    /// Pass the raw setting value (0 = system default, or a specific AudioDeviceID).
    func restartMic(inputDeviceID: AudioDeviceID) {
        if case .scripted = mode { return }
        guard isRunning else { return }
        pendingMicDeviceID = inputDeviceID

        if micRestartTask != nil {
            diagLog("[ENGINE-MIC-SWAP] queued restart for device \(inputDeviceID)")
            return
        }

        micRestartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.micRestartTask = nil }

            while self.isRunning, let requestedDeviceID = self.pendingMicDeviceID {
                self.pendingMicDeviceID = nil
                await self.performMicRestart(inputDeviceID: requestedDeviceID)
            }
        }
    }

    // MARK: - Default Device Listener

    private func installDefaultDeviceListener() {
        guard defaultDeviceListenerBlock == nil else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            Task { @MainActor in
                guard self.isRunning, self.userSelectedDeviceID == 0 else { return }
                self.restartMic(inputDeviceID: 0)
            }
        }
        defaultDeviceListenerBlock = block

        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
    }

    private func removeDefaultDeviceListener() {
        guard let block = defaultDeviceListenerBlock else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        defaultDeviceListenerBlock = nil
    }

    private func installDefaultOutputDeviceListener() {
        guard defaultOutputDeviceListenerBlock == nil else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            Task { @MainActor in
                guard self.isRunning else { return }
                self.restartSystemAudio()
            }
        }
        defaultOutputDeviceListenerBlock = block

        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
    }

    private func removeDefaultOutputDeviceListener() {
        guard let block = defaultOutputDeviceListenerBlock else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        defaultOutputDeviceListenerBlock = nil
    }

    private func ensureMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted {
                lastError = "Microphone access denied. Enable it in System Settings > Privacy & Security > Microphone."
                assetStatus = "Ready"
            }
            return granted
        case .denied, .restricted:
            lastError = "Microphone access is disabled. Enable it in System Settings > Privacy & Security > Microphone."
            assetStatus = "Ready"
            return false
        @unknown default:
            lastError = "Unable to verify microphone permission."
            assetStatus = "Ready"
            return false
        }
    }

    func finalize() async {
        if case .scripted = mode {
            isRunning = false
            assetStatus = "Ready"
            transcriptStore.volatileYouText = ""
            transcriptStore.volatileThemText = ""
            return
        }

        removeDefaultDeviceListener()
        removeDefaultOutputDeviceListener()
        micRestartTask?.cancel()
        sysRestartTask?.cancel()
        micRestartTask = nil
        sysRestartTask = nil
        pendingMicDeviceID = nil
        pendingSystemAudioRestart = false
        micKeepAliveTask?.cancel()

        micCapture.finishStream()
        systemCapture.finishStream()

        await micTask?.value
        await sysTask?.value

        micCapture.stop()
        await systemCapture.stop()

        micTask = nil
        sysTask = nil
        pendingMicDeviceID = nil
        micKeepAliveTask = nil
        currentMicDeviceID = 0
        // Finalize and release diarization manager
        if let dm = diarizationManager {
            await dm.finalize()
        }
        diarizationManager = nil

        // Finalize AssemblyAI resources:
        // 1. Close the bridge's stdin (triggers silence flush + terminate in the bridge)
        // 2. Wait for the bridge to finish processing
        // 3. Drain final transcripts
        if let aai = assemblyAIBackend {
            diagLog("[ENGINE] closing bridge stdin and waiting for final transcripts...")
            // Close stdin — bridge will send silence, wait 2s, flush, then exit
            aai.closeBridgeStdin()
            // Wait for bridge to complete its flush cycle (silence + 2s wait + processing)
            try? await Task.sleep(for: .seconds(5))
            // Drain any final transcripts that arrived
            let finals = aai.drainTranscripts()
            for text in finals {
                let (speaker, cleanText) = Self.parseSpeakerText(text)
                if !cleanText.isEmpty {
                    let elapsed = Date.now.timeIntervalSince(sessionStartTime ?? .now)
                    transcriptStore.append(Utterance(text: cleanText, speaker: speaker))
                    liveTranscriptWriter?.appendUtterance(
                        speaker: speaker.displayLabel,
                        text: cleanText,
                        timestamp: elapsed
                    )
                }
            }
            aai.disconnect()
        }
        assemblyAIBackend = nil
        if let writer = liveTranscriptWriter, let startTime = sessionStartTime {
            let duration = Date.now.timeIntervalSince(startTime)
            try? writer.finalize(duration: duration, participants: [])
        }
        liveTranscriptWriter = nil
        audioMixer = nil
        sessionStartTime = nil

        micBackend = nil
        systemBackend = nil
        transcriptStore.volatileYouText = ""
        transcriptStore.volatileThemText = ""
        isRunning = false
        assetStatus = "Ready"
    }

    func stop() {
        if case .scripted = mode {
            isRunning = false
            assetStatus = "Ready"
            transcriptStore.volatileYouText = ""
            transcriptStore.volatileThemText = ""
            return
        }

        removeDefaultDeviceListener()
        removeDefaultOutputDeviceListener()
        micRestartTask?.cancel()
        sysRestartTask?.cancel()
        micRestartTask = nil
        sysRestartTask = nil
        pendingMicDeviceID = nil
        pendingSystemAudioRestart = false
        micTask?.cancel()
        sysTask?.cancel()
        micKeepAliveTask?.cancel()
        micTask = nil
        sysTask = nil
        micKeepAliveTask = nil
        Task { await systemCapture.stop() }
        micCapture.stop()
        currentMicDeviceID = 0
        assemblyAIBackend?.disconnect()
        assemblyAIBackend = nil
        liveTranscriptWriter = nil
        audioMixer = nil
        sessionStartTime = nil
        micBackend = nil
        systemBackend = nil
        transcriptStore.volatileYouText = ""
        transcriptStore.volatileThemText = ""
        isRunning = false
        assetStatus = "Ready"
    }

    private func performMicRestart(inputDeviceID: AudioDeviceID) async {
        guard isRunning, let vadManager else { return }

        userSelectedDeviceID = inputDeviceID

        guard let targetMicID = resolvedMicDeviceID(for: inputDeviceID) else {
            let msg = unavailableMicMessage(for: inputDeviceID)
            diagLog("[ENGINE-MIC-SWAP-FAIL] \(msg)")
            lastError = msg
            return
        }

        guard targetMicID != currentMicDeviceID else {
            diagLog("[ENGINE-MIC-SWAP] same device \(targetMicID), skipping")
            return
        }

        diagLog("[ENGINE-MIC-SWAP] switching mic from \(currentMicDeviceID) to \(targetMicID)")

        micCapture.finishStream()
        await micTask?.value

        if Task.isCancelled || !isRunning {
            return
        }

        micTask = nil
        micCapture.stop()
        startMicStream(
            locale: settings.locale,
            vadManager: vadManager,
            deviceID: targetMicID
        )
        currentMicDeviceID = targetMicID
        lastError = nil

        diagLog("[ENGINE-MIC-SWAP] mic restarted on device \(targetMicID)")
    }

    private func restartSystemAudio() {
        guard isRunning else { return }
        pendingSystemAudioRestart = true

        if sysRestartTask != nil {
            diagLog("[ENGINE-SYS-SWAP] queued restart")
            return
        }

        sysRestartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.sysRestartTask = nil }

            while self.isRunning, self.pendingSystemAudioRestart {
                self.pendingSystemAudioRestart = false
                await self.performSystemAudioRestart()
            }
        }
    }

    private func performSystemAudioRestart() async {
        guard isRunning, let vadManager else { return }

        diagLog("[ENGINE-SYS-SWAP] restarting system audio stream")

        systemCapture.finishStream()
        await sysTask?.value

        if Task.isCancelled || !isRunning {
            return
        }

        sysTask = nil
        await systemCapture.stop()
        await startSystemAudioStream(locale: settings.locale, vadManager: vadManager)

        diagLog("[ENGINE-SYS-SWAP] system audio stream restarted")
    }

    private func startMicStream(
        locale: Locale,
        vadManager: VadManager,
        deviceID: AudioDeviceID,
        echoCancellation: Bool = false
    ) {
        var micStream = micCapture.bufferStream(deviceID: deviceID, echoCancellation: echoCancellation)
        if let recorder = audioRecorder {
            micStream = Self.tappedStream(micStream) { buffer in
                recorder.writeMicBuffer(buffer)
            }
        }
        let store = transcriptStore
        guard let micTranscriber = makeTranscriber(
            locale: locale,
            speaker: .you,
            vadManager: vadManager,
            onPartial: { text in
                Task { @MainActor in store.volatileYouText = text }
            },
            onFinal: { text in
                Task { @MainActor in
                    store.volatileYouText = ""
                    store.append(Utterance(text: text, speaker: .you))
                }
            }
        ) else {
            lastError = "Failed to create transcriber. Try restarting."
            isRunning = false
            assetStatus = "Ready"
            return
        }
        micTask = Task.detached {
            await micTranscriber.run(stream: micStream)
        }
    }

    /// AssemblyAI merged-stream mode: merge mic + system audio into a single stream,
    /// send to one AssemblyAI backend with speaker diarization.
    private func startMergedStream(
        locale: Locale,
        vadManager: VadManager,
        micDeviceID: AudioDeviceID
    ) async {
        var micStream = micCapture.bufferStream(deviceID: micDeviceID, echoCancellation: false)
        if let recorder = audioRecorder {
            micStream = Self.tappedStream(micStream) { buffer in
                recorder.writeMicBuffer(buffer)
            }
        }

        let store = transcriptStore
        let writer = liveTranscriptWriter
        let startTime = sessionStartTime ?? .now

        guard let micBackend else {
            lastError = "Failed to create transcriber. Try restarting."
            isRunning = false
            assetStatus = "Ready"
            return
        }

        let aaiBackend = assemblyAIBackend

        diagLog("[ENGINE-MERGED-1] starting system audio capture for merge...")
        let sysStreams: SystemAudioCapture.CaptureStreams
        do {
            sysStreams = try await systemCapture.bufferStream()
            diagLog("[ENGINE-MERGED-2] system audio capture started OK")
        } catch {
            let msg = "Failed to start system audio: \(error.localizedDescription)"
            diagLog("[ENGINE-MERGED-FAIL] \(msg)")
            lastError = msg
            return
        }

        var sysStream = sysStreams.systemAudio
        if let recorder = audioRecorder {
            sysStream = Self.tappedStream(sysStream) { buffer in
                recorder.writeSysBuffer(buffer)
            }
        }

        // Merge mic + system audio into a single stream, then pipe to bridge.
        // AssemblyAI handles VAD and endpointing — we send continuous audio.
        let mixer = AudioMixer(backend: aaiBackend)
        self.audioMixer = mixer
        let mergedStream = mixer.mergedStream(mic: micStream, system: sysStream)

        /// Convert AVAudioPCMBuffer to 16kHz mono PCM16 Data
        nonisolated func bufferToPCM16(_ buffer: AVAudioPCMBuffer) -> Data? {
            guard let channelData = buffer.floatChannelData else { return nil }
            let frameCount = Int(buffer.frameLength)
            guard frameCount > 0 else { return nil }
            let samples = Array(UnsafeBufferPointer(start: channelData[0], count: frameCount))
            let sourceSR = buffer.format.sampleRate
            let targetSamples: [Float]
            if abs(sourceSR - 16000) < 1 {
                targetSamples = samples
            } else {
                let ratio = 16000.0 / sourceSR
                let targetCount = Int(Double(frameCount) * ratio)
                var resampled = [Float](repeating: 0, count: targetCount)
                for i in 0..<targetCount {
                    resampled[i] = samples[min(Int(Double(i) / ratio), frameCount - 1)]
                }
                targetSamples = resampled
            }
            var data = Data(capacity: targetSamples.count * 2)
            for s in targetSamples {
                var int16 = Int16(max(-1.0, min(1.0, s)) * Float(Int16.max))
                data.append(Data(bytes: &int16, count: 2))
            }
            return data
        }

        // Single task: pipe merged audio to bridge
        micTask = Task.detached {
            for await buffer in mergedStream {
                if let pcm = bufferToPCM16(buffer) {
                    aaiBackend?.writeToBridge(pcm)
                }
            }
        }

        // Poll for transcripts from the bridge and append to store + writer
        Task { @MainActor [weak self] in
            while let self, self.isRunning {
                let transcripts = aaiBackend?.drainTranscripts() ?? []
                for text in transcripts {
                    let (speaker, cleanText) = Self.parseSpeakerText(text)
                    if !cleanText.isEmpty {
                        let elapsed = Date.now.timeIntervalSince(startTime)
                        store.append(Utterance(text: cleanText, speaker: speaker))
                        writer?.appendUtterance(
                            speaker: speaker.displayLabel,
                            text: cleanText,
                            timestamp: elapsed
                        )
                    }
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }

        diagLog("[ENGINE-MERGED-3] merged audio pipe to AssemblyAI bridge started")
    }

    /// Parse "[Speaker A] text" format from AssemblyAI backend into Speaker + clean text.
    private static func parseSpeakerText(_ text: String) -> (Speaker, String) {
        guard text.hasPrefix("[") else { return (.them, text) }
        guard let closeBracket = text.firstIndex(of: "]") else { return (.them, text) }

        let label = String(text[text.index(after: text.startIndex)..<closeBracket])
        let cleanText = String(text[text.index(after: closeBracket)...]).trimmingCharacters(in: .whitespaces)

        if label == "You" || label.contains("Klemens") || label.contains("Stelk") {
            return (.you, cleanText)
        } else if label.hasPrefix("Speaker ") {
            let suffix = String(label.dropFirst("Speaker ".count))
            // AssemblyAI labels: "A", "B", "C" (single letter) or "UNKNOWN"
            if suffix == "UNKNOWN" || suffix.isEmpty {
                return (.them, cleanText)
            } else if suffix.count == 1, let first = suffix.first, first.isLetter {
                let n = Int(first.asciiValue! - Character("A").asciiValue!) + 1
                return (.remote(n), cleanText)
            }
        }
        return (.them, cleanText)
    }

    private func startSystemAudioStream(
        locale: Locale,
        vadManager: VadManager
    ) async {
        diagLog("[ENGINE-4] starting system audio capture...")

        let sysStreams: SystemAudioCapture.CaptureStreams
        do {
            sysStreams = try await systemCapture.bufferStream()
            diagLog("[ENGINE-5] system audio capture started OK")
            clearSystemAudioErrorIfPresent()
        } catch {
            let msg = "Failed to start system audio: \(error.localizedDescription)"
            diagLog("[ENGINE-5-FAIL] \(msg)")
            lastError = msg
            return
        }

        var sysStream = sysStreams.systemAudio
        if let recorder = audioRecorder {
            sysStream = Self.tappedStream(sysStream) { buffer in
                recorder.writeSysBuffer(buffer)
            }
        }

        // Track cumulative audio time for diarizer speaker attribution
        let sysAudioTime = SyncDouble()

        // Tee system audio to diarization manager if enabled
        if let dm = diarizationManager {
            let diarFlushSize = 16000
            let originalSysStream = sysStream
            let (diarTapped, diarContinuation) = AsyncStream<AVAudioPCMBuffer>.makeStream()
            Task {
                nonisolated(unsafe) let safeDm = dm
                var diarBuf: [Float] = []
                for await buffer in originalSysStream {
                    nonisolated(unsafe) let b = buffer
                    diarContinuation.yield(b)
                    guard let channelData = buffer.floatChannelData else { continue }
                    let frameCount = Int(buffer.frameLength)
                    sysAudioTime.add(Double(frameCount) / buffer.format.sampleRate)
                    diarBuf.append(contentsOf: UnsafeBufferPointer(start: channelData[0], count: frameCount))
                    if diarBuf.count >= diarFlushSize {
                        let batch = diarBuf
                        diarBuf.removeAll(keepingCapacity: true)
                        try? await safeDm.feedAudio(batch)
                    }
                }
                // Flush tail
                if !diarBuf.isEmpty {
                    try? await safeDm.feedAudio(diarBuf)
                }
                diarContinuation.finish()
            }
            sysStream = diarTapped
        }

        let store = transcriptStore
        guard let sysTranscriber = makeTranscriber(
            locale: locale,
            speaker: .them,
            vadManager: vadManager,
            onPartial: { text in
                Task { @MainActor in store.volatileThemText = text }
            },
            onFinal: { [weak self] text in
                Task { @MainActor in
                    store.volatileThemText = ""
                    let speaker: Speaker
                    if let dm = self?.diarizationManager {
                        // Estimate segment time: each onFinal is ~3-5s of speech
                        let endTime = sysAudioTime.value
                        let startTime = max(0, endTime - 5.0)
                        speaker = await dm.dominantSpeaker(from: startTime, to: endTime)
                    } else {
                        speaker = .them
                    }
                    store.append(Utterance(text: text, speaker: speaker))
                }
            }
        ) else {
            lastError = "Failed to create the system-audio transcriber. Try restarting."
            return
        }

        sysTask = Task.detached {
            await sysTranscriber.run(stream: sysStream)
        }
    }

    private func makeTranscriber(
        locale: Locale,
        speaker: Speaker,
        vadManager: VadManager,
        onPartial: @escaping @Sendable (String) -> Void,
        onFinal: @escaping @Sendable (String) -> Void
    ) -> StreamingTranscriber? {
        let backend = speaker == .you ? micBackend : systemBackend
        guard let backend else {
            diagLog("[ENGINE] makeTranscriber called without initialized backend for \(speaker.storageKey)")
            return nil
        }
        return StreamingTranscriber(
            backend: backend,
            locale: locale,
            vadManager: vadManager,
            speaker: speaker,
            flushInterval: settings.transcriptionModel.flushIntervalSamples,
            onPartial: onPartial,
            onFinal: onFinal
        )
    }

    private func resolvedMicDeviceID(for inputDeviceID: AudioDeviceID) -> AudioDeviceID? {
        if inputDeviceID > 0 {
            let availableDeviceIDs = Set(MicCapture.availableInputDevices().map(\.id))
            return availableDeviceIDs.contains(inputDeviceID) ? inputDeviceID : nil
        }

        return MicCapture.defaultInputDeviceID()
    }

    private func unavailableMicMessage(for inputDeviceID: AudioDeviceID) -> String {
        if inputDeviceID > 0 {
            return "The selected microphone is no longer available."
        }

        return "No default microphone is currently available."
    }

    private static func modelNeedsDownload(_ model: TranscriptionModel) -> Bool {
        // AssemblyAI is a cloud backend — it never needs a model download.
        // Its readiness depends on having an API key, which is checked at prepare() time.
        if model == .assemblyAI { return false }
        let backend = model.makeBackend()
        if case .needsDownload = backend.checkStatus() {
            return true
        }
        return false
    }

    /// Wrap an audio stream to forward each buffer to a synchronous tap before yielding it downstream.
    private nonisolated static func tappedStream(
        _ stream: AsyncStream<AVAudioPCMBuffer>,
        tap: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) -> AsyncStream<AVAudioPCMBuffer> {
        struct Box: @unchecked Sendable { let stream: AsyncStream<AVAudioPCMBuffer> }
        let box = Box(stream: stream)
        let (output, continuation) = AsyncStream<AVAudioPCMBuffer>.makeStream()
        Task {
            for await buffer in box.stream {
                tap(buffer)
                nonisolated(unsafe) let b = buffer
                continuation.yield(b)
            }
            continuation.finish()
        }
        return output
    }

    private func localeMismatchMessage(
        for locale: Locale,
        transcriptionModel: TranscriptionModel
    ) -> String? {
        guard transcriptionModel == .parakeetV2,
              let languageCode = normalizedLanguageCode(for: locale),
              languageCode != "en"
        else {
            return nil
        }

        let localeIdentifier = locale.identifier.replacingOccurrences(of: "_", with: "-")
        return "Parakeet TDT v2 is English-only. Switch to Parakeet TDT v3 or Qwen3 ASR for \(localeIdentifier)."
    }

    private func normalizedLanguageCode(for locale: Locale) -> String? {
        let identifier = locale.identifier.replacingOccurrences(of: "_", with: "-")
        return identifier.split(separator: "-").first.map { String($0).lowercased() }
    }

    private func clearSystemAudioErrorIfPresent() {
        guard let lastError else { return }
        if lastError.localizedCaseInsensitiveContains("system audio") ||
            lastError.localizedCaseInsensitiveContains("audio output device") {
            self.lastError = nil
        }
    }
}
