# Recorded voice loudness calibration

## 2026-11-30 Unified Gemini 3.8 Live (`Leda`) + `-13.0 LUFS` `.videoChat` pipeline

All 22 pre-recorded `Leda` clips (`Resources/RecordedVoice/*.wav`, `-13.0 LUFS`
calibrated with 4x oversampled true-peak limiting `<= -1.0 dBTP` — 8 core
welcome/returning/goodbye clips + 7 weekly arrival + 7 weekly departure clips)
and live Gemini 3.8 Live (`models/gemini-3.8-live`, voice `Leda`) 24 kHz PCM16
speech render through the single shared CoreAudio `VoiceProcessingIO` unit
(`VoiceProcessingAudioPipeline`):

- `AVAudioSession` is configured atomically in `.playAndRecord`, mode
  `.videoChat`, options `[.defaultToSpeaker, .allowBluetoothHFP]` for hands-free
  bottom-speaker headroom while preserving hardware acoustic echo cancellation.
- `GeminiLiveAdapter` plays local `Leda` greetings (including weekly arrival and
  departure counts `1..7`) immediately at `0 ms` while establishing the
  ephemeral-token Gemini Live WebSocket session in parallel, suppressing mic
  capture on bus 1 until local playback completes.

## 2026-11-11 Unified VoiceProcessingIO audio pipeline (`RTCAudioDevice`)

Both pre-recorded `marin` clips (`Resources/RecordedVoice/*.wav`, `-18.0 LUFS`
linearly normalized from `-22.2 LUFS`) and live OpenAI Realtime `marin` speech
are now rendered through a single shared CoreAudio `VoiceProcessingIO` unit
(`VoiceProcessingAudioPipeline` + `WebRTCVoiceProcessingAudioDevice` conforming
to WebRTC's `RTCAudioDevice` protocol):

- `OpenAIRealtimeAudioSession` configures `AVAudioSession` atomically once in
  `.playAndRecord`, mode `.voiceChat`, options
  `[.defaultToSpeaker, .allowBluetoothHFP]`, without switching between
  `.videoChat` and `.voiceChat` or restarting the audio unit between greeting,
  conversation, and farewell.
- `AVFoundationRecordedVoicePlayer` decodes the bundled 24 kHz mono PCM16 WAVs,
  resamples to the active `VoiceProcessingIO` output sample rate (`48 kHz`), and
  injects frames directly into the same `VoiceProcessingIO` output bus (bus 0)
  used by `RTCAudioDeviceDelegate.getPlayoutData`.
- `OpenAIRealtimeWebRTCPeerDriver` sets `RemoteAudioPolicy.gain = 1.6`
  (`+4.1 dB`), matching the raw OpenAI `marin` stream (`~-22.1 LUFS`) to the
  `-18.0 LUFS` bundled `RecordedVoice` clips inside the same `VoiceProcessingIO`
  output buffer.
- While a local clip is playing, microphone capture on `VoiceProcessingIO` input
  bus 1 is zeroed and suppressed so local greetings and farewells cannot echo
  into WebRTC input.

## Source preservation and method

The pre-calibration WAVs are preserved in
[`Tools/AudioCalibration/originals/`](../Tools/AudioCalibration/originals/),
with SHA-256 hashes, frame counts, and PCM format metadata in
[`manifest.json`](../Tools/AudioCalibration/originals/manifest.json). The
bundle derivatives are generated only from those immutable sources, so running
the normalizer again cannot compound a previous gain change.

The normalizer uses ffmpeg's measured two-pass `loudnorm` filter, then writes
PCM signed 16-bit little-endian WAV at 24 kHz, mono. It does not add fades or
silence and does not change words, voice, sample rate, or frame count. Every
temporary output is measured and checked before it is copied into the bundle.

## Measurements

| File | Frames | Duration | Before LUFS | Before TP | After LUFS | After TP |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 01-welcome.wav | 108,000 | 4.50 s | -22.04 | -3.34 | -17.99 | -1.51 |
| 02-welcome.wav | 90,000 | 3.75 s | -22.74 | -7.93 | -18.00 | -3.19 |
| 03-welcome.wav | 68,400 | 2.85 s | -21.50 | -7.06 | -18.00 | -3.55 |
| 04-returning.wav | 61,200 | 2.55 s | -21.24 | -8.10 | -18.00 | -4.88 |
| 05-returning.wav | 73,200 | 3.05 s | -21.43 | -7.53 | -18.02 | -4.10 |
| 06-returning.wav | 80,400 | 3.35 s | -22.20 | -5.26 | -18.24 | -1.53 |
| 07-goodbye.wav | 85,200 | 3.55 s | -23.47 | -7.98 | -18.02 | -2.51 |
| 08-goodbye.wav | 66,000 | 2.75 s | -23.09 | -8.19 | -18.00 | -3.14 |

All eight post-encode files pass the target policy, remain PCM16 mono 24 kHz,
and retain their exact source frame counts and durations.

## Reproduction and verification

From the repository root, with ffmpeg and ffprobe available on `PATH`:

```sh
python3 Tools/AudioCalibration/audio_calibration.py audit \
  --assets Sources/LumiInfrastructure/Resources/RecordedVoice \
  --check \
  --json-output /private/tmp/lumi-recorded-loudness-audit-after.json

python3 Tools/AudioCalibration/audio_calibration.py normalize \
  --originals Tools/AudioCalibration/originals \
  --assets Sources/LumiInfrastructure/Resources/RecordedVoice \
  --manifest Tools/AudioCalibration/originals/manifest.json \
  --json-output /private/tmp/lumi-after-audio-leveling.json

python3 Tools/AudioCalibration/test_audio_calibration.py
```

The `normalize` command verifies the source manifest and stages all outputs in
a temporary directory. It copies into the resource bundle only after every
output passes loudness, true-peak, codec, channel, sample-rate, bit-depth, and
frame-count checks.
