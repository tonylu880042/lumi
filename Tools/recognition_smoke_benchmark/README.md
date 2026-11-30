# Developer-only enrollment embedding smoke benchmark

For new **physical-camera** queries and the P01–P04 enter/leave workflow, see
[`docs/LUMI_RECOGNITION_V2_PHASE4_5.md`](../../docs/LUMI_RECOGNITION_V2_PHASE4_5.md).

This tool reads a **local copy** of the Debug-Live identity SQLite gallery in read-only mode. It never writes to the source database, app, or physical device. It requires no cloud service and exports no names, member IDs, embedding vectors, photos, or token-to-person map. Tokens `P01` etc. are randomly assigned in memory for each run. The copied SQLite file itself **does** contain sensitive enrollment data; keep it in a restricted temporary directory and remove that local copy after use according to the participant retention plan.

Only the `LumiApp-Live` / `Debug-Live` physical-device app (`com.curves.lumi.live`) is relevant. With the development iPhone paired and unlocked, verify the installed bundle and copy the database and SQLite WAL sidecars:

```sh
xcrun devicectl list devices
mkdir -p /private/tmp/lumi-recognition-smoke-readonly
xcrun devicectl device copy from --device <device-udid> \
  --domain-type appDataContainer --domain-identifier com.curves.lumi.live \
  --source 'Library/Application Support/Lumi/IdentityCalibration.sqlite' \
  --destination /private/tmp/lumi-recognition-smoke-readonly/IdentityCalibration.sqlite
xcrun devicectl device copy from --device <device-udid> \
  --domain-type appDataContainer --domain-identifier com.curves.lumi.live \
  --source 'Library/Application Support/Lumi/IdentityCalibration.sqlite-wal' \
  --destination /private/tmp/lumi-recognition-smoke-readonly/IdentityCalibration.sqlite-wal
xcrun devicectl device copy from --device <device-udid> \
  --domain-type appDataContainer --domain-identifier com.curves.lumi.live \
  --source 'Library/Application Support/Lumi/IdentityCalibration.sqlite-shm' \
  --destination /private/tmp/lumi-recognition-smoke-readonly/IdentityCalibration.sqlite-shm
```

If a WAL sidecar is absent, its copy command can fail harmlessly; do not fabricate one. The analyzer checks SQLite integrity before reading. Copy the source while the app is idle for the safest snapshot, and do not install, reset, or re-enroll the app to run this benchmark.

From the repository root:

```sh
python3 -m Tools.recognition_smoke_benchmark.benchmark \
  --database /private/tmp/lumi-recognition-smoke-readonly/IdentityCalibration.sqlite \
  --output-dir /private/tmp/lumi-recognition-smoke-readonly/results
python3 -m unittest discover -s Tools/recognition_smoke_benchmark/tests -v
```

Outputs: `LUMI_RECOGNITION_SMOKE_REPORT.md`, `recognition_smoke_summary.json`, `pairwise_similarity.csv`, `leave_one_out_results.csv`, and `wrong_match_cases.csv` (header-only when there are no wrong Top-1 cross-sample matches). The CSV and JSON contain only experiment tokens and scores. The report must always be interpreted as **DEVELOPMENT SMOKE BENCHMARK ONLY**.

The tool excludes exact self-comparisons, computes genuine pairs between different enrollment records and impostor pairs between identities, and holds each query row out of an in-memory gallery for leave-one-sample-out rankings. It uses the repository's SFace 128×Float32 little-endian record contract and the same L2-normalized cosine / max-per-member ranking convention as `SFaceEmbeddingRecordCodec` and `BruteForceCosineFaceMatcher`. It does **not** run or approximate the V1 three-observation decision or V2 quality/continuity decision. Enrollment cross-sample outcomes are not independent live recognition trials, and the four-person enrolled gallery has no true unknown-person cases. The 3×3 score/margin sweep is a single-query gate illustration only; it cannot approve or reject production thresholds.

Conversational enrollment commits all three captured embeddings with the same `completedAt` timestamp (`SQLiteFaceEmbeddingStore.commitVisitorEnrollment`). The timestamp is an enrollment completion time, **not** a per-frame capture timestamp, so it cannot establish temporal independence. `RecognitionValidationJSONLRecorder` writes separate real recognition trials to `Application Support/RecognitionValidation/trials.jsonl` only when explicitly enabled; those trials are not stored in the embedding gallery.
