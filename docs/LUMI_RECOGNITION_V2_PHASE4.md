# Lumi Recognition V2 — Phase 4 on-device calibration and offline benchmark

> Status: developer measurement tooling. V1 remains the only production decision. V2 is shadow-only. No score, margin, quality or continuity threshold has been approved for production. No physical-iPad data was collected as part of this implementation.

## 1. What changed and what did not

Phase 3's opt-in JSONL record contained exact numeric scores, quality, continuity, V1/V2 decision types and correctness booleans. It did **not** contain experiment-local identity tokens, per-observation candidate identity tokens, stable scenario identifiers, or device/build/model session metadata. Therefore an exported file could not reconstruct candidate votes, make a privacy-safe confusion table, or verify the three-unknown-participant protocol. Phase 4 schema version 2 adds these fields only to the Debug-Live validation export. Routine OSLog remains coarse and identity-free. Neither this export nor the Python analysis is connected to the production identity port, UI, greeting, voice or session coordinator.

`RecognitionValidationTrial` maps arbitrary experiment tokens to test-gallery `MemberID` values **in memory**. The exported `ValidationSession` and decision rows contain only tokens, never the map or member IDs. A new `eventID` identifies every recognition decision within a trial batch. The recorder stops appending after the declared number of events for that launch. Its cap only affects validation recording, not recognition.

## 2. Privacy and identity tokens

Assign `P01`–`P999` to enrolled volunteers by a random or arbitrary experiment plan. Assign `U01`–`U999` to distinct unenrolled volunteers; `UNKNOWN` is allowed when individual unknown-person count is unavailable. Tokens are **not** hashes, suffixes, or encodings of a name, email, phone number or database ID. Keep the same token for a volunteer across the exported experiment; never reuse it for another volunteer. `OTHER_GALLERY` means a prediction for an enrolled identity missing from the launch token map; such rows remain in observed V1/V2 reports but are excluded from offline threshold sweep because token equality is not reconstructable. A complete test gallery map is therefore important.

The launch environment contains temporary test `MemberID` values solely to build the in-process token map. Xcode scheme settings and developer machines holding that environment should be treated as sensitive; remove them after the trial. Use consented test profiles rather than real member profiles. Session and trial IDs accept only numeric/hyphen suffixes (`session-001`, `run-001`), so names cannot be entered there. `LUMI_VALIDATION_NOTES_CODE` accepts only `baseline`, `thermal-warm`, `after-enrollment`, `camera-restart`, `gallery-change` or `lighting-controlled`; free-text names are rejected. The JSONL writes no face images, crops, embeddings, names, member IDs, email, phone or audio. It does contain exact recognition-derived scores and should be access-controlled, exported only for analysis, and deleted after retention agreed with participants. The app's validation directory is excluded from backup. The Python tool reads and writes only local files and uses no cloud service.

## 3. Validation session and scenario taxonomy

Every app launch is one `ValidationSession`: `sessionID`, launch time, iPad model and hardware model code, iPadOS, app version/build, SFace model identifier, expected gallery **sample** count, planned number of decisions, optional notes code and the V2/quality/continuity configuration snapshot. Each row additionally records the actual gallery sample count when available. Sample count means stored face embeddings, not number of people. Use a fresh `sessionID` for every launch and a fresh `trialID` for every homogeneous participant/scenario batch. A single batch can contain multiple recognition decisions, each with its own `eventID`.

Supported stable scenarios: `FRONT_NORMAL`, `SLIGHT_LEFT`, `SLIGHT_RIGHT`, `NEAR`, `FAR`, `BRIGHT`, `DIM`, `ENTERING`, `STATIONARY`, `LEAVING`, `UNKNOWN_PERSON`, `PERSON_HANDOFF`. `UNKNOWN_PERSON` requires unknown ground truth. Pose, distance and lighting labels are operator-assigned conditions; the camera does not prove that a particular degree, distance or lux level was achieved. Record the actual setup in a separate non-personal lab notebook if needed.

For handoff, choose the person physically in the recognition view as ground truth. Example: set the batch truth to `P02`, let P01 trigger arrival, then have P01 leave and P02 occupy the camera view before the three recognition captures. Repeat with `P02 → P03` and `P03 → P01` in separate batches. Avoid a frame with two people when claiming one person's ground truth; label that separately in an extended protocol. The current app does not prove arrival-to-recognition track continuity.

