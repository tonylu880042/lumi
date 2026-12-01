# Lumi Recognition V2 — Phase 2 shadow decision engine

> Status: Debug-Live shadow implementation. Read [the current-state audit](LUMI_RECOGNITION_V2_AUDIT.md) first. V1 remains the only authority for member identity, UI, greeting, voice, session state and visit records. This phase does not install TypeSafe/Jev, replace SFace/YuNet, change enrollment or change V1 thresholds.

## 1. New architecture

```text
AVFoundation → Vision → YuNet → SFace → SQLite gallery → cosine Top-1/Top-2
                                                │
                                three existing fresh observations
                                                │
                 ┌──────────────────────────────┴───────────────────────────┐
                 ▼                                                          ▼
   RecognitionConfidencePolicy (V1)                 RecognitionEvidence (Domain)
                 │                                                          │
                 ▼                                                          ▼
   known/unknown → IdentityRecognitionPort     EvaluateRecognitionShadowUseCase
                 │                               → LocalIdentityDecisionPolicy
                 ▼                               → sanitized OSLog telemetry
       existing session/UI/voice                     (never session/UI/voice)
```

`PilotIdentityRecognitionAdapter` is the narrow sharing point: it already has the three validated `RecognitionObservation` values. It decides V1 exactly as before, maps the same result to `RecognitionResult`, and sends an immutable copy of those observations to a detached shadow task. The shadow task cannot throw into or delay the V1 return. No second frame capture, YuNet/SFace inference, gallery read or cosine scan is performed for V2. The App composition root wires an Application use case and Infrastructure OSLog adapter only in the existing Debug-Live pilot. Mock and non-Debug Live composition remain unchanged.

## 2. Domain model

`Sources/LumiDomain/RecognitionV2.swift` adds `RecognitionEvidence`, `IdentityDecision`, `IdentityDecisionReason`, `IdentityDecisionPolicy`, `LocalIdentityDecisionPolicy` and `RecognitionDecisionConfiguration`. `RecognitionEvidence` reuses the existing `RecognitionObservation` and `RecognitionMatchCandidate`; it does not duplicate candidates or store an event-level Top-1 that could disagree with the frame records. It provides a *diagnostic* representative pair from the strongest Top-1 frame and computes vote consistency for a member. That representative pair is never used in place of all-frame policy evaluation.

`faceQuality`, `detectionConfidence` and `trackContinuity` are optional SDK-free values. The current adapter supplies `nil` because no validated values exist. Evidence construction rejects non-finite or out-of-range optional values and an incorrectly ranked Top-2. No Vision/Core ML/AVFoundation/OpenAI/TypeSafe/Jev type enters Domain. Wall-clock timestamp belongs to the telemetry record, not the pure policy input.

## 3. Identity decision semantics

| V2 result | Meaning | Current local rule |
| --- | --- | --- |
| `known` | Strong, separated and repeatable evidence under the configured *shadow* policy | At least the configured observations and same-member confirmations; no close competitor, strong conflicting member, known track mismatch or failing measured quality. This remains **a comparison result**, not permission to greet. |
| `unknown` | No meaningful candidate, score below the configured known gate, or measured face quality below its configured gate | No identity should be inferred. |
| `ambiguous` | Meaningful evidence exists but safe identification is unresolved | Close Top-2, too few observations/confirmations, strong identity conflict, poor temporal agreement, observed track mismatch, or unavailable quality when a quality gate is explicitly configured. |

One strong frame with too few observations is `ambiguous(.insufficientObservations)`, because it contains meaningful evidence but lacks confirmation. Two strong Amy observations and one strong Lisa observation are `ambiguous(.identityConflict)` even though V1 could accept Amy by its 2-of-3 rule. A low score such as 0.45 is `unknown(.insufficientScore)`. A 0.71/0.67 close pair is `ambiguous(.insufficientMargin)`. Machine-readable reasons are internal diagnostics; no candidate IDs are sent to UI or voice.

## 4. Configuration

