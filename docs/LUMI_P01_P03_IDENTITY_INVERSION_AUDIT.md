# Lumi P01/P03 identity inversion — root-cause audit

**Status:** development incident audit, 2026-10-26. Calibration is paused. No
threshold, model, enrollment row, or production decision was changed. The
current V1 decision remains authoritative and V2 remains shadow-only.

## 1. Incident summary

The human participant independently confirmed the 2026-09-22 13:35 enrollment
as P01. In seven iPhone recognition sequences, five had usable scores and all
five ranked P03 first in every scored observation. One V1 decision was
`Known(P03)` against confirmed P01 ground truth; V2 also returned `Known(P03)`.
The other four scored sequences returned V1 Unknown, and two sequences had no
usable ranked face. This is an identity inversion, not a same-day suppression
rule or a reason to lower the 0.70/0.20 legacy pilot gates.

## 2. Confirmed facts

The locally exported `trials.jsonl` for the P01 session records the wrong-known
sequence at 2026-10-26 14:30:51 Taiwan time. Its three P03 Top-1 scores were
0.688, 0.723, and 0.733; `productionPredictedToken=P03` and
`productionKnownCorrect=false`. The five first usable live queries scored P01
0.212–0.252 (median 0.247), while P03 scored 0.584–0.688 (median 0.630).
Enrollment cross-sample genuine scores were 0.813–0.984 (median 0.946), but
those samples are **not held-out live camera queries**. The old export contains
only per-identity maxima, so it cannot reconstruct query-to-each-sample scores.
It also cannot prove that a spoken greeting was played.

## 3. Token mapping verification

`Tools/recognition_smoke_benchmark/live_capture_setup.py` selects four rows
with `GROUP BY member_id ORDER BY member_id`, displays them as numbers 1–4,
then `assign_tokens` maps each entered number through `participants[number-1]`.
The operator entered `1,2,3,4`. The private mode-0600 map therefore binds P01
to displayed #1 (2026-09-22 13:35) and P03 to #3 (2026-08-25 11:04). The
current SQLite gallery has exactly those same four member keys.

`run_live_capture.py` checks that the map is a one-to-one match for that gallery,
sorts the token keys before creating `LUMI_VALIDATION_IDENTITY_MAP`, and passes
P01 as `LUMI_VALIDATION_GROUND_TRUTH_TOKEN`. The Debug-Live composition parses
the explicit pairs, and `RecognitionValidationTrial` rejects a ground-truth
token that does not map to its selected member. The exported session contains
only P01 ground truth and the one known decision names P03. No code-level
off-by-one, ordering, or reassignment path was found. Human ground-truth
confirmation remains an external fact; the code cannot prove who stood there.

## 4. Gallery provenance verification

The benchmark copy, pre-install copy, post-install copy, and a new read-only
copy from the currently paired iPhone all passed SQLite integrity checks and
had identical **logical content fingerprints** over ordered member keys,
model versions, timestamps, and embedding bytes. Each has four profiles,
twelve 512-byte SFace embeddings, three per profile, with model version
`sface-opencv-zoo-4.10.0-fp32`. The current copy was obtained from
`com.curves.lumi.live` on the paired iPhone; no divergence was observed at
these snapshot times. `galleryRevision()` uses connection-local SQLite change
counters rather than a durable revision number, so the logical fingerprint is
the stronger cross-copy check. No member ID, embedding, or private token map
is included in this report.

## 5. Enrollment provenance

The P01 profile was consented at 13:34:02 and completed at 13:35:23 on 9/22;
P03 was consented at 11:03:54 and completed at 11:04:18 on 8/25. In each
profile, all three embedding rows have exactly the profile completion timestamp.
The production write path that creates profiles is conversational enrollment:
`VisitorEnrollmentToolCallRouter.beginEnrollment` asks
`CoreMLIdentityCalibrationService.begin` to collect three fresh camera
embeddings; `completeEnrollment` later generates the member key and address;
`CoreMLIdentityCalibrationService.complete` passes the pending embeddings to
`SQLiteFaceEmbeddingStore.commitVisitorEnrollment`. That method inserts the
profile and all three embeddings using the **same member key** in one immediate
transaction. `face_embeddings` has insert and delete paths, but no member-key
update path. The observed rows are consistent with this write path.