## 4. Controlled real-iPad workflow

1. Obtain participant consent. Enroll at least five test volunteers in a dedicated test gallery. Give each an arbitrary P token. Keep unknown volunteers unenrolled and assign U tokens. Verify the gallery sample count in Debug diagnostics. Use one stable token plan across all sessions.
2. Build and install the **Live** physical-device composition only: scheme `LumiApp-Live`, configuration `Debug-Live`, bundle `com.curves.lumi.live`. Follow the repository's physical-device build command in `AGENTS.md`. Before installation, inspect the built app's `CFBundleIdentifier` and require `com.curves.lumi.live`; install and launch that bundle. The plain `LumiApp`/`Debug` scheme uses mocks and is unsuitable for this benchmark.
3. Set the following Xcode launch environment for one homogeneous batch. Replace the test member IDs with the actual **test** `MemberID` values. Keep all enrolled test identities in `LUMI_VALIDATION_IDENTITY_MAP` so predictions can be tokenized. The map is **not exported**.

   ```text
   LUMI_VALIDATION_ENABLED=1
   LUMI_VALIDATION_SESSION_ID=session-001
   LUMI_VALIDATION_TRIAL_ID=run-001
   LUMI_VALIDATION_SCENARIO=FRONT_NORMAL
   LUMI_VALIDATION_GROUND_TRUTH_TOKEN=P01
   LUMI_VALIDATION_IDENTITY_MAP=P01=test-member-a,P02=test-member-b,P03=test-member-c,P04=test-member-d,P05=test-member-e
   LUMI_VALIDATION_EXPECTED_GALLERY_SAMPLES=15
   LUMI_VALIDATION_PLANNED_EVENTS=10
   LUMI_VALIDATION_NOTES_CODE=baseline
   ```

4. Before bringing anyone into view, verify the `recognition-v2-validation` OSLog `validation-armed` line: session, trial, scenario, truth token and planned count. Check these against the lab sheet. An invalid or incomplete environment disables the recorder; it does not change V1. Keep every person except the labeled participant out of the camera view during ordinary trials.
5. Have the person enter for one recognition decision, then leave the camera long enough to rearm the existing presence loop (at least the current three-second absence), and repeat until the planned count is reached. The recorder ignores later decisions in that launch. Relaunch with a new session/trial/label for the next homogeneous batch. Do not change the person or condition midway through a batch.
6. Retrieve `Application Support/RecognitionValidation/trials.jsonl` from the Debug-Live app container using Xcode device-container tools. Keep an original read-only copy, inspect that session/trial counts match `plannedEvents`, and run the offline tool. Do not export the Xcode scheme's identity map with the dataset. Delete device and working copies under the agreed retention rule.

This is a developer workflow, not a production UI. Multiple events per batch avoid one app relaunch per decision; explicit arming and an event cap reduce accidental carryover labels. `eventID` is the unique decision key; `trialID` is a batch label.

## 5. Recommended minimum pilot dataset

| Ground truth | Scenario | Decisions |
| --- | --- | ---: |
| Each of at least five enrolled participants | `FRONT_NORMAL` | 10 each |
| Each enrolled participant | `SLIGHT_LEFT`, `SLIGHT_RIGHT`, `NEAR`, `FAR`, `BRIGHT`, `DIM` | 5 per scenario |
| Each of at least three unknown participants | Relevant front/pose/distance/light conditions | At least 20 each |
| Known-person handoff | P01→P02, P02→P03, P03→P01 and repeats | At least 20 sequences |

That is 40 enrolled decisions per person (about 200), at least 60 unknown decisions and at least 20 handoffs: **about 280+ controlled decisions**. This is a pilot target, not a statistical guarantee or production requirement. Split participants and sessions into exploratory and held-out evaluation groups before choosing any operating point. Record gallery sizes actually tested; 5, 10, 25, 50 and 100 are useful future sizes only when a safe, consented gallery exists. Do not fabricate member identities or embeddings to hit a size target.

## 6. Canonical export schema