`RecognitionDecisionConfiguration` explicitly configures `minimumKnownScore`, `minimumCandidateMargin`, `requiredObservationCount`, `requiredConfirmations`, `minimumTemporalConsistency` and optional `minimumFaceQuality`. Inputs are range-validated. The initial `.legacyPilotShadowBaseline` reads V1 pilot `0.70`, `0.20`, 3 observations and 2 confirmations so disagreements reflect *semantics*, not a silently changed score gate. **These are unvalidated 44B pilot values, not endorsed production thresholds.** The V2 policy and config do not mutate `RecognitionConfidencePolicy.pilot44B` or any production setting.

## 5. Shadow-mode behavior

`EvaluateRecognitionShadowUseCase` in Application owns the V2 policy call, comparison classification and telemetry port. The Infrastructure pilot adapter supplies existing observations and the authoritative V1 result after its own decision; it starts the Application use case in an independent utility task. The comparison result has no path to `AssistantSessionCoordinator`, `SessionSimulationModel`, member lookup, greeting prompts or `OpenAIRealtimeAdapter`. Only V1 crosses `IdentityRecognitionPort`.

The seven `RecognitionDisagreement` values are `V1_KNOWN__V2_KNOWN_SAME`, `V1_KNOWN__V2_KNOWN_DIFFERENT`, `V1_KNOWN__V2_AMBIGUOUS`, `V1_KNOWN__V2_UNKNOWN`, `V1_UNKNOWN__V2_KNOWN`, `V1_UNKNOWN__V2_AMBIGUOUS`, and `V1_UNKNOWN__V2_UNKNOWN`. The different-known case is logged at error level for review; it is **not** proof that either decision is correct without consented ground truth.

## 6. Telemetry and timing

The Application telemetry record contains an evaluation timestamp, V1/V2 types, disagreement code, V2 reason, strongest-frame Top-1/Top-2/margin, observation count, vote consistency, optional quality/detection/track evidence and available timing values. Candidate/member IDs exist only briefly in evidence and decisions for in-process comparison; the telemetry record contains **no member identity field**. Equality or difference is represented by the disagreement code.

`recognition-v2-timing` OSLog messages use a random per-recognition `trace_id` and report successful or failed stage durations for Vision face detection, YuNet candidates, alignment and SFace embedding. The service separately measures gallery load/decode and candidate matching on the same trace. The V1 adapter measures its policy decision and total recognition-call-to-decision duration; Application measures the V2 policy call. The comparison line contains the accumulated per-stage totals over the three existing observations. For a V1 known result, `stable_ms` starts at the first selected Vision face within those recognition observations and ends at the V1 decision. It does **not** cover the earlier arrival monitor or prove the face belonged to the same person. Unknown decisions have no stable-identity duration. A missing measurement is `na`, never zero.

These are diagnostic durations, not a controlled device performance benchmark. Queueing, thermal state, camera startup, voice readiness and first audible output still need separate measurements. OSLog stage timings are active only within a recognition trace, avoiding continuous presence-loop timing spam.

## 7. Privacy behavior

The OSLog adapter emits fixed decision/reason/category fields, a random event trace ID, durations and similarity/quality values **bucketed into 0.05-wide bins**. It never logs names, MemberIDs, raw images, aligned crops, embeddings, exact scores, audio or transcripts. The transient Application record has exact scores solely to compare policies; it is not persisted. Random trace IDs are unrelated to people and are not a tracking identifier. No data is sent to TypeSafe/Jev or any network service by V2. Routine telemetry cannot calculate false-accept or wrong-greeting rates without a separate, consented validation dataset and ground truth.

## 8. Current limitations