The critical provenance limit is that capture happens **before** the member
key and spoken label are committed. The store correctly associates all three
embeddings with the supplied key, but neither the database nor the current
enrollment flow proves the physical subject of those frames matched the later
spoken label. No raw enrollment photo, frame source, pose, camera orientation,
or per-sample quality metadata was retained. P01's three internal pairwise
scores are 0.894–0.930; P03's are 0.963–0.981. P01-to-P03 enrollment pairs
are only 0.212–0.312. Both are coherent but distinct clusters. This makes a
single stray P03 sample unlikely, without proving whose face either cluster
contains.

## 6. Live-to-all-enrollment similarity

**Unavailable for the five historical live queries.** `live_queries.jsonl`
stored the ground-truth member's maximum and the ranked per-member maxima,
not the query embedding or each of the twelve scores. Replaying exact
per-sample similarities would require fabricating data. The new opt-in
Debug-Live capture computes each similarity during the existing matcher scan,
retains the query embedding only for that in-memory scan, and exports
`gallerySampleSimilarities` containing anonymous token, one-based sample
index, and score. `gallerySampleMatrixComplete` requires the score count to
match the gallery sample count. The ordinary JSONL still contains no image,
crop, embedding, name, email, phone, or member ID. The analyzer writes
`live_query_sample_similarity.csv` for the three-query follow-up.

## 7. Enrollment versus live pipeline comparison

| Stage | Conversational enrollment | Live recognition | Finding |
| --- | --- | --- | --- |
| Camera source | `IdentityCalibrationCameraFrameSource` via shared `CoreMLIdentityCalibrationService` | Same service and frame source | Same implementation in current composition |
| Device / pixel delivery | Front built-in wide-angle, `AVCaptureVideoDataOutput`, BGRA32, discard late frames | Same | No current configuration split |
| Rotation / mirror | Horizon-level `videoRotationAngle`, automatic mirroring off, `isVideoMirrored=false` | Same | Actual historical angle unavailable |
| Owned frame | Upright, non-mirrored `CameraFrame` with copied BGRA bytes | Same | Same frame contract |
| Vision | `VNDetectFaceRectanglesRequest`, `VNImageRequestHandler` `.up` | Same | Vision box is lower-left normalized |
| YuNet | 640×640 aspect-fit/letterbox, BGRA→BGR NCHW 0–255 | Same | Same detector and five landmarks |
| Face target / pairing | Exactly one Vision face, one YuNet face; strict mutual-center pairing | Same | No identity-based face selection |
| Alignment | `SFaceAlignmentCropper` five-landmark affine warp to 112×112 BGRA | Same | **No expanded rectangular crop** exists |
| SFace input | BGRA→RGB Float32 NCHW 0–255; alpha ignored | Same | No current RGB/BGR or normalization split |
| Model | Bundle `SFace.mlmodelc`; version `sface-opencv-zoo-4.10.0-fp32` | Same loaded service/model | Historical binary hash not stored |
| Embedding | 128 floats, `FaceEmbedding` L2-normalized | Same | Stored blob is 512 bytes |
| Matching | Not used while writing enrollment | Cosine dot product; max of samples **within each member**; rank distinct members | No index-to-profile mapping by array position |
| Decision | Three samples captured; no quality/continuity gate at enrollment | V1 3 observations, 2 confirmations, unchanged pilot 0.70/0.20; V2 shadow | Decision difference occurs after the shared embedding path |

The separate Debug photo-import route uses ImageIO EXIF transform and 2048-pixel
downsampling before the same embedding pipeline. The observed profile/three-row
atomic writes support conversational camera enrollment, not three manual photo
imports. Historical device binaries cannot be proven identical from the
database alone. A commit 44 minutes after the 8/25 P03 enrollment added
camera lifecycle and SFace failure diagnostics without changing the visible
pixel/crop math, but local deployment history is not a cryptographic record
of the installed binary.

## 8. Camera orientation