Schema 2 JSONL has one decision per line. It includes ISO-8601 timestamp, `eventID`, nested `session`, `trialID`, `scenario`, `groundTruthType`, `groundTruthToken`, V1/V2 decisions and predicted P tokens, correctness booleans, disagreement, exact representative scores, observation-indexed Top1/Top2 tokens and scores, Top1 truth match, quality components, continuity/break, stage durations, total decision latency and actual gallery sample count. A `null` metric means unavailable; it is not zero. The strongest observation supplies the representative score fields, while all observations are exported for local sweep reconstruction. The session configuration is captured in every row so a standalone export can be interpreted without an app image or original face image.

Schema 1 files from Phase 3 lack the identity evidence needed for Phase 4. The analyzer rejects them with a version error rather than guessing missing tokens. JSONL is canonical; CSV files are generated summaries, not substitute raw datasets.

## 7. Run the local analysis

```sh
python3 Tools/recognition_calibration/analyze_recognition.py \
  /path/to/trials.jsonl \
  --output-dir /path/to/calibration-output

python3 -m unittest discover \
  -s Tools/recognition_calibration/tests -t . -v
```

The input may be one or more JSONL files or directories of JSONL files. The script uses Python's standard library only, never uploads data, and rejects malformed rows, duplicate event IDs, non-token identifiers, forbidden personal-data keys, impossible score/decision combinations and unsupported schema versions. It writes:

- `recognition_calibration_summary.json` — full distributions, quality/continuity buckets, scenario and token-only confusion counts/rates, V1/V2 comparison, latency, score-only detection curve, sweep, operating points, warnings and adequacy assessment.
- `recognition_calibration_summary.csv` — overall V1 and V2 metrics.
- `wrong_known_cases.csv` — **every wrong Known policy-event**, with session, trial, scenario, truth/predicted tokens, scores, quality, continuity, both decisions and latency.
- `scenario_summary.csv` — per-scenario results.
- `threshold_sweep.csv` — evaluated score/margin/quality/continuity combinations.
- `LUMI_RECOGNITION_CALIBRATION_REPORT.md` — human-readable 17-section report.

## 8. Metric definitions and interpretation

- **Correct Known / Wrong Known:** decision is Known and predicted token matches / does not match the manually labeled truth. An unknown person called by any P token is Wrong Known. Wrong Known is the closest measured proxy for a wrong personalized greeting; it does **not** prove speech was actually played.
- **Wrong Known rate:** Wrong Known divided by all labeled recognition decisions. **Correct personalized greeting rate:** correct Known divided by enrolled-person decisions. **Unknown-person false accept rate:** unknown-person decisions with Known divided by unknown-person decisions. **Missed personalization rate:** enrolled decisions that are not correct Known divided by enrolled decisions; this includes wrong Known, Unknown and Ambiguous and must be read beside Wrong Known. Unknown/Ambiguous rates use all decisions.
- **Genuine Top1:** enrolled ground truth matches an observation's Top1 token. **Impostor Top1:** enrolled ground truth differs from Top1. **Different-person candidate score:** any non-truth Top1 or Top2 from an enrolled trial. **Unknown-person Top1:** ground truth is U/UNKNOWN; every Top1 is a non-genuine candidate. These are observed candidate distributions, **not** all possible person-to-person gallery scores; only Top1/Top2 were exported. Observations from one person/session are correlated. Each group's Top1, Top2, margin, quality and continuity has count, mean, median, population standard deviation, min/max and P05/P25/P50/P75/P95; the additional different-person candidate score has the same statistics.
- **Quality / continuity buckets:** unavailable, `[0,.25)`, `[.25,.50)`, `[.50,.75)`, `[.75,1]`. Report V2 outcomes and score distributions per bucket. A separate exploratory high-versus-low Top1-correctness comparison is labeled supported, no observed signal, inverse, inconclusive or insufficient data. It is correlation, not proof of causality. Inspect `PERSON_HANDOFF` separately.
- **Latency:** P50/P90/P95/max for measured stage totals and decision latency, plus grouping by actual gallery sample count for gallery, matching and total latency. `timeToStableIdentity` means first selected face **within recognition** to V1 Known; it does not include initial presence, camera startup, greeting or first audio. Missing stage values are excluded, not treated as zero.
- **Score-only detection curve:** when at least 30 genuine and 30 negative candidate scores exist, the tool reports candidate-level true accept, false accept and false reject across observed score cutoffs. This binary curve is **not** the three-state V2 operating result and does not collapse Ambiguous into Unknown.

