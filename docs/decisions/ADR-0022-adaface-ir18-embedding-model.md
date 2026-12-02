# ADR-0022 — AdaFace IR-18 WebFace4M Primary Embedding Model

> Status: Accepted for implementation; production thresholds pending physical-device calibration
> Date: 2026-12-01
> Decision owner: Curves Lumi Product Owner
> Scope: On-device face embedding replacement (`SFace` 128D → `AdaFace IR-18` 512D)
> Supersedes: Embedding model selection in [ADR-0010](ADR-0010-sface-embedding-model.md) (retains YuNet five-point landmarks and FaceMask classifier)

## Context

Lumi previously shipped OpenCV Zoo SFace (128D) to avoid commercial ArcFace licensing costs during the initial pilot. To improve robustness against motion blur, lighting variation, and slight head pose while keeping a redistributable MIT-licensed ONNX source that can also power a future cross-platform (Windows/macOS/Linux) ONNX Runtime daemon sharing the same 512D embedding space, the owner approved replacing `SFace` directly with **AdaFace IR-18 (WebFace4M)**.

Existing enrolled data on development devices is test-only and may be isolated/discarded.

## Decision

### 1. Replace bundled SFace with AdaFace IR-18 WebFace4M (FP16 Core ML)

Pin the upstream ONNX artifact to:

- source: `yakhyo/adaface-onnx` release `weights`, file `adaface_ir_18.onnx` (exported from official `mk-minchul/AdaFace` WebFace4M weights)
- byte count: `96,105,345`
- SHA-256: `6b6a35772fb636cdd4fa86520c1a259d0c41472a76f70f802b351837a00d9870`
- license: MIT (`App/LumiApp/Resources/Models/AdaFace-MIT.txt`)

Graph and preprocessing contract:

- alignment: existing five-point 112×112 similarity alignment (`SFaceAlignmentCropper`, ArcFace/AdaFace canonical points)
- input tensor: `input`, Float32 `[1, 3, 112, 112]`, **BGR** channel order
- normalization: `(pixel - 127.5) / 127.5` (`[-1.0, 1.0]`)
- output tensor: `embedding`, Float32 `[1, 512]`, L2-normalized (`2048` bytes per SQLite sample)
- runtime model version: `adaface-ir18-webface4m-fp16`

### 2. Reproducible Core ML conversion & numerical parity

`Tools/ModelConversion/build_adaface_coreml.py` verifies the pinned ONNX source, converts it to an iOS 17 FP16 ML Program (`App/LumiApp/Resources/Models/AdaFaceIR18.mlpackage`, ~45.8 MB weights), and validates numerical parity against ONNX Runtime CPU output:

- `output_dimension`: `512`
- `maximum_absolute_error`: `0.00525` (gate `<= 0.01`)
- `mean_absolute_error`: `0.00128` (gate `<= 0.002`)
- `cosine_similarity`: `0.99935` (gate `>= 0.999`)

Component byte counts and SHA-256 checksums are locked in `App/LumiApp/Resources/Models/ModelProvenance.json` and asserted by `AppIdentityModelResourcesTests`.

### 3. Natural SQLite isolation and unchanged pilot thresholds

- Old `SFace.mlpackage` and `SFace-Apache-2.0.txt` are removed from the App bundle.
- SQLite retains its existing schema; `model_version = 'adaface-ir18-webface4m-fp16'` naturally isolates new 512D records from prior `sface-opencv-zoo-4.10.0-fp32` test rows without destructive schema migration.
- Domain confidence policy thresholds initially remained at `pilot44B` (`0.70` Top-1, `0.20` Top-1/Top-2 margin, 2/3 confirmations). On 2026-12-02, after physical-device diagnostics showed genuine Top-1 scores around `0.75–0.80` vs. impostor Top-2 scores around `0.15–0.20` (`0.55–0.60` margin) and repeated `low-score` false rejections under minor hair/pose variation, the owner approved lowering the `pilot44B` Top-1 acceptance threshold to `0.60` while keeping `0.20` margin and 2/3 confirmations pending full dataset calibration.

## Consequences

- `LumiDomain`, `LumiApplication`, `LumiPresentation`, and `LumiUI` require no changes.
- Existing SFace test enrollments must be re-enrolled under `adaface-ir18-webface4m-fp16`.
- A future Windows/cross-platform ONNX Runtime service using the same pinned `adaface_ir_18.onnx` and five-point BGR `[-1, 1]` preprocessing produces compatible 512D embeddings.
- Before App Store or commercial store rollout, Curves should retain the MIT notice and complete its own legal review regarding training-dataset terms and local biometric privacy compliance.