The native front-camera connection explicitly disables automatic mirroring,
sets `isVideoMirrored=false`, and applies the rotation coordinator's
`videoRotationAngleForHorizonLevelCapture`. `CameraFrame` marks the resulting
BGRA buffer upright. Vision consumes it as `.up`, while YuNet and the affine
crop consume those same owned pixels. The bounds and landmarks are converted
from the same lower-left normalized frame coordinates; SFace alignment converts
landmark `y` to top-left pixels with `(1-y)*height`.

No differing orientation flag between current enrollment and recognition was
found. The old validation export lacks the actual iPhone rotation angle. The
opt-in next run now emits `CAMERA-PREPROCESSING-FINGERPRINT` and
`CAMERA-ROTATION-UPDATED` OSLog events with the actual angle and mirror state.

## 9. Crop geometry

The existing pipeline does **not** expand and clip an axis-aligned face
rectangle. Vision's rectangle selects and pairs a face; YuNet landmarks drive
an affine warp. The new opt-in JSONL `cropGeometry` contains source dimensions,
Vision lower-left normalized box, converted top-left pixel box, the 112×112
output size, and the axis-aligned envelope of the affine output's four source
corners before/after clipping. The envelope is diagnostic; it does not change
the warp or sampling. No old query has this geometry, and no historical
enrollment geometry can be reconstructed from stored embeddings. An on-device
crop preview was not added because the three-query score/geometry matrix is
the smaller next diagnostic; images remain unrecorded.

## 10. Preprocessing fingerprint

The new live JSONL carries a deterministic current-code fingerprint:
front wide camera, BGRA32, horizon rotation, non-mirrored frame, Vision `.up`,
YuNet 640 letterbox, five-landmark 112 affine warp, RGB NCHW 0–255, L2, and
SFace model version. Enrollment through the conversational camera path uses
the same current service and fingerprint. The dynamic camera angle is logged
separately. The fingerprint describes **source configuration**, not a hash of
the historical installed model or historical crop pixels.

## 11. Matcher and identity association

`SQLiteFaceEmbeddingStore.sFaceRecords` returns the stored `member_id` beside
each embedding, ordered by member key, creation time, and row ID.
`decodeSFaceSamples` retains that key. `BruteForceCosineFaceMatcher` computes
cosine similarity to each compatible sample, stores the **maximum** for each
member key, and ranks those distinct keys. It does not use a parallel label
array or a positional lookup. The V1 policy then counts accepted observations
for each member key. The sample-score test verifies that alternating member
samples retain the correct member and one-based per-member index, even with a
version-incompatible row between them. The privacy test verifies that exported
scores carry P tokens and contain no member IDs, embedding vectors, or images.
No matcher identity-index swap was found in current source.

## 12. Hypotheses eliminated or strongly disfavored

- **H1 software mapping error:** eliminated for the captured session by fixed
  SQL ordering, explicit `1,2,3,4` selection, one-to-one map validation,
  in-app token validation, and matching gallery copy. Human truth is external.
- **Stale gallery copy:** eliminated by identical logical records in the
  benchmark copy and current iPhone copy.
- **H7/H8 current camera color, resize, normalization split:** strongly
  disfavored because enrollment and live use the same camera/SFace pipeline.
- **H9 current model-path split:** strongly disfavored by shared factory/model
  object and uniform stored version; historical compiled model hash unknown.
- **H10 positional matcher lookup:** eliminated in current source and tests.
- **One bad P03 sample:** disfavored by the coherent three-sample P03 cluster,
  but not eliminated without live-to-each-sample scores.

## 13. Hypotheses still possible

- **H2/H3 enrollment provenance / physical-subject mismatch:** capture and
  label commit are separated in time; no historical image or subject record
  exists. This is the leading explanation to test, not a finding of misconduct
  or a proven software race.
- **H4/H5/H6 historical preprocessing, orientation, or crop difference:**
  current source is shared, but historical camera angle and actual crop are
  unavailable. The next geometry capture can test live behavior; it cannot
  recover 8/25 or 9/22 pixels.
- A consistently wrong live crop or a different physical camera posture could
  depress P01 while raising P03. The current evidence cannot isolate it.

