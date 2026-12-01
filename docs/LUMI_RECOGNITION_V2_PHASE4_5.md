# Lumi Recognition V2 Phase 4.5 — live camera query smoke test

## Purpose and boundary

This developer-only measurement compares **new live-camera query embeddings**
against the existing SFace enrollment gallery. The application still uses V1
for member identity, greeting, voice, and sessions; V2 remains shadow-only.
No recognition threshold, SFace model, enrollment row, or production UI changes.
The first run is only `FRONT_NORMAL`, four enrolled people, ten separate
encounters each. This is a **development smoke benchmark**, not threshold
approval or a test of unknown visitors.

The earlier Level-1 benchmark randomly assigned P01–P04 in memory and did not
save its participant map. Reassign P01–P04 explicitly for this experiment.
Aggregate enrollment versus live distributions remain comparable, while old
and new *per-person* tokens are not directly comparable.

## What one trial means

The Debug-Live continuous visitor loop observes arrival, then the existing
three-observation `PilotIdentityRecognitionAdapter` executes the real camera →
Vision/YuNet detection → SFace alignment crop/preprocessing → SFace inference →
gallery matcher pipeline. The matcher's existing per-member scan also extracts
the ground-truth member's maximum similarity. It never starts a second
inference. The capture controller accepts the **first ranked usable observation**
from that sequence; the V1/V2 decisions and continuity describe the whole
sequence. Selecting the first usable frame avoids choosing the best of three
after seeing scores. A successful capture disarms the controller. Only the
existing `PilotVisitorPresenceMonitor` confirmation of **three continuous
seconds without a usable face** rearms it. Delayed results from a prior
encounter are rejected by encounter generation. After ten accepted trials,
it stops permanently for that launch; Lumi itself keeps running normally.

This gating creates separate arrival/leave encounters, but they are not
statistically independent people or environments. Do not interpret forty
queries as forty independent participants.

## Privacy

The app exports only `live_queries.jsonl`: experiment token, session/trial,
scenario, Top-1/Top-2 tokens and scores, own-person similarity, nearest
impostor score, quality/continuity, V1/V2 decisions, timing and gallery count.
It writes **no image, crop, embedding, name, member ID, email, or phone**.
The local token map contains member IDs and is deliberately separate from
analysis outputs; the Python helper saves it mode 0600 on the developer Mac.
Keep the copied SQLite gallery and map local, private, and out of commits.
Do not send either with calibration reports. `trials.jsonl` from Phase 4 is
also written when validation is enabled; it remains tokenized.

## First P01 run on the connected iPhone

As of this work, the paired physical device is iPhone 15 Plus UDID
`00008120-000640481152201E`. Its existing live app and four-person gallery
must remain intact. Commands below run from `/Users/tunghunglu/projects/lumi`.

1. Use the existing read-only SQLite copy at
   `/private/tmp/lumi-recognition-smoke-readonly/IdentityCalibration.sqlite`.
   It was verified as four identities with three SFace samples each. If the
   app enrollment has changed, refresh **only the Mac copy**, including WAL
   and SHM, using the commands in
   `Tools/recognition_smoke_benchmark/README.md` before making a new map.

2. Assign tokens locally. Read the four spoken labels displayed by this
   command, then enter four **distinct displayed numbers** in the intended
   P01,P02,P03,P04 order. The chosen P01 person must be the person who stands
   in front of the camera during the first run. The current gallery has two
   records labeled Tony; the tool now displays their local enrollment dates
   to distinguish the records. **Do not use a recognition prediction to decide
   which Tony is ground truth.** If the physical participant cannot confirm
   which enrollment record is theirs, defer that person's trial until the
   mapping can be established from independent enrollment history.

   ```sh
   python3 -m Tools.recognition_smoke_benchmark.live_capture_setup \
     --gallery /private/tmp/lumi-recognition-smoke-readonly/IdentityCalibration.sqlite \
     --output /private/tmp/lumi-live-participants.json
   ```

3. Build and install the physical **Live** app. The build command must use
   `LumiApp-Live`, `Debug-Live`, and team `85867ARTR8`. Resolve the built app
   and verify `CFBundleIdentifier` is exactly `com.curves.lumi.live` **before**
   installing. An in-place install preserves the app data container; do not
   delete the installed app or reset enrollment.

   ```sh
   xcodebuild -project App/LumiApp.xcodeproj \
     -scheme LumiApp-Live -configuration Debug-Live \
     -destination 'platform=iOS,id=00008120-000640481152201E' \
     DEVELOPMENT_TEAM=85867ARTR8 CODE_SIGN_STYLE=Automatic build
   APP_PATH=$(xcodebuild -project App/LumiApp.xcodeproj \
     -scheme LumiApp-Live -configuration Debug-Live \
     -destination 'platform=iOS,id=00008120-000640481152201E' \
     -showBuildSettings | awk '/ TARGET_BUILD_DIR = / {dir=$3} / FULL_PRODUCT_NAME = / {name=$3} END {print dir "/" name}')
   test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Info.plist")" = 'com.curves.lumi.live'
   xcrun devicectl device install app --device 00008120-000640481152201E "$APP_PATH"
   ```

