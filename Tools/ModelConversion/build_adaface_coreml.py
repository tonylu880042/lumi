#!/usr/bin/env python3
"""Build and numerically verify the pinned AdaFace IR-18 WebFace4M Core ML model.

This is a developer tool, not an App runtime dependency. It verifies the pinned
upstream ONNX artifact, converts it to an iOS 17 FP16 ML Program package, and
asserts numerical parity against ONNX Runtime.
"""

from __future__ import annotations

import argparse
import dataclasses
import hashlib
import json
import pathlib
import urllib.request


ADAFACE_RELEASE_TAG = "weights"
ADAFACE_MODEL_URL = (
    "https://github.com/yakhyo/adaface-onnx/releases/download/"
    f"{ADAFACE_RELEASE_TAG}/adaface_ir_18.onnx"
)
ADAFACE_MODEL_SHA256 = (
    "6b6a35772fb636cdd4fa86520c1a259d0c41472a76f70f802b351837a00d9870"
)
ADAFACE_MODEL_BYTE_COUNT = 96_105_345
ADAFACE_INPUT_NAME = "input"
ADAFACE_ONNX_OUTPUT_NAME = "output"
ADAFACE_COREML_OUTPUT_NAME = "embedding"
ADAFACE_INPUT_SHAPE = (1, 3, 112, 112)
ADAFACE_INPUT_CHANNEL_ORDER = "BGR"
ADAFACE_INPUT_DESCRIPTION = (
    "Float32 BGR tensor [1,3,112,112], normalized (x - 127.5) / 127.5 to [-1, 1]"
)
ADAFACE_OUTPUT_DIMENSION = 512


@dataclasses.dataclass(frozen=True)
class ConversionMetrics:
    output_dimension: int
    maximum_absolute_error: float
    mean_absolute_error: float
    cosine_similarity: float


def sha256_file(path: pathlib.Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def validate_conversion_metrics(
    metrics: ConversionMetrics,
    precision: str = "float16",
) -> None:
    if metrics.output_dimension != ADAFACE_OUTPUT_DIMENSION:
        raise ValueError("Unexpected AdaFace embedding dimension")
    if precision == "float32":
        max_err_limit = 1.0e-5
        mean_err_limit = 1.0e-6
        min_cosine = 0.99999
    else:
        max_err_limit = 1.0e-2
        mean_err_limit = 2.0e-3
        min_cosine = 0.999
    if metrics.maximum_absolute_error > max_err_limit:
        raise ValueError("Core ML maximum absolute error exceeds conversion gate")
    if metrics.mean_absolute_error > mean_err_limit:
        raise ValueError("Core ML mean absolute error exceeds conversion gate")
    if metrics.cosine_similarity < min_cosine:
        raise ValueError("Core ML cosine similarity is below conversion gate")


def download_pinned_model(destination: pathlib.Path) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    request = urllib.request.Request(
        ADAFACE_MODEL_URL,
        headers={"User-Agent": "Curves-Lumi-AdaFace-Builder/1"},
    )
    with urllib.request.urlopen(request) as response, destination.open("wb") as output:
        while chunk := response.read(1024 * 1024):
            output.write(chunk)


def verify_source_model(path: pathlib.Path) -> None:
    if path.stat().st_size != ADAFACE_MODEL_BYTE_COUNT:
        raise ValueError("AdaFace source size does not match the pinned artifact")
    if sha256_file(path) != ADAFACE_MODEL_SHA256:
        raise ValueError("AdaFace source checksum does not match the pinned artifact")


def convert_and_verify(
    source: pathlib.Path,
    output: pathlib.Path,
    precision: str = "float16",
) -> ConversionMetrics:
    # Heavy build-only dependencies stay out of import time so manifest tests can
    # run with the system Python without installing an ML toolchain.
    import coremltools as ct
    import numpy as np
    import onnx
    import onnxruntime as ort
    import torch
    from onnx2torch import convert

    onnx_model = onnx.load(source)
    initializer_names = {initializer.name for initializer in onnx_model.graph.initializer}
    graph_inputs = [item for item in onnx_model.graph.input if item.name not in initializer_names]
    graph_outputs = list(onnx_model.graph.output)
    if len(graph_inputs) != 1 or graph_inputs[0].name != ADAFACE_INPUT_NAME:
        raise ValueError("Unexpected AdaFace ONNX input")
    if len(graph_outputs) != 1 or graph_outputs[0].name != ADAFACE_ONNX_OUTPUT_NAME:
        raise ValueError("Unexpected AdaFace ONNX output")

    torch_model = convert(onnx_model).eval()
    sample = np.random.default_rng(42).uniform(
        -1.0,
        1.0,
        ADAFACE_INPUT_SHAPE,
    ).astype(np.float32)
    with torch.no_grad():
        traced = torch.jit.trace(torch_model, torch.from_numpy(sample))

    compute_precision = (
        ct.precision.FLOAT16 if precision == "float16" else ct.precision.FLOAT32
    )
    coreml_model = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.TensorType(
            name=ADAFACE_INPUT_NAME,
            shape=ADAFACE_INPUT_SHAPE,
            dtype=np.float32,
        )],
        outputs=[ct.TensorType(name=ADAFACE_COREML_OUTPUT_NAME, dtype=np.float32)],
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=compute_precision,
    )
    coreml_model.author = "Curves Lumi build from AdaFace IR-18 WebFace4M (MIT)"
    coreml_model.short_description = "AdaFace IR-18 WebFace4M 512-dimensional face embedding"
    coreml_model.input_description[ADAFACE_INPUT_NAME] = ADAFACE_INPUT_DESCRIPTION
    coreml_model.output_description[ADAFACE_COREML_OUTPUT_NAME] = (
        "512-dimensional face embedding"
    )

    output.parent.mkdir(parents=True, exist_ok=True)
    coreml_model.save(output)

    onnx_output = ort.InferenceSession(
        str(source),
        providers=["CPUExecutionProvider"],
    ).run(None, {ADAFACE_INPUT_NAME: sample})[0].reshape(-1).astype(np.float64)
    coreml_output = np.asarray(
        ct.models.MLModel(str(output), compute_units=ct.ComputeUnit.CPU_ONLY).predict(
            {ADAFACE_INPUT_NAME: sample}
        )[ADAFACE_COREML_OUTPUT_NAME]
    ).reshape(-1).astype(np.float64)

    absolute_error = np.abs(onnx_output - coreml_output)
    metrics = ConversionMetrics(
        output_dimension=int(coreml_output.size),
        maximum_absolute_error=float(np.max(absolute_error)),
        mean_absolute_error=float(np.mean(absolute_error)),
        cosine_similarity=float(
            np.dot(onnx_output, coreml_output)
            / (np.linalg.norm(onnx_output) * np.linalg.norm(coreml_output))
        ),
    )
    validate_conversion_metrics(metrics, precision=precision)
    return metrics


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", type=pathlib.Path, required=True)
    parser.add_argument("--output", type=pathlib.Path, required=True)
    parser.add_argument("--precision", choices=["float16", "float32"], default="float16")
    parser.add_argument("--download", action="store_true")
    args = parser.parse_args()

    if args.download and not args.source.exists():
        download_pinned_model(args.source)
    verify_source_model(args.source)
    metrics = convert_and_verify(args.source, args.output, precision=args.precision)
    print(json.dumps(dataclasses.asdict(metrics), indent=2))


if __name__ == "__main__":
    main()
