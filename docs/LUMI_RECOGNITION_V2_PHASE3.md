# Lumi Recognition V2 — Phase 3 evidence and measurement

> Status: implemented and verified. V1 remains authoritative; every new quality and continuity decision is shadow-only. Initial quality and continuity heuristics are unvalidated.

## 1. Pre-implementation repository findings

These findings were recorded before selecting the Phase 3 implementation:

- `VisionFaceDetector.NativeVisionFaceObservationProvider.detect` performs one `VNDetectFaceRectanglesRequest` per frame and copies the `VNFaceObservation` rectangle, confidence, optional yaw and optional roll into neutral `DetectedFace` values. It does not request landmarks. `VNFaceObservation` itself is actor-local and is not retained or reusable after the provider returns. YuNet already supplies five alignment landmarks through a separate, existing pass; Phase 3 needs no new Vision request.
- `SFaceFrameEmbeddingPipeline.embedding` selects the single Vision face before YuNet pairing, alignment crop and SFace inference. At that point the selected face has a normalized lower-left box, detection confidence and optional pose; the same `CameraFrame` has upright, nonmirrored BGRA bytes and pixel width/height. `SFaceAlignmentCropper` creates the 112×112 crop from the original frame. No quality metadata currently leaves the pipeline with its embedding.
- The rectangle contract rejects out-of-bounds boxes, but a box touching the image edge can still indicate a clipped face. Face size in pixels and edge clearance are computable from existing scalar metadata. Blur and brightness would require pixel sampling; no existing cheap blur or exposure metric is available. Pose is optional, and Vision's face-rectangle request may leave it unavailable. No field indicates occlusion or the true fraction of face clipped by the image boundary.
- `PilotIdentityRecognitionAdapter.recognizeCurrentVisitor` calls `captureReturnVisit` three times for fresh frames, converts each return into `RecognitionObservation` and retains no frame geometry or capture time. Phase 2's per-event timing trace is already scoped around each capture. This is the narrow point for attaching shadow-only per-observation metadata without a second embedding pass.
- `CoreMLIdentityCalibrationService.captureReturnVisit` awaits a new embedding, then calls `store.sFaceSamples()` and scans the gallery through `BruteForceCosineFaceMatcher` for each successful frame. `SQLiteFaceEmbeddingStore.sFaceSamples` executes a query, copies BLOB bytes into records and decodes every SFace sample on every call. Thus three usable observations cause three gallery reads and three full decodes. Phase 2 measures the combined store call as gallery loading but not separate query/decode counts or durations.
- `PilotVisitorPresenceMonitor.waitForVisitor` receives only a Boolean from `captureUsableFace`; the service obtains that Boolean by running Vision, YuNet, alignment and SFace embedding. The monitor returns no face box or timestamp to the App. It stops its camera lease before recognition starts, and the App may orient between arrival and recognition. A reliable arrival-to-recognition spatial handoff cannot be inferred from this Boolean or assumed to share camera coordinates. Arrival currently does no gallery read or matching.

## 2. Executive summary

Phase 3 supplies V2 with quality and same-person continuity evidence from the **existing** Vision face selection. It keeps V1's three fresh embeddings, matching policy, thresholds and public known/unknown result authoritative. Quality and continuity are evaluated in the detached shadow task after V1 decides. Debug-Live also receives per-stage timing and a sequence-local gallery reuse path; there is no new model, Vision request, remote call or production-facing UI. On-device score distributions and latency remain unmeasured until controlled trials.

## 3. Face quality architecture and implemented signals

`FaceQualityInput`, `FaceQualityEvidence` and `FaceQualityPolicy` live in Domain with neutral normalized geometry and numeric frame dimensions. `SFaceFrameEmbeddingPipeline` copies the selected Vision box, confidence and optional yaw/roll into a task-local capture context; the original embedding return is unchanged. After V1 returns, the shadow task evaluates the captured inputs and attaches one `RecognitionObservationEvidence` to each V1 observation. V2's event-level quality is the **minimum measured frame score**, so a very poor frame is not hidden by better frames. A missing face or unavailable signal stays unavailable; it is never filled with a guessed value.

