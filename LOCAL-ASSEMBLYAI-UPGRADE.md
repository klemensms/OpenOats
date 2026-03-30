# Local AssemblyAI Streaming Upgrade

> Agent reference document. Describes what was done, what changed, what works, what's pending, and lessons learned for the AssemblyAI real-time streaming integration into OpenOats.

**Branch:** `feature/assemblyai-streaming-backend` (6 commits off `main` at v1.34.1 / `ce0eddb`)
**Date:** 2026-03-28 to 2026-03-29
**Status:** Working proof of concept. Needs polish before daily use.

---

## What This Does

Adds AssemblyAI as a cloud transcription backend to OpenOats. When selected in Settings, it:

1. Merges mic + system audio into a single mono stream
2. Pipes continuous audio to AssemblyAI's Universal-Streaming v3 WebSocket API via a Python subprocess bridge
3. Receives real-time diarized transcripts (speaker labels, complete sentences)
4. Writes a growing markdown file to `~/Obsidian/transcripts/` that Claude Code can monitor during meetings
5. On stop: flushes remaining audio, waits for final transcripts, finalizes the markdown file

**Cost:** $0.57/hr (streaming $0.45 + diarization $0.12). Local backends remain free and unchanged.

---

## Architecture

```
MicCapture ──────┐
                 ├→ AudioMixer → bufferToPCM16() → AssemblyAIBackend.writeToBridge()
SystemCapture ───┘                                        │
                                                    [stdin pipe]
                                                          │
                                              assemblyai-ws-bridge.py
                                                    (Python subprocess)
                                                          │
                                                    [WebSocket v3]
                                                          │
                                              AssemblyAI Universal-Streaming
                                                          │
                                                    [Turn events]
                                                          │
                                              [stdout pipe → JSON lines]
                                                          │
                                              AssemblyAIBackend.handleOutputLine()
                                                          │
                                              pendingTranscripts → polling loop
                                                          │
                                    ┌─────────────────────┴──────────────────────┐
                              TranscriptStore                        LiveTranscriptWriter
                              (OpenOats UI)                     (~/Obsidian/transcripts/*.md)
```

**Why a Python bridge?** `URLSessionWebSocketTask` has a confirmed OS-level bug where the WebSocket socket disconnects after 2-3 send operations when a receive handler is pending. Reproduced in a standalone Swift script (not app-specific). The Python `websockets` library works perfectly. The bridge is ~120 lines.

---

## Files Changed (relative to `OpenOats/Sources/OpenOats/`)

### New Files

| File | Purpose |
|------|---------|
| `Transcription/AssemblyAIBackend.swift` | `TranscriptionBackend` conformance. Spawns Python bridge, pipes PCM16 audio via stdin, reads JSON transcript lines from stdout. Contains `SpeakerIdentifier` struct for mic energy-based speaker mapping. |
| `Transcription/AudioMixer.swift` | Merges two `AsyncStream<AVAudioPCMBuffer>` into one. Uses `StreamBox: @unchecked Sendable` pattern for Swift 6.2 concurrency. Thread-safe sample offset tracking via NSLock. |
| `Storage/LiveTranscriptWriter.swift` | Append-mode markdown writer. Creates file with YAML frontmatter, appends `[HH:MM:SS] **Speaker:** text` lines, calls `synchronizeFile()` after each write for live monitoring. Updates frontmatter on finalize. |
| `~/.claude/scripts/assemblyai-ws-bridge.py` | Python WebSocket bridge. Connects to `wss://streaming.assemblyai.com/v3/ws`. Reads PCM16 from stdin, sends to WebSocket, receives Turn events. Groups turns by `turn_order`, accumulates immutable transcripts, emits complete sentences as JSON lines to stdout. On stdin EOF: sends 1s silence, waits 2s for final transcripts, flushes. |

### Modified Files

| File | Changes |
|------|---------|
| `Settings/SettingsTypes.swift` | Added `.assemblyAI` case to `TranscriptionModel` enum with all required properties (`displayName`, `downloadPrompt`, `localeFieldTitle`, `localeHelpText`, `makeBackend(apiKey:)`, `flushIntervalSamples`). Added `apiKey` parameter to `makeBackend()`. |
| `Settings/SettingsStore.swift` | Added `assemblyAIApiKey` property backed by Keychain via `secretStore`. |
| `Transcription/TranscriptionEngine.swift` | Added merged-stream path: when `.assemblyAI` selected, creates `AudioMixer`, pipes merged audio directly to bridge (bypasses `StreamingTranscriber` VAD), polls for transcripts via `@MainActor` task. Added `closeBridgeStdin()` + 5s wait on finalize for flush. Added `parseSpeakerText()` to convert `[Speaker A]` prefixes to `Speaker` enum. Skips `systemBackend` creation for AssemblyAI (single backend). `modelNeedsDownload()` returns false for `.assemblyAI`. |
| `Views/SettingsView.swift` | Added `SecureField` for AssemblyAI API key, visible when `.assemblyAI` model is selected. |

