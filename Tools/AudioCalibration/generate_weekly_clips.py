#!/usr/bin/env python3
"""Generate pre-recorded Marin weekly-encounter WAV clips via OpenAI TTS.

Reads OPENAI_API_KEY from the environment (never logs or persists it),
synthesizes the 14 weekly arrival/departure encouragement clips in OpenAI's
`marin` voice using `gpt-4o-mini-tts`, canonicalizes them to 24 kHz mono
PCM16 WAV under `Tools/AudioCalibration/originals/`, updates `manifest.json`,
and runs `audio_calibration.normalize` into
`Sources/LumiInfrastructure/Resources/RecordedVoice/`.

Usage:
    OPENAI_API_KEY="sk-..." python3 Tools/AudioCalibration/generate_weekly_clips.py
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from typing import Any

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))

import audio_calibration  # noqa: E402

ORIGINALS_DIR = HERE / "originals"
MANIFEST_PATH = ORIGINALS_DIR / "manifest.json"
ASSETS_DIR = ROOT / "Sources/LumiInfrastructure/Resources/RecordedVoice"

OPENAI_SPEECH_URL = "https://api.openai.com/v1/audio/speech"
DEFAULT_MODEL = "gpt-4o-mini-tts"
DEFAULT_VOICE = "marin"
DEFAULT_SPEED = 1.12
VOICE_INSTRUCTIONS = (
    "Speak natural Taiwan Mandarin (台灣繁體中文) as a cheerful, sweet, youthful woman in her mid-20s. "
    "Gentle, warm, friendly, and lively with a bright smile in her voice — like a young supportive "
    "fitness coach greeting a favorite regular at Curves. "
    "Keep the tone light, sweet, upbeat, and crisp (not slow, not mature or formal, not shouting)."
)

WEEKLY_CLIPS: list[tuple[str, str]] = [
    # Arrival encouragement (1..7 distinct days in Monday–Sunday week)
    ("weekly-arrival-1.wav", "嗨～歡迎回來！這週第 1 次見面，好開心看到你喔！"),
    ("weekly-arrival-2.wav", "嗨～歡迎回來！這週已經來 2 次囉，好認真，繼續加油喔！"),
    ("weekly-arrival-3.wav", "嗨～歡迎回來！這週已經來 3 次囉，達成每週三次目標了，超棒的！"),
    ("weekly-arrival-4.wav", "嗨～歡迎回來！這週已經來 4 次囉，達成三次目標了，超厲害的！"),
    ("weekly-arrival-5.wav", "嗨～歡迎回來！這週已經來 5 次囉，達成三次目標了，超厲害的！"),
    ("weekly-arrival-6.wav", "嗨～歡迎回來！這週已經來 6 次囉，達成三次目標了，超厲害的！"),
    ("weekly-arrival-7.wav", "嗨～歡迎回來！這週已經來 7 次囉，每天都來太強了，繼續保持喔！"),
    # Departure encouragement (same-day revisit >= 30 min after earliest greeting)
    ("weekly-departure-1.wav", "今天辛苦囉！這週已經來 1 次了，有空再回來湊滿三次喔！"),
    ("weekly-departure-2.wav", "今天辛苦囉！這週已經來 2 次了，再來一次就達成三次目標囉！"),
    ("weekly-departure-3.wav", "今天辛苦囉！這週已經來 3 次了，已經達成每週三次目標，超棒的，繼續保持喔！"),
    ("weekly-departure-4.wav", "今天辛苦囉！這週已經來 4 次了，已經達成每週三次目標，超棒的，繼續保持喔！"),
    ("weekly-departure-5.wav", "今天辛苦囉！這週已經來 5 次了，已經達成每週三次目標，超棒的，繼續保持喔！"),
    ("weekly-departure-6.wav", "今天辛苦囉！這週已經來 6 次了，已經達成每週三次目標，超棒的，繼續保持喔！"),
    ("weekly-departure-7.wav", "今天辛苦囉！這週已經來 7 次了，每天都來超強的，繼續保持喔！"),
]


def _synthesize_wav(
    api_key: str,
    text: str,
    *,
    model: str,
    voice: str,
    speed: float,
    instructions: str,
) -> bytes:
    payload = json.dumps(
        {
            "model": model,
            "voice": voice,
            "speed": speed,
            "input": text,
            "response_format": "wav",
            "instructions": instructions,
        }
    ).encode("utf-8")
    request = urllib.request.Request(
        OPENAI_SPEECH_URL,
        data=payload,
        method="POST",
        headers={
            "Authorization": f"Bearer {api_key}",
            "Content-Type": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.read()
    except urllib.error.HTTPError as error:
        detail = error.read().decode("utf-8", errors="replace").strip()
        raise RuntimeError(
            f"OpenAI TTS request failed (HTTP {error.code}): {detail[:300]}"
        ) from error


def _canonicalize_wav(raw_wav: Path, destination: Path) -> None:
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        raise RuntimeError("ffmpeg is required on PATH")
    # Convert to canonical 24 kHz mono pcm_s16le and trim excessive dead silence
    # at start/end while keeping natural breath margin.
    subprocess.run(
        [
            ffmpeg,
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
            "-i",
            str(raw_wav),
            "-af",
            "silenceremove=start_periods=1:start_silence=0.05:start_threshold=-50dB,"
            "areverse,silenceremove=start_periods=1:start_silence=0.12:start_threshold=-50dB,areverse",
            "-ar",
            str(audio_calibration.REQUIRED_SAMPLE_RATE),
            "-ac",
            str(audio_calibration.REQUIRED_CHANNELS),
            "-c:a",
            audio_calibration.REQUIRED_CODEC,
            str(destination),
        ],
        check=True,
    )


def _rebuild_manifest(originals_dir: Path, manifest_path: Path) -> None:
    existing_payload: dict[str, Any] = {}
    if manifest_path.exists():
        existing_payload = json.loads(manifest_path.read_text(encoding="utf-8"))

    files: list[dict[str, Any]] = []
    for wav_path in sorted(originals_dir.glob("*.wav")):
        probe = audio_calibration._probe(wav_path)
        files.append(
            {
                "file": wav_path.name,
                "sha256": audio_calibration.sha256(wav_path),
                "frames": probe["frames"],
                "sample_rate": probe["sample_rate"],
                "channels": probe["channels"],
                "bytes_per_sample": probe["bits_per_sample"] // 8,
            }
        )

    payload = {
        "version": existing_payload.get("version", 1),
        "description": existing_payload.get(
            "description",
            "Immutable Marin WAV sources preserved before offline loudness calibration.",
        ),
        "files": files,
    }
    manifest_path.write_text(
        json.dumps(payload, indent=2) + "\n",
        encoding="utf-8",
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", default=DEFAULT_MODEL)
    parser.add_argument("--voice", default=DEFAULT_VOICE)
    parser.add_argument("--speed", type=float, default=DEFAULT_SPEED)
    parser.add_argument(
        "--force",
        action="store_true",
        help="regenerate clips even if they already exist in originals/",
    )
    parser.add_argument(
        "--only",
        nargs="*",
        help="optional subset of filenames (e.g. weekly-arrival-1.wav) to regenerate",
    )
    args = parser.parse_args(argv)

    api_key = os.environ.get("OPENAI_API_KEY", "").strip()
    if not api_key:
        print(
            "ERROR: OPENAI_API_KEY is not set. Run:\n"
            '  OPENAI_API_KEY="sk-..." python3 Tools/AudioCalibration/generate_weekly_clips.py',
            file=sys.stderr,
        )
        return 2

    only_set = set(args.only) if args.only else None
    targets = [
        (name, text)
        for name, text in WEEKLY_CLIPS
        if only_set is None or name in only_set
    ]
    if not targets:
        print("ERROR: --only did not match any clip filenames.", file=sys.stderr)
        return 2

    with tempfile.TemporaryDirectory(prefix="lumi-tts-") as tmp_dir:
        tmp = Path(tmp_dir)
        for filename, text in targets:
            dest = ORIGINALS_DIR / filename
            if dest.exists() and not args.force:
                print(f"[skip] {filename} already exists (use --force to regenerate)")
                continue
            print(f"[gen ] {filename} <- {text}")
            raw_bytes = _synthesize_wav(
                api_key,
                text,
                model=args.model,
                voice=args.voice,
                speed=args.speed,
                instructions=VOICE_INSTRUCTIONS,
            )
            raw_path = tmp / f"raw-{filename}"
            raw_path.write_bytes(raw_bytes)
            _canonicalize_wav(raw_path, dest)

    print("[manifest] updating Tools/AudioCalibration/originals/manifest.json ...")
    _rebuild_manifest(ORIGINALS_DIR, MANIFEST_PATH)

    print("[normalize] calibrating all clips into RecordedVoice bundle ...")
    report = audio_calibration.normalize(ORIGINALS_DIR, ASSETS_DIR, MANIFEST_PATH)
    print(f"\nDone! Calibrated {len(report['clips'])} clips (passes={report['passes']}):")
    for clip in report["clips"]:
        print(
            f"  {clip['file']:24s}  {clip['duration_seconds']:4.2f}s  "
            f"{clip['integrated_loudness_lufs']:6.2f} LUFS  "
            f"TP {clip['true_peak_dbTP']:5.2f} dBTP"
        )
    return 0 if report["passes"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