4. Launch P01 × 10 with one command. It sets
   `LUMI_VALIDATION_ENABLED=1`, `LUMI_VALIDATION_SCENARIO=FRONT_NORMAL`,
   `LUMI_VALIDATION_GROUND_TRUTH_TOKEN=P01`,
   `LUMI_VALIDATION_PLANNED_EVENTS=10`,
   `LUMI_LIVE_QUERY_CAPTURE_ENABLED=1`, and
   `LUMI_LIVE_QUERY_TARGET_VALID_QUERIES=10`. The helper also supplies a
   timestamped session/trial ID, exact gallery sample count, and local
   P01–P04 identity map. Private member IDs are passed to the app only via
   `DEVICECTL_CHILD_` environment variables, not shell arguments or reports.

   ```sh
   python3 -m Tools.recognition_smoke_benchmark.run_live_capture \
     --gallery /private/tmp/lumi-recognition-smoke-readonly/IdentityCalibration.sqlite \
     --map /private/tmp/lumi-live-participants.json \
     --token P01 --count 10 \
     --device 00008120-000640481152201E \
     --sessions-file /private/tmp/lumi-live-sessions.json
   ```

5. Confirm `LIVE-QUERY-CAPTURE-ARMED` in the iPhone's unified log (Xcode
   **Window → Devices and Simulators → select the iPhone → Open Console**;
   filter `recognition-live-query-capture`). Stand at the normal front
   position until `LIVE-QUERY-CAPTURE-ACCEPTED token=P01 count=1 target=10`.
   Leave the camera view completely for **at least three continuous seconds**;
   wait for `LIVE-QUERY-CAPTURE-REARMED`. Re-enter. Repeat until
   `LIVE-QUERY-CAPTURE-COMPLETE token=P01 count=10`. Do not count the three
   recognition frames as separate trials. If a sequence has no usable ranked
   face, no trial is counted; leave/re-enter and continue. The capture stops
   automatically at ten accepted trials.

6. Export the **tokenized live JSONL**. Use a fresh destination path for
   each export; this command reads the app container and does not alter it.

   ```sh
   mkdir -p /private/tmp/lumi-live-query-export
   xcrun devicectl device copy from \
     --device 00008120-000640481152201E \
     --domain-type appDataContainer --domain-identifier com.curves.lumi.live \
     --source 'Library/Application Support/RecognitionValidation/live_queries.jsonl' \
     --destination /private/tmp/lumi-live-query-export/live_queries.jsonl
   ```

7. Run one analysis command. The private session manifest limits analysis
   to sessions launched through this workflow, so earlier appended JSONL
   rows cannot mix into the new benchmark. After P01 alone, the report will
   correctly flag the dataset as incomplete.

   ```sh
   python3 -m Tools.recognition_smoke_benchmark.analyze_live_queries \
     --gallery /private/tmp/lumi-recognition-smoke-readonly/IdentityCalibration.sqlite \
     --input /private/tmp/lumi-live-query-export/live_queries.jsonl \
     --sessions-file /private/tmp/lumi-live-sessions.json \
     --output-dir /private/tmp/lumi-live-query-export/results
   ```

Repeat step 4 with `--token P02`, then P03 and P04, each with ten enter/leave
encounters. Export again to a **new empty** local destination or remove only
the previous local export file, then rerun step 7. The session manifest
accumulates selected sessions, not identity mappings. The app container JSONL
is append-only; do not remove it during capture.

## Outputs and interpretation

`LUMI_LIVE_QUERY_SMOKE_REPORT.md` prominently compares enrollment cross-sample
and live-camera genuine/impostor min/median/max, plus median margin and live
minus enrollment score changes. `live_query_summary.json` contains aggregate
and per-token statistics; `live_query_results.csv` has one row per independent
encounter; `live_query_failure_cases.csv` flags wrong Top-1, Top-1 below the
legacy pilot 0.70 score, margin below 0.20, V1 Unknown, or V2 non-Known;
`enrollment_vs_live_distribution.csv` supports plotting. The 0.70/0.20
values are diagnostic references only and are **not changed or approved**.
An especially large drop for one token suggests person-specific enrollment;
a systematic drop across high-quality front-normal queries warrants camera
preprocessing investigation. These are hypotheses, not causal proof.

Send back the tokenized JSONL and generated report/CSV/JSON files for Phase 5.
Do **not** send the local map, SQLite gallery copy, or raw face data. Live
iPad testing is still required: this first run uses an iPhone, only four
enrolled people, and no real unknown-person, distance, pose, lighting, or
handoff cases.
