import pathlib
import tempfile
import unittest

from Tools.ModelConversion.build_adaface_coreml import (
    ADAFACE_INPUT_CHANNEL_ORDER,
    ADAFACE_INPUT_DESCRIPTION,
    ADAFACE_INPUT_NAME,
    ADAFACE_INPUT_SHAPE,
    ADAFACE_MODEL_BYTE_COUNT,
    ADAFACE_MODEL_SHA256,
    ADAFACE_OUTPUT_DIMENSION,
    ADAFACE_COREML_OUTPUT_NAME,
    ConversionMetrics,
    sha256_file,
    validate_conversion_metrics,
)


class AdaFaceCoreMLBuildTests(unittest.TestCase):
    def test_official_adaface_input_contract_is_bgr_unit_symmetric(self) -> None:
        self.assertEqual(ADAFACE_INPUT_NAME, "input")
        self.assertEqual(ADAFACE_COREML_OUTPUT_NAME, "embedding")
        self.assertEqual(ADAFACE_INPUT_CHANNEL_ORDER, "BGR")
        self.assertEqual(
            ADAFACE_INPUT_DESCRIPTION,
            "Float32 BGR tensor [1,3,112,112], normalized (x - 127.5) / 127.5 to [-1, 1]",
        )
        self.assertEqual(ADAFACE_INPUT_SHAPE, (1, 3, 112, 112))

    def test_source_manifest_is_pinned(self) -> None:
        self.assertEqual(
            ADAFACE_MODEL_SHA256,
            "6b6a35772fb636cdd4fa86520c1a259d0c41472a76f70f802b351837a00d9870",
        )
        self.assertEqual(ADAFACE_MODEL_BYTE_COUNT, 96_105_345)
        self.assertEqual(ADAFACE_OUTPUT_DIMENSION, 512)

    def test_sha256_file_hashes_exact_bytes(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "artifact"
            path.write_bytes(b"curves-lumi-adaface-ir18")

            self.assertEqual(
                sha256_file(path),
                "bf5403610c2fecf768b6cb09834fded55a0cf2fada74998e1c5b0b9f5a789c04",
            )

    def test_conversion_gate_accepts_verified_fp16_and_fp32_metrics(self) -> None:
        validate_conversion_metrics(
            ConversionMetrics(
                output_dimension=512,
                maximum_absolute_error=5.249891e-3,
                mean_absolute_error=1.281723e-3,
                cosine_similarity=0.99934740,
            ),
            precision="float16",
        )
        validate_conversion_metrics(
            ConversionMetrics(
                output_dimension=512,
                maximum_absolute_error=5.364418e-7,
                mean_absolute_error=1.334608e-7,
                cosine_similarity=1.0,
            ),
            precision="float32",
        )

    def test_conversion_gate_rejects_wrong_shape_or_divergent_output(self) -> None:
        invalid_metrics = (
            ConversionMetrics(128, 0.0, 0.0, 1.0),
            ConversionMetrics(512, 2.0e-2, 0.0, 1.0),
            ConversionMetrics(512, 0.0, 5.0e-3, 1.0),
            ConversionMetrics(512, 0.0, 0.0, 0.998),
        )

        for metrics in invalid_metrics:
            with self.subTest(metrics=metrics):
                with self.assertRaises(ValueError):
                    validate_conversion_metrics(metrics, precision="float16")


if __name__ == "__main__":
    unittest.main()