### Test Files

| File | Coverage |
|------|----------|
| `Tests/OpenOatsTests/AssemblyAIBackendTests.swift` | `SpeakerIdentifier` tests: high mic energy → local user, low mic → remote, calibration sticks. Backend `checkStatus` with/without API key. |
| `Tests/OpenOatsTests/AudioMixerTests.swift` | `mixSamples` static method: summing, clipping at ±1.0, different-length arrays. |
| `Tests/OpenOatsTests/LiveTranscriptWriterTests.swift` | File creation with frontmatter, utterance appending with timestamps, finalization with duration/participants. |

---

## How to Build and Run

```bash
cd "/Users/klemensstelk/Repo/3rd party repos/OpenOats"
git checkout feature/assemblyai-streaming-backend

# Build
SKIP_SIGN=1 SKIP_INSTALL=1 bash scripts/build_swift_app.sh

# Launch
xattr -cr dist/OpenOats.app
open dist/OpenOats.app
```

**Prerequisites:**
- Python 3 with `websockets` library (`pip3 install websockets`)
- AssemblyAI API key (stored in 1Password under "AssemblyAI", or enter in OpenOats Settings)
- macOS 15+ with mic + screen recording permissions

**First run:** macOS will prompt for microphone and screen recording permissions. First recording may fail — grant permissions and try again.

---

## What Works

- Full sentences transcribed in real-time with speaker labels
- Live markdown file written to `~/Obsidian/transcripts/YYYY-MM-DD_HH-MM-assemblyai-live.md`
- Speaker diarization (Speaker A, Speaker B etc.) from AssemblyAI
- Stop flush captures final words (tested: "which is london" appears in transcript)
- Audio recording (m4a) continues to work alongside streaming
- All local backends (Parakeet, Whisper, Qwen3) unaffected
- API key persisted in macOS Keychain

---

## Known Issues

### 1. Intermittent Empty Recording on Second Consecutive Session
**Symptom:** First recording after app launch works. Second recording sometimes produces no transcript (audio still records).
**Likely cause:** Race condition in the polling loop or bridge subprocess not cleaning up properly between sessions.
**Severity:** Medium. Workaround: restart app between recordings.
**Fix approach:** Ensure bridge process is fully terminated and stdout reader is cleaned up before starting a new session. Add state reset in `prepare()`.

### 2. Speaker Label Inconsistency
**Symptom:** Speaker sometimes labeled as "Them" (when AssemblyAI returns "UNKNOWN"), sometimes as "Speaker 1" (when labeled "A"). The same person can switch labels mid-recording.
**Likely cause:** AssemblyAI's streaming diarization needs several seconds of audio to assign consistent labels. Early segments get "UNKNOWN".
**Severity:** Low. The transcript is still readable.
**Fix approach:** Buffer initial segments and only start writing to the file after the first speaker label is assigned. Or post-process: replace "Them" with the most common speaker label.

### 3. Occasional Word-by-Word Fragmentation
**Symptom:** Some recordings produce complete sentences, others break into individual words.
**Likely cause:** Inconsistent audio quality from the mixer — when mic and system audio buffers arrive at different rates, the merged stream can have timing artifacts that confuse AssemblyAI's endpointing.
**Severity:** Medium. Inconsistent behavior across recordings.
**Fix approach:** Add a proper ring buffer in AudioMixer that aligns mic and system audio by timestamp before mixing. Current implementation just forwards whichever buffer arrives from either source.

### 4. "Them" for Initial Words
**Symptom:** First 1-2 words of a recording labeled "Them" before switching to "Speaker 1".
**Cause:** AssemblyAI returns `speaker_label: ""` or `"UNKNOWN"` for the first Turn events before diarization kicks in.
**Severity:** Low. Cosmetic.

### 5. Manual Resampling Quality
**Symptom:** Audio sent to AssemblyAI uses nearest-neighbor resampling (48kHz → 16kHz) instead of proper interpolation.
**Cause:** `bufferToPCM16()` in TranscriptionEngine does simple sample-skipping. OpenOats' StreamingTranscriber uses `AVAudioConverter` for proper resampling but we bypass it.
**Severity:** Low-Medium. May affect transcription accuracy.
**Fix approach:** Use `AVAudioConverter` in the merged stream path, or have AudioMixer output at 16kHz using proper resampling.