The deterministic score is the minimum of these normalized components: face-side pixel size, detection confidence, image-edge clearance, and pose when Vision supplies yaw or roll. The Domain model also reports relative face size, edge safety and machine-readable reasons. Edge contact is treated as potentially clipped. The score measures embedding suitability, not a person's attributes or appearance.

No new Vision landmarks, blur/sharpness request, exposure estimate, brightness sampling, occlusion model or second ML inference is introduced. Those signals are either unavailable or would require additional pixel work and on-device validation. Vision's optional pose remains optional; missing pose contributes no penalty and is visible as unavailable. Quality is not a substitute for identity score, candidate margin or multi-frame consistency.

## 4. UNVALIDATED INITIAL QUALITY HEURISTICS

`FaceQualityConfiguration.unvalidatedInitial` contains all current quality thresholds: 32-pixel minimum and 160-pixel target for the shorter face side, detection confidence 0.40 minimum and 0.95 target, 0.03 normalized safe edge inset, and maximum absolute yaw/roll of 0.70/0.65 radians. There are no hidden weighting constants: the lowest component determines the score. Component scores below 0.5 produce reasons. These values are **not calibrated** and do not change V1.

`RecognitionDecisionConfiguration.phase3Shadow` retains the 44B pilot V1 score/margin/observation values for comparison but adds shadow-only quality gates: below 0.25 is `unknown(.lowFaceQuality)`; 0.25 to below 0.65 is `ambiguous(.marginalFaceQuality)`; at least 0.65 proceeds to the remaining V2 gates. Missing quality is `ambiguous(.qualityUnavailable)`. Even excellent quality cannot turn a weak identity score or close Top-1/Top-2 pair into Known. All gates are configurable and require real-device calibration before any production use.

## 5. Same-person continuity architecture

`FaceContinuityPolicy` is pure Domain code. It examines the existing three observation boxes and monotonic offsets, without using member IDs or matching outcomes. For each adjacent pair it computes center displacement relative to face size, face-size ratio, rectangle overlap and elapsed time. It reports normalized spatial and time consistency, an overall minimum score, observation count and an explicit continuity-break flag. Missing boxes, offsets or too few observations yield **unavailable**, not strong continuity.

`FaceContinuityConfiguration.unvalidatedInitial` requires three observations, treats a center shift over 1.5 face widths, area-side ratio over 2.5, or time gap over 3,000 ms as an obvious break, and treats gaps up to 750 ms as preferred. These are **UNVALIDATED INITIAL CONTINUITY HEURISTICS**. In the shadow policy, a break is `ambiguous(.trackMismatch)`, a measured score below 0.50 is `ambiguous(.weakContinuity)`, and unavailable continuity is `ambiguous(.continuityUnavailable)`. A continuous spatial path is evidence of likely same-person capture; it is not a guaranteed biometric track or a basis for a production greeting.

## 6. Arrival-to-recognition continuity finding

Reliable spatial handoff is **not implemented**. `PilotVisitorPresenceMonitor` receives only a Boolean. The shared service discards the arrival face box and timestamp; the presence camera lease ends before the App can orient and then begin the three recognition captures. Camera orientation and time may change, so a later face box cannot be safely compared with an unrecorded arrival box. The new continuity score covers only the recognition sequence. No track identifier or arrival confidence is fabricated. Phase 4 may add a separately specified, timestamped, coordinate-aware handoff once the orientation and multi-person behavior are validated.

## 7. Gallery lifecycle and optimization

Before Phase 3, each successful `captureReturnVisit` queried all SFace gallery rows, copied each embedding BLOB, decoded each vector and ran the cosine scan. Three successful frames therefore caused three reads and three decodes. Phase 2's single `gallery_ms` included both query and decode; it could not show either count separately.

The pilot adapter now creates a `RecognitionGallerySequenceContext` scoped to one three-frame event. `SQLiteFaceEmbeddingStore.sFaceGallerySnapshot(reusing:)` reuses its decoded snapshot only if both the store instance, SQLite local change count and SQLite `PRAGMA data_version` are unchanged. It checks that revision before each frame's match. A local enrollment, deletion or other write, or a write from another SQLite connection, reloads the gallery. A revision change during the read marks the snapshot uncacheable for the next observation. Fake stores without a reliable revision keep loading each time. The snapshot is discarded after the recognition call; there is no global gallery cache. Matching still runs once per usable frame against that frame's fresh embedding.