## 14. Most likely root cause and confidence

**Leading working hypothesis: a mismatch between the physical subject and
the identity/provenance assigned during one enrollment, or duplicate-person
records under the two same-label profiles. Confidence: low to moderate.**
P03 wins every usable live sequence while P01 is near its own enrollment
cross-identity scores; both gallery clusters are internally coherent. That
pattern favors provenance over a simple threshold issue, but no historical
image or live per-sample matrix can yet prove it. A shared current camera
pipeline makes a current color/model mismatch less likely. Do not relabel,
delete, or re-enroll anyone based solely on this audit.

## 15. Evidence and limits

Evidence was read from the private local token map, four SQLite read-only
copies, the tokenized five-query and seven-decision JSONL exports, and current
source/tests. The database holds neither raw image nor capture-source flag.
All historical per-sample live scores and crop pixels are unavailable. The
five live queries came from one person and setting; this is incident diagnosis,
not population-level accuracy or threshold calibration.

## 16. Minimal next test — P01 FRONT_NORMAL × 3 only

Do this privately, with the same confirmed P01 person, device, frontal
position, and ordinary lighting. Do not collect P02/P03/P04. Build and install
the **Live** composition in place, preserving the app data container:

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
python3 -m Tools.recognition_smoke_benchmark.run_live_capture \
  --gallery /private/tmp/lumi-recognition-smoke-readonly/IdentityCalibration.sqlite \
  --map /private/tmp/lumi-live-participants.json \
  --token P01 --count 3 --device 00008120-000640481152201E \
  --sessions-file /private/tmp/lumi-p01-inversion-three-sessions.json
```

Watch the iPhone unified log categories `recognition-live-query-capture` and
`recognition-inversion-geometry`. Wait for
`LIVE-QUERY-CAPTURE-ARMED`, then each `...ACCEPTED count=1/2/3`. Leave the
camera view for **three continuous seconds** and wait for `...REARMED`
between entries. Stop at `LIVE-QUERY-CAPTURE-COMPLETE count=3`. Do not count
adjacent frames as trials. This run can still produce a wrong Known because
V1 behavior is intentionally unchanged; keep it away from real customer use.

Export the append-only tokenized JSONL to a **new** local directory, then
filter with the new session manifest so prior P01 queries are excluded:

```sh
mkdir -p /private/tmp/lumi-p01-inversion-three
xcrun devicectl device copy from \
  --device 00008120-000640481152201E \
  --domain-type appDataContainer --domain-identifier com.curves.lumi.live \
  --source 'Library/Application Support/RecognitionValidation/live_queries.jsonl' \
  --destination /private/tmp/lumi-p01-inversion-three/live_queries.jsonl
python3 -m Tools.recognition_smoke_benchmark.analyze_live_queries \
  --gallery /private/tmp/lumi-recognition-smoke-readonly/IdentityCalibration.sqlite \
  --input /private/tmp/lumi-p01-inversion-three/live_queries.jsonl \
  --sessions-file /private/tmp/lumi-p01-inversion-three-sessions.json \
  --output-dir /private/tmp/lumi-p01-inversion-three/results
```

Require three complete 12-score matrices in
`results/live_query_sample_similarity.csv`; inspect P01 and P03 sample 1–3
per encounter, along with `cropGeometry`, the preprocessing fingerprint, and
camera-angle logs. If only one P03 sample is high, inspect that sample's
provenance. If all three are high, verify which physical person was enrolled
under P03 before changing any member record. If every identity's live scores
are weak and geometry is unsafe, investigate camera alignment before
reconsidering enrollment. No threshold sweep is part of this test.

## 17. Recommended fix

No production fix is justified yet. After the three-query matrix and
independent enrollment provenance are reconciled, select a targeted fix:
correct a *confirmed* mislabeled enrollment through an owner-approved data
workflow, or repair a *demonstrated* orientation/crop/preprocessing fault with
real-image regression fixtures and device validation. Independently, future
enrollment should bind the physical subject and intended member throughout
capture/label completion and retain minimal capture-source/quality metadata.
These are recommendations, **not changes made by this audit**.