---

## Lessons Learned

### URLSessionWebSocketTask is Broken
`URLSessionWebSocketTask` disconnects after 2-3 send operations when a receive completion handler is pending. Confirmed in a standalone Swift script — not app-specific. Affects both async and completion-handler APIs, both binary and text frames. The Python `websockets` library works flawlessly. A subprocess bridge is the pragmatic solution.

### AssemblyAI v3 Expects Continuous Audio
The v2 API (`/v2/realtime/ws`, deprecated Jan 2026) used base64 JSON. The v3 API (`wss://streaming.assemblyai.com/v3/ws`) expects raw PCM16 binary frames. Critically, it expects **continuous audio** — if you send speech segments with gaps (as OpenOats' VAD-based StreamingTranscriber does), AssemblyAI treats each segment as a separate turn, producing word-by-word fragments. The fix: bypass VAD and pipe all audio (including silence) directly.

### v3 Immutable Transcriptions
AssemblyAI v3 Turn events have immutable, growing transcripts: `"okay"` → `"okay here's"` → `"okay here's the first sentence"`. Each update replaces the previous — don't append them. Only emit the final version (when `end_of_turn: true` or when `turn_order` changes).

### Speaker Labels in v3
The `speaker_label` field on Turn events can be `"A"`, `"B"`, `"UNKNOWN"`, or empty. It stabilizes after a few seconds of audio. The `speaker_labels=true` query parameter enables diarization ($0.12/hr extra).

### Pricing
- Streaming base: $0.45/hr
- Speaker diarization: +$0.12/hr = $0.57/hr total
- Batch (async) API: $0.39/hr with diarization included
- Free tier: 330 hours (batch only, not streaming)

---

## Future Work

### Short Term (polish for daily use)
- [ ] Fix second-recording-fails bug (session cleanup)
- [ ] Use `AVAudioConverter` for proper 48kHz→16kHz resampling
- [ ] Add meeting title input (currently hardcoded "Meeting")
- [ ] Timestamp-align mic and system audio in AudioMixer (ring buffer)

### Medium Term (features)
- [ ] Claude Code monitoring integration (`/loop` reading the live MD file)
- [ ] Post-meeting: auto-run batch transcription for higher quality version
- [ ] Speaker name mapping (store "Speaker A = John" in settings, apply to future recordings)
- [ ] Per-recording toggle: local vs cloud transcription

### Long Term
- [ ] Replace Python bridge with native Swift WebSocket (revisit when URLSessionWebSocketTask is fixed, or use swift-nio-websocket)
- [ ] Contribute upstream to OpenOats as an optional cloud backend
- [ ] Cost tracking dashboard (cumulative AssemblyAI spend)

---

## API Reference

### AssemblyAI Universal-Streaming v3

- **Endpoint:** `wss://streaming.assemblyai.com/v3/ws`
- **Auth:** `token=<API_KEY>` query parameter
- **Required params:** `sample_rate=16000`, `encoding=pcm_s16le`, `speech_model=universal-streaming-english`
- **Optional params:** `speaker_labels=true`, `inactivity_timeout=300`, `max_speakers=N`
- **Send:** Raw PCM16 binary frames
- **Receive:** JSON Turn events with `type`, `turn_order`, `transcript`, `end_of_turn`, `speaker_label`, `words[]`
- **Terminate:** `{"terminate_session": true}` as text frame
- **Docs:** https://www.assemblyai.com/docs/streaming/endpoints-and-data-zones

### Bridge Protocol (stdin/stdout)

- **stdin:** Raw PCM16 little-endian mono 16kHz bytes (continuous stream). Close to trigger flush + terminate.
- **stdout:** JSON lines, one per event:
  - `{"type": "ready"}` — bridge connected, ready for audio
  - `{"speaker": "A", "text": "hello world"}` — finalized turn transcript
- **stderr:** Diagnostic logging

---

## Spec and Plan Documents

- Design spec: `docs/superpowers/specs/2026-03-28-assemblyai-streaming-backend-design.md`
- Implementation plan: `docs/superpowers/plans/2026-03-28-assemblyai-streaming-backend.md`

Note: These were written before the Python bridge pivot and describe the original URLSessionWebSocketTask approach. The architecture section is still accurate for the audio pipeline; the WebSocket implementation details are outdated.
