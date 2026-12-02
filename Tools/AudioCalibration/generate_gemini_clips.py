#!/usr/bin/env python3
"""Audition and generate Lumi's pre-recorded voice clips via Gemini 3.8 Flash TTS.

Reads GEMINI_API_KEY from the environment (never logs or persists it), calls the
official Gemini Interactions API (`gemini-3.8-flash-tts`), canonicalizes outputs
to 24 kHz mono PCM16 WAV, and calibrates loudness via `audio_calibration.py`.

Usage:
  1. Audition 4 youthful Taiwanese Mandarin voices:
       GEMINI_API_KEY="..." python3 Tools/AudioCalibration/generate_gemini_clips.py --audition
  2. Generate all 22 unified clips with your chosen voice (e.g. Leda):
       GEMINI_API_KEY="..." python3 Tools/AudioCalibration/generate_gemini_clips.py --voice Leda --force
"""

from __future__ import annotations

import argparse
import base64
import http.client
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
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

GEMINI_INTERACTIONS_URL = "https://generativelanguage.googleapis.com/v1beta/interactions"
DEFAULT_MODEL = "gemini-3.8-flash-tts"
DEFAULT_VOICE = "Leda"
AUDITION_VOICES = ("Leda", "Aoede", "Zephyr", "Kore")
AUDITION_TEXT = "嗨～歡迎回來！這週已經來 3 次囉，達成每週三次目標了，超棒的！"

DEFAULT_STYLE = (
    "natural Taiwanese Mandarin (台灣繁體中文), youthful mid-20s Taiwanese woman, "
    "gentle, warm, sweet, bright smile, lively yet soft, brisk natural pace, "
    "no Beijing accent, no robotic pauses"
)

ALL_CLIPS: list[tuple[str, str]] = [
    # Visitor welcomes (calm / happy / excited)
    ("01-welcome.wav", "哈囉你好！歡迎來到 Curves，很高興見到你喔！"),
    ("02-welcome.wav", "嗨～歡迎來到 Curves！今天也很開心見到你喔！"),
    ("03-welcome.wav", "哈囉～歡迎光臨 Curves！有需要都可以跟我說喔！"),
    # Unknown visitor immediate enrollment invitation (0ms Scheme B)
    ("visitor-enroll-invite.wav", "哈囉你好！我是 Curves 小助手 Lumi，可以幫妳打招呼和提醒重要通知喔！如果妳同意，我會記下三份臉部特徵方便下次認出妳，不存照片。我可以跟妳認識嗎？"),
    # Generic returning fallback (calm / happy / excited)
    ("04-returning.wav", "嗨～歡迎回來，很開心又見到你喔！"),
    ("05-returning.wav", "歡迎回來！今天也很棒喔，一起加油吧！"),
    ("06-returning.wav", "嗨～歡迎回來運動，今天也充滿活力喔！"),
    # Conversational & general goodbyes (brief, no "來跟我聊天", no assumed departure for 07)
    ("07-goodbye.wav", "好喔，那先掰掰囉，祝你今天運動愉快！"),
    ("08-goodbye.wav", "今天辛苦囉，路上小心，下次見！"),
    # Weekly arrival encouragement (1..7 distinct days in Monday–Sunday week)
    ("weekly-arrival-1.wav", "嗨～歡迎回來！這週第 1 次見面，好開心看到你喔！"),
    ("weekly-arrival-2.wav", "嗨～歡迎回來！這週已經來 2 次囉，好認真，繼續加油喔！"),
    ("weekly-arrival-3.wav", "嗨～歡迎回來！這週已經來 3 次囉，達成每週三次目標了，超棒的！"),
    ("weekly-arrival-4.wav", "嗨～歡迎回來！這週已經來 4 次囉，達成三次目標了，超厲害的！"),
    ("weekly-arrival-5.wav", "嗨～歡迎回來！這週已經來 5 次囉，達成三次目標了，超厲害的！"),
    ("weekly-arrival-6.wav", "嗨～歡迎回來！這週已經來 6 次囉，達成三次目標了，超厲害的！"),
    ("weekly-arrival-7.wav", "嗨～歡迎回來！這週已經來 7 次囉，每天都來太強了，繼續保持喔！"),
    # Weekly departure encouragement (same-day revisit >= 30 min after earliest greeting)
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
    style: str,
) -> bytes:
    payload = json.dumps(
        {
            "model": model,
            "input": [
                {
                    "type": "user_input",
                    "content": [
                        {
                            "type": "text",
                            "text": text,
                            "annotations": [
                                {
                                    "type": "speech_metadata",
                                    "style": style,
                                }
                            ],
                        }
                    ],
                }
            ],
            "response_format": {
                "type": "audio",
                "mime_type": "audio/wav",
                "sample_rate": audio_calibration.REQUIRED_SAMPLE_RATE,
            },
            "generation_config": {
                "speech_config": [{"voice": voice}],
            },
        }
    ).encode("utf-8")

    request = urllib.request.Request(
        GEMINI_INTERACTIONS_URL,
        data=payload,
        method="POST",
        headers={
            "x-goog-api-key": api_key,
            "Content-Type": "application/json",
            "Connection": "close",
        },
    )
    body: dict[str, Any] | None = None
    last_error: Exception | None = None
    for attempt in range(1, 5):
        try:
            with urllib.request.urlopen(request, timeout=90) as response:
                body = json.loads(response.read().decode("utf-8"))
                break
        except urllib.error.HTTPError as error:
            detail = error.read().decode("utf-8", errors="replace").strip()
            if error.code in (429, 500, 502, 503, 504) and attempt < 4:
                print(f"  [retry {attempt}/3] HTTP {error.code}, waiting...", file=sys.stderr)
                time.sleep(2 * attempt)
                continue
            raise RuntimeError(
                f"Gemini TTS request failed (HTTP {error.code}): {detail[:400]}"
            ) from error
        except (
            http.client.RemoteDisconnected,
            http.client.HTTPException,
            urllib.error.URLError,
            TimeoutError,
            OSError,
        ) as error:
            last_error = error
            if attempt < 4:
                print(f"  [retry {attempt}/3] {type(error).__name__}: {error}", file=sys.stderr)
                time.sleep(2 * attempt)
                continue
            raise RuntimeError(
                f"Gemini TTS request failed after 4 attempts: {error}"
            ) from error

    if body is None:
        raise RuntimeError(f"Gemini TTS request failed: {last_error}")

    audio_b64: str | None = None
    for step in body.get("steps", []):
        if step.get("type") != "model_output":
            continue
        for block in step.get("content", []):
            if block.get("type") == "audio" and block.get("data"):
                audio_b64 = block["data"]
    if not audio_b64 and isinstance(body.get("output_audio"), dict):
        audio_b64 = body["output_audio"].get("data")

    if not audio_b64:
        raise RuntimeError(
            f"Gemini TTS response did not contain audio data: {json.dumps(body)[:300]}"
        )
    return base64.b64decode(audio_b64)