## 9. Threshold sweep and safety objective

The tool evaluates a bounded grid: baseline and observed quantiles for Top1 and margin, five quality gates and four continuity gates (at most about 1,120 combinations). For each row it replays a documented **offline sweep policy** using the exported three observations, score/margin checks, quality/continuity gates, continuity break and two consistent votes. It is not a byte-for-byte replay of V1 or Phase 3 V2. Rows with `OTHER_GALLERY` candidates are excluded and counted. A missing measured quality/continuity value becomes Ambiguous whenever its sweep gate is positive; a weak candidate score becomes Unknown.

The objective weights Wrong Known far above abstention. The output shows exploratory `CONSERVATIVE`, `BALANCED` and `AGGRESSIVE` points with Correct Known, Wrong Known, Ambiguous and Unknown counts/rates. Small samples can show zero observed Wrong Known by chance. The report always states **CALIBRATION RESULT IS NOT A PRODUCTION APPROVAL**. Do not copy any result into V1 or V2 production configuration. A held-out participant/session evaluation, uncertainty analysis, privacy review and explicit product acceptance would be required first.

The model adequacy classifier requires at least 30 genuine and 30 negative observations and five known tokens. `CLEARLY SEPARABLE` requires genuine P05 above negative P95; otherwise a score-only best balanced error below 15% is `PARTIALLY OVERLAPPING`, and larger overlap is `POORLY SEPARABLE`. Otherwise it says `INSUFFICIENT DATA`. These are transparent pilot heuristics, not model certification. The Jev readiness answer is respectively `NO NEED`, `POTENTIALLY USEFUL`, `UNLIKELY TO HELP`, or `INSUFFICIENT DATA`; no Jev code is integrated.

## 10. Limits and next decision

The dataset has no raw images, so crop/orientation failures cannot be replayed visually. Face quality does not yet include blur, brightness or occlusion. Spatial continuity covers only the three recognition captures, not arrival-to-recognition identity. A short controlled dataset cannot establish a store-wide rare wrong-greeting rate. The recorder is developer opt-in and asynchronous; a process exit can omit a final shadow row. It does not measure audible speech latency. Review all Wrong Known rows and handoffs first, then decide what additional enrollment/model/crop evidence to collect in Phase 5. Keep V1 authoritative until separate approval for a tested production change.

## 11. Implementation verification

On 2026-10-26, the focused validation Swift tests passed, the Debug App composition Simulator suite passed **33/33**, and the standard-library Python analyzer tests passed **13/13**. An offline CLI smoke run generated all six requested report artifacts from synthetic test data. The unsigned generic iOS Simulator build reported **BUILD SUCCEEDED**.

The final App suite printed **33/33 passed**, then Xcode stalled during post-test diagnostic collection; that `xcodebuild` process was stopped after the test result was recorded. An earlier run of the same suite completed with `TEST SUCCEEDED`. This collection issue did not produce a test failure.

The complete `swift test` command passed **1,002 Swift Testing cases** (130 Presentation, 597 Infrastructure, 99 Domain and 176 Application). It still exits nonzero solely on the same three pre-existing UI snapshot pixel differences documented in Phases 2–3: `audio-accessibility` 233, `events` 259 and `primitives-themes` 298. `base-states` passes. No snapshot baseline was modified. No real-iPad trials or empirical recognition performance measurements were performed during implementation.

## 12. Phase 5 data handoff

Provide the canonical `trials.jsonl` export from the consented real-iPad study and the six generated analysis files. Also provide a short non-personal protocol note: iPad hardware model, gallery sample sizes actually used, dates, number of P and U participants, how distance/lighting/pose were controlled, enrollment procedure, any interrupted batches and which whole participants/sessions were reserved as a holdout. Do **not** include the launch identity map, names, photos, embeddings, raw audio or a P/U-to-human key. Review `wrong_known_cases.csv` first and indicate whether each row's manual ground-truth label was independently checked. Transfer and retain the exact-score dataset under the agreed consent and privacy process.