- Face quality and detection confidence are unavailable to V2; `nil` does not mean good quality. With `.legacyPilotShadowBaseline`, no quality gate is configured, so a known *shadow* result may still be produced from legacy score/margin/temporal evidence. When a future configuration explicitly requires minimum quality, missing quality yields `ambiguous(.qualityUnavailable)` and a measured failing value yields `unknown(.lowFaceQuality)`.
- Track continuity is unavailable. `nil` is not asserted to be a stable person; an observed `false` produces `ambiguous(.trackMismatch)`. The arrival face and recognition frames remain unbound.
- V2 shares V1's three observations, SFace model, gallery and unvalidated pilot score thresholds. It cannot correct a crop/model/enrollment error or diagnose speaker silence from identity evidence alone.
- The comparison uses the strongest frame only for *diagnostic score fields*; all observations are evaluated for the decision. Exact per-member distributions and raw face data are intentionally absent from logs.
- Shadow evaluation is asynchronous. Its evaluation timestamp can be later than the V1 decision; the trace and measured decision latency identify the underlying recognition event. A process exit or telemetry failure may omit a shadow line but cannot change the V1 result.
- Recognition V2 runs only where the Debug pilot adapter is composed. Non-Debug Live still uses the mock recognition adapter; this phase does not authorize release promotion.

## 9. Face-quality placeholder

`faceQuality: Double?` is a future normalized scalar, deliberately `nil` today. No blur, face-size, pose, brightness or occlusion formula or threshold is invented here. The optional configured gate demonstrates the decision semantics but must not be enabled as a product gate until its metric, calibration data and acceptance target are approved. Real face geometry and capture conditions remain an explicit Phase 3 measurement task.

## 10. Track-continuity placeholder

`trackContinuity: Bool?` records only a future *verified* same-person assessment. It is `nil` with the present camera/presence adapter. No generated ID, appearance vector or arrival-to-recognition linkage is fabricated. If later tracking establishes a mismatch, V2 stays ambiguous; Phase 3 must define track handover, timeout, multiple-person privacy and tests before using continuity for product decisions.

## 11. Inspecting V1/V2 disagreements

On a Debug-Live device, filter macOS Console for subsystem `com.curves.lumi` and category `recognition-v2-shadow`; use the `trace_id` to correlate with category `recognition-v2-timing`. Search `V1_KNOWN__V2_KNOWN_DIFFERENT` first, then V1-known/V2-ambiguous and V1-unknown/V2-known. A line reports decision types and reasons, not names. Compare with a controlled, consented ground-truth trial before calling any disagreement a V1 or V2 error. The existing `identity-recognition` category still reports the V1 closed decision codes.

## 12. Test coverage

New Domain tests cover clear known, close candidates, weak/no candidates, insufficient observations, 2-versus-1 strong identity conflict, measured low quality, unavailable quality under both baseline and configured gate, track mismatch, stricter temporal gate and invalid configuration/evidence. Application tests cover the disagreement matrix, especially different-known identity, and identity-free structured telemetry. Infrastructure tests cover non-blocking reuse of exactly three observations, pipeline stage timing and sanitized OSLog formatting. Existing pilot/pipeline/session tests remain applicable. No snapshot baseline is updated.

## 13. Verification and known pre-existing test failures

On 2026-10-25, `swift test` completed with 972 Swift Testing tests passing. Three of four UI snapshot XCTest cases still fail on pixel differences: `audio-accessibility` (233 pixels), `events` (259) and `primitives-themes` (298); `base-states` passes. The current-state audit documented these same three failing cases before Phase 2. This phase changes no LumiUI code or snapshot reference images, and no baseline was updated. Consequently, the overall `swift test` command exits with failure even though all Swift Testing cases pass.

The focused `AppDebugIdentityCalibrationCompositionTests` Simulator run passed 32 of 32 tests and `xcodebuild` reported `TEST SUCCEEDED`. Xcode spent approximately ten minutes collecting Simulator diagnostics after those tests, then timed out that collection step without changing the successful test result. The unsigned `LumiApp` Simulator build reported `BUILD SUCCEEDED`.

## 14. Next recommended work

Phase 3 should run controlled on-device evaluation with known and unknown volunteers, stable ground truth and privacy approval. Validate real image/crop/channel parity, face size, pose/light, gallery/enrollment quality and score distributions. Calibrate the score/margin/quality/temporal gates against **wrong personalized greeting rate**, then add true anonymous track continuity from arrival through recognition. Use the new disagreements to select difficult cases. Measure first-audible voice separately from identity decision. Only after local V2 is validated should any optional external reasoning path or release promotion be considered.
