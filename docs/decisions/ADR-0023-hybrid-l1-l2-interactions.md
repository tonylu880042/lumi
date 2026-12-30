# ADR-0023 — Hybrid L1 Quick Actions & L2 Cost-Capped Turn-Based Q&A

> Date: 2026-12-30
> Status: Accepted by owner
> Related: ADR-0019, ADR-0021

## Context

Under `.enrollmentOnly`, returning members receive $0 one-way local `Leda`
greetings and never open a Gemini Live WebSocket. The owner wants to restore
lightweight, friendly interactivity without risking runaway LLM verbosity or
compounding Live API audio billing.

## Decision

Adopt a four-tier interaction architecture where routine interactions stay $0
local and free-form Q&A uses a hard-capped turn-based pipeline:

1. **L0 — Local Pre-recorded Greetings ($0)**: Existing `enrollmentOnly` path
   with `PersonalizedGreetingVoiceCache`.
2. **L1 — Quick-Action Capsules ($0)**: Visible only during active recognized
   or visitor interactions (`.known` / `.unknown`), never while idle:
   - `本週來幾次` — local weekly observed encounter count response (no LLM).
   - `叫教練` — local chime + banner notification via `CalendarAutomationModel`.
   - `問 Lumi` — opens the L2 turn-based panel.
3. **L2 — Turn-Based Q&A (`POST /api/gemini/turn`)**:
   - **Input**: On-device `zh-TW` `SFSpeechRecognizer` (`requiresOnDeviceRecognition = true`);
     no raw audio is uploaded to the cloud.
   - **Model**: `gemini-3.5-flash-lite` via the Interactions API with
     `thinking_level: "minimal"`, `max_output_tokens: 80`, and JSON structured
     output `{ "intent", "reply_text" }`.
   - **Hard caps**: Maximum **2 turns per visit**, reply hard-truncated to
     **<= 45 characters** on both Broker and client, and per-device daily turn
     cap on Broker (`LUMI_DAILY_TURN_LIMIT`, default `200`). When the cap is
     reached, Broker returns `429 daily_budget_reached` and the app degrades
     gracefully to L0/L1.
   - **TTS savings**: Structured intents (`weekly_count`, `call_coach`,
     `measurement_week`, `privacy_policy`, `goodbye`) map to $0 local copy/audio.
     Only `general_reply` may optionally invoke `/api/gemini/tts`
     (`gemini-3.8-flash-lite-tts`).
   - **Privacy boundary**: Request accepts only `utterance` (<= 120 chars),
     `isReturningMember`, optional validated `spokenLabel` (<= 32 chars),
     optional `weeklyCount` (1–7), optional `isMeasurementWeek`, and optional
     `priorSummary` (<= 60 chars). Never send `MemberID`, `realName`,
     `memberNumber`, `birthday`, `coachNotes`, raw audio, or photos.
4. **L3 — Full-Duplex Gemini Live**: Reserved for new-visitor enrollment only.

## Validation

- Unit tests on Broker handler & route, Domain `QuickInteractionPolicy`,
  Infrastructure `VercelGeminiTurnClient`, and Presentation
  `QuickInteractionModel`.
- On-device validation required for `SFSpeechRecognizer` offline `zh-TW` model
  availability and audio-session handoff on store iPads.