def _canonicalize_wav(raw_wav: Path, destination: Path) -> None:
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        raise RuntimeError("ffmpeg is required on PATH")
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
            "areverse,silenceremove=start_periods=1:start_silence=0.10:start_threshold=-50dB,areverse",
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


def _rebuild_manifest(originals_dir: Path, manifest_path: Path, voice: str, model: str) -> None:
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
        "version": 1,
        "description": f"Immutable Gemini ({model}, voice={voice}) WAV sources preserved before offline loudness calibration.",
        "files": files,
    }
    manifest_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", default=DEFAULT_MODEL)
    parser.add_argument("--voice", default=DEFAULT_VOICE)
    parser.add_argument("--style", default=DEFAULT_STYLE)
    parser.add_argument(
        "--audition",
        action="store_true",
        help="generate 1 sample line across Leda/Aoede/Zephyr/Kore into /tmp/lumi-gemini-audition",
    )
    parser.add_argument(
        "--force",
        action="store_true",
        help="overwrite existing clips in originals/",
    )
    parser.add_argument(
        "--only",
        nargs="*",
        help="optional subset of filenames to generate",
    )
    args = parser.parse_args(argv)

    api_key = os.environ.get("GEMINI_API_KEY", "").strip()
    if not api_key:
        print(
            "ERROR: GEMINI_API_KEY is not set. Run:\n"
            '  GEMINI_API_KEY="..." python3 Tools/AudioCalibration/generate_gemini_clips.py --audition',
            file=sys.stderr,
        )
        return 2

    if args.audition:
        out_dir = Path("/tmp/lumi-gemini-audition")
        out_dir.mkdir(parents=True, exist_ok=True)
        print(f"Auditioning {len(AUDITION_VOICES)} Gemini voices ({args.model}):")
        with tempfile.TemporaryDirectory(prefix="lumi-gemini-aud-") as tmp_dir:
            tmp = Path(tmp_dir)
            for voice in AUDITION_VOICES:
                print(f"  [gen] {voice} ...")
                raw_bytes = _synthesize_wav(
                    api_key,
                    AUDITION_TEXT,
                    model=args.model,
                    voice=voice,
                    style=args.style,
                )
                raw_path = tmp / f"raw-{voice}.wav"
                raw_path.write_bytes(raw_bytes)
                canon_path = tmp / f"canon-{voice}.wav"
                _canonicalize_wav(raw_path, canon_path)
                final_path = out_dir / f"{voice}.wav"
                audio_calibration._normalize_asset(canon_path, final_path)
        print("\nRun these commands to compare:")
        for voice in AUDITION_VOICES:
            print(f"  afplay /tmp/lumi-gemini-audition/{voice}.wav")
        return 0

    only_set = set(args.only) if args.only else None
    targets = [
        (name, text)
        for name, text in ALL_CLIPS
        if only_set is None or name in only_set
    ]
    if not targets:
        print("ERROR: --only did not match any clip filenames.", file=sys.stderr)
        return 2

    with tempfile.TemporaryDirectory(prefix="lumi-gemini-tts-") as tmp_dir:
        tmp = Path(tmp_dir)
        for filename, text in targets:
            dest = ORIGINALS_DIR / filename
            if dest.exists() and not args.force:
                print(f"[skip] {filename} already exists (use --force to regenerate)")
                continue
            print(f"[gen ] {filename} ({args.voice}) <- {text}")
            raw_bytes = _synthesize_wav(
                api_key,
                text,
                model=args.model,
                voice=args.voice,
                style=args.style,
            )
            raw_path = tmp / f"raw-{filename}"
            raw_path.write_bytes(raw_bytes)
            _canonicalize_wav(raw_path, dest)

    print("[manifest] updating Tools/AudioCalibration/originals/manifest.json ...")
    _rebuild_manifest(ORIGINALS_DIR, MANIFEST_PATH, voice=args.voice, model=args.model)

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