Deterministic tests show one gallery decode for three unchanged observations while embedding inference still runs three times. Separate tests show local addition and external-connection deletion become visible on the next snapshot request. This is a source-level invocation result, **not an on-device millisecond speedup claim**. The check/read race is bounded by SQLite's normal statement timing; a simultaneous external write after a revision check can still be seen on the next frame, just as a write after a former full query could only be seen later.

## 8. Arrival detection cost

Arrival remains a full Vision → YuNet → alignment → SFace embedding probe and does **not** load or match the gallery. `recognition-v2-presence-cost` now logs a successful arrival's probe count, total probe time, Vision detection count/time and SFace embedding count/time. Continuous polling no longer emits one timing line per frame. The Boolean result, one-face behavior and three-second departure logic are unchanged. Embedding is not conceptually needed to answer only “is a face present,” but replacing it might change which frames count as usable and therefore the arrival trigger. That behavior change is deferred until controlled device profiling and an accepted presence contract.

## 9. Latency telemetry and debug diagnostics

The existing random `trace_id` correlates `recognition-v2-timing` stage lines with the `recognition-v2-shadow` comparison line. The latter now includes frame availability, face detection, crop/alignment, embedding, gallery query/decode/load and load/decode counts, gallery sample count, candidate matching, three-observation collection, quality calculation, continuity calculation, V1 policy, V2 policy and total recognition-call-to-V1-decision time. Missing measurements are `na`, not zero. `stable_ms` is still the first selected Vision face **during recognition** to a V1 Known decision, not initial arrival to greeting or first audible speech. Quality/continuity times occur after the V1 decision and are reported separately.

The comparison line also contains coarse 0.05 score buckets, quality reasons, continuity/spatial/time buckets and break status. It has no member name or ID. This is developer logging; no diagnostics UI was added. Timings need collection on the target iPad under realistic gallery sizes, thermal conditions and camera startup. No device performance result is asserted here.

## 10. Privacy behavior

Routine OSLog records contain fixed categories, random event IDs, counts, durations, reasons and coarse score buckets. They never contain raw images, crops, embeddings, names or MemberIDs. The opt-in validation JSONL mode intentionally writes **exact numeric similarity and evidence values** for later calibration, but still writes no image, embedding or member ID. It writes only whether a Known decision matches the manually supplied ground truth. Its directory is excluded from backup. Validation mode is disabled unless all required Debug-Live launch environment values are present and valid. Treat exported JSONL as sensitive research data; obtain participant consent, restrict access and delete it after analysis.

## 11. Developer-only on-device validation mode

> Phase 4 replaces the launch environment and JSONL schema described below. For new calibration sessions use [the Phase 4 workflow](LUMI_RECOGNITION_V2_PHASE4.md); this section remains as the Phase 3 implementation record.

Use the `LumiApp-Live` scheme and `Debug-Live` configuration on the iPad. Enroll consented test volunteers using distinct test MemberIDs; avoid real member profiles in the trial gallery. Set these Xcode scheme launch environment values for **one labeled trial**:

```text
LUMI_VALIDATION_ENABLED=1
LUMI_VALIDATION_TRIAL_ID=run-001
LUMI_VALIDATION_CONDITION=front
LUMI_VALIDATION_GROUND_TRUTH=known:validation-a
```

Ground truth may be `unknown`, or `known:<test MemberID>`. Supported conditions are `front`, `slightLeft`, `slightRight`, `near`, `far`, `bright`, `dim`, `handoff`. Change the trial ID and values between controlled runs; start a fresh App launch for each setting. Record the condition and actual participant manually **before** the person appears. Suggested matrix: A and B each at front, slight-left/right, near/far, bright/dim; an unenrolled person under the same conditions; then A-leaves/B-enters handoff. Do not infer ground truth from Lumi's prediction. The App creates `Application Support/RecognitionValidation/trials.jsonl`; retrieve it from the Debug-Live app container with Xcode's device-container tools, then remove the local and device copies when analysis is done. No production UI exposes the recorder.

Each JSONL row has `schemaVersion=1`, an ISO-8601 timestamp, trial/condition, known-or-unknown ground-truth type, V1/V2 decisions, disagreement, correctness of any Known decision, exact representative Top-1/Top-2/margin, a per-observation ID-free score/quality array, event quality and continuity, observation count, and stage durations/counts. A `null` correctness field means the policy abstained, not that it identified the wrong person. The raw MemberID supplied through the debug launch environment is used transiently for equality and is **never written**. The trial label must start with `run-` and contain only ASCII letters, digits and hyphens. Phase 4 can group rows by condition and ground truth, then estimate wrong-Known, correct-Known, Unknown/Ambiguous and latency distributions on a held-out dataset. The strongest frame supplies the event score summary; all three score pairs are also exported for calibration.

## 12. Test coverage

Domain tests cover centered/large, small, edge-contact and low-confidence faces, missing optional pose, spatially consistent and handoff sequences, moderate movement, time gaps, insufficient continuity and extreme finite geometry. V2 tests cover strong match with good quality/continuity, poor and marginal quality, spatial break, close candidates despite excellent quality, and weak candidates despite excellent quality. Infrastructure tests cover reuse of the existing Vision face without a second embedding, shadow-only adapter propagation, one decode versus three embeddings, SQLite local/external update invalidation, arrival-cost counts, privacy-safe OSLog and opt-in JSONL without IDs. App composition tests cover strict validation-mode opt-in parsing. Existing Phase 2 and V1 tests remain applicable.

## 13. Remaining limitations and risks

- All quality/continuity gates are unvalidated and **shadow-only**. A frame can be blurred, too dark or occluded while the current cheap geometry signals appear good. Conversely, an acceptable pose may score lower until tuned on real captures.
- Three recognition boxes can follow a bystander without establishing which face triggered arrival. Multi-person tracking, camera movement and track handover remain unresolved.
- Gallery reuse improves decode work only when usable observations share an unchanged gallery. Large galleries still require a cosine scan per embedding; no matcher/model replacement is included.
- Device latency, wrong-personalization rate, false-accept rate and unknown/ambiguous rates still require labeled on-device trials. The 0.70/0.20 V1 pilot gates remain unvalidated.
- An opted-in validation file contains exact recognition-derived scores. The app sandbox and backup exclusion reduce exposure but do not replace consent, controlled export, deletion or local data handling.
- Full `swift test` has three previously documented UI snapshot pixel differences. No snapshot reference was changed.

## 14. Recommended Phase 4 work

Freeze a consented validation protocol and hold-out participant/session split. Collect the condition matrix on the intended iPad, analyze wrong-Known first, and calibrate score, margin, quality and continuity gates without tuning on the evaluation split. Validate front camera orientation, crop parity, brightness/blur proxies and arrival-to-recognition handoff before changing any production trigger. Compare real device stage latency and thermal behavior across gallery sizes; only then decide whether presence can use a cheaper face-only path. Keep V2 shadow-only until accuracy, privacy, latency and rollback acceptance gates are explicitly approved; TypeSafe/Jev remains outside this phase.

## 15. Verification status

Verification on 2026-10-26: focused recognition suites passed; separate SwiftPM test products passed **99 Domain**, **172 Application** and **597 Infrastructure** tests. The App composition Simulator suite passed **33/33** tests. The unsigned generic iOS Simulator `LumiApp` build reported **BUILD SUCCEEDED**.

The complete `swift test` command passed **998 Swift Testing tests** (130 Presentation + 597 Infrastructure + 99 Domain + 172 Application). It still exits nonzero because the same three of four pre-existing UI snapshot XCTest cases fail with exactly the Phase 2 pixel counts: `audio-accessibility` 233, `events` 259 and `primitives-themes` 298; `base-states` passes. No snapshot baseline was updated. This phase does not change UI or user-visible greeting behavior.
