import json
import tempfile
import unittest
from pathlib import Path

from Tools.recognition_calibration import analyze_recognition as analysis


def sample_row(
    *, truth="P01", top="P01", score=0.92, second="P02",
    second_score=0.41, v1="known", v2="known", scenario="FRONT_NORMAL",
    event="event-001", quality=0.9, continuity=0.9,
):
    correct = top == truth and truth != "UNKNOWN"
    observations = [{
        "observationIndex": index,
        "top1Token": top,
        "top2Token": second,
        "top1MatchesGroundTruth": correct if top else None,
        "top1Score": score if top else None,
        "top2Score": second_score if second else None,
        "candidateMargin": score - second_score if top and second else None,
        "faceQuality": quality,
        "captureOffsetMilliseconds": index * 100,
    } for index in range(3)]
    return {
        "schemaVersion": 2, "eventID": event,
        "timestamp": "2026-10-26T00:00:00Z", "trialID": "run-001",
        "session": {
            "sessionID": "session-001", "startedAt": "2026-10-26T00:00:00Z",
            "deviceModel": "iPad", "osVersion": "26.3",
            "appVersion": "1.0", "buildNumber": "42",
            "modelIdentifier": "sface-test", "expectedGallerySamples": 15,
            "plannedEvents": 10,
            "configuration": {"minimumKnownScore": 0.7,
                              "minimumCandidateMargin": 0.2},
        },
        "scenario": scenario,
        "groundTruthType": "unknown" if truth == "UNKNOWN" or truth.startswith("U") else "known",
        "groundTruthToken": truth,
        "productionDecisionType": v1,
        "shadowDecisionType": v2,
        "productionPredictedToken": top if v1 == "known" else None,
        "shadowPredictedToken": top if v2 == "known" else None,
        "productionKnownCorrect": correct if v1 == "known" else None,
        "shadowKnownCorrect": correct if v2 == "known" else None,
        "disagreement": (f"V1_{v1.upper()}__V2_{v2.upper()}_SAME"
                         if v1 == "known" and v2 == "known"
                         else f"V1_{v1.upper()}__V2_{v2.upper()}"),
        "observationCount": 3, "observationScores": observations,
        "top1Score": score if top else None,
        "top2Score": second_score if second else None,
        "candidateMargin": score - second_score if top and second else None,
        "faceQuality": quality, "continuityScore": continuity,
        "continuityBreakDetected": False,
        "gallerySampleCount": 15,
        "faceDetectionMilliseconds": 18,
        "faceQualityMilliseconds": 1,
        "embeddingGenerationMilliseconds": 42,
        "galleryLoadMilliseconds": 4,
        "candidateMatchingMilliseconds": 3,
        "observationCollectionMilliseconds": 150,
        "continuityMilliseconds": 1,
        "productionDecisionMilliseconds": 1,
        "shadowDecisionMilliseconds": 1,
        "totalDecisionMilliseconds": 220,
        "faceDetectionToStableIdentityMilliseconds": 180,
    }


class AnalysisTests(unittest.TestCase):
    def test_jsonl_parse_and_privacy_validation(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "trials.jsonl"
            path.write_text(json.dumps(sample_row()) + "\n", encoding="utf-8")
            rows = analysis.load_records([path])
            self.assertEqual(rows[0]["groundTruthToken"], "P01")
            unsafe = sample_row()
            unsafe["memberID"] = "private-id"
            path.write_text(json.dumps(unsafe) + "\n", encoding="utf-8")
            with self.assertRaises(analysis.ValidationError):
                analysis.load_records([path])

    def test_rejects_malformed_and_duplicate_events(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "trials.jsonl"
            path.write_text("{bad json\n", encoding="utf-8")
            with self.assertRaises(analysis.ValidationError):
                analysis.load_records([path])
            row = sample_row()
            path.write_text(json.dumps(row) + "\n" + json.dumps(row) + "\n")
            with self.assertRaises(analysis.ValidationError):
                analysis.load_records([path])

    def test_rejects_reused_session_id_with_changed_metadata(self):
        with tempfile.TemporaryDirectory() as directory:
            first = sample_row(event="a")
            second = sample_row(event="b")
            second["session"]["buildNumber"] = "43"
            path = Path(directory) / "trials.jsonl"
            path.write_text(json.dumps(first) + "\n" + json.dumps(second) + "\n")
            with self.assertRaises(analysis.ValidationError):
                analysis.load_records([path])

    def test_scenarios_and_tokens_are_closed(self):
        self.assertEqual(analysis.SCENARIOS, {
            "FRONT_NORMAL", "SLIGHT_LEFT", "SLIGHT_RIGHT", "NEAR", "FAR",
            "BRIGHT", "DIM", "ENTERING", "STATIONARY", "LEAVING",
            "UNKNOWN_PERSON", "PERSON_HANDOFF",
        })
        row = sample_row()
        row["scenario"] = "front"
        with self.assertRaises(analysis.ValidationError):
            analysis.validate_record(row)
        row = sample_row()
        row["groundTruthToken"] = "member-123"
        with self.assertRaises(analysis.ValidationError):
            analysis.validate_record(row)
        row = sample_row()
        row["trialID"] = "run-Amy"
        with self.assertRaises(analysis.ValidationError):
            analysis.validate_record(row)

    def test_distinct_unknown_volunteers_are_counted_without_personal_data(self):
        rows = [sample_row(truth="U01", event="unknown-1", scenario="UNKNOWN_PERSON"),
                sample_row(truth="U02", event="unknown-2", scenario="UNKNOWN_PERSON")]
        summary = analysis.analyze(rows)
        self.assertEqual(summary["dataset"]["unknownParticipants"], 2)
        self.assertEqual(summary["v1"]["wrongKnown"], 2)

    def test_wrong_known_and_v1_v2_comparison(self):
        wrong = sample_row(truth="P01", top="P02", event="wrong")
        unknown = sample_row(truth="UNKNOWN", top="P01", event="unknown")
        correct = sample_row(event="correct")
        summary = analysis.analyze([wrong, unknown, correct])
        self.assertEqual(summary["v1"]["wrongKnown"], 2)
        self.assertEqual(summary["v1"]["correctKnown"], 1)
        self.assertEqual(len(summary["wrongKnownCases"]), 4)
        self.assertEqual(summary["disagreements"]["V1_KNOWN__V2_KNOWN_SAME"], 3)
        self.assertAlmostEqual(summary["confusionRates"]["production"]["P01"]["P02"],
                               0.5)

    def test_different_person_distribution_includes_second_candidate(self):
        summary = analysis.analyze([sample_row()])
        self.assertEqual(
            summary["scoreDistributions"]["differentPersonCandidates"]["count"], 3)
        self.assertAlmostEqual(
            summary["scoreDistributions"]["differentPersonCandidates"]["median"], 0.41)

    def test_threshold_sweep_prefers_abstention_to_wrong_name(self):
        rows = [sample_row(event="correct"), sample_row(
            truth="P01", top="P02", score=0.71, second_score=0.67,
            event="close")]
        point = analysis.evaluate_thresholds(rows, analysis.Thresholds(
            score=0.70, margin=0.20, quality=0.0, continuity=0.0
        ))
        self.assertEqual(point["correctKnown"], 1)
        self.assertEqual(point["wrongKnown"], 0)
        self.assertEqual(point["ambiguous"], 1)
        sweep = analysis.threshold_sweep(rows)
        self.assertLessEqual(len(sweep), 1120)
        self.assertTrue(any(item["minimumKnownScore"] == 0.7
                            and item["minimumCandidateMargin"] == 0.2
                            and item["minimumFaceQuality"] == 0.65
                            and item["minimumContinuity"] == 0.5
                            for item in sweep))

    def test_quality_continuity_buckets_and_missing_metrics(self):
        good = sample_row(event="good", quality=0.9, continuity=0.8)
        missing = sample_row(event="missing", quality=None, continuity=None,
                             v1="unknown", v2="ambiguous")
        summary = analysis.analyze([good, missing])
        self.assertEqual(summary["qualityBuckets"]["0.75-1.00"]["count"], 1)
        self.assertEqual(summary["qualityBuckets"]["unavailable"]["count"], 1)
        self.assertEqual(summary["continuityBuckets"]["unavailable"]["count"], 1)

    def test_quality_and_continuity_signal_is_empirical(self):
        low = [sample_row(event=f"low-{i}", top="P02", quality=0.3,
                          continuity=0.3) for i in range(25)]
        high = [sample_row(event=f"high-{i}", top="P01", quality=0.9,
                           continuity=0.9) for i in range(25)]
        summary = analysis.analyze(low + high)
        self.assertEqual(summary["signalAssessment"]["quality"]["status"],
                         "SUPPORTED_IN_PILOT")
        self.assertEqual(summary["signalAssessment"]["continuity"]["status"],
                         "SUPPORTED_IN_PILOT")

    def test_gallery_size_groups_latency_without_synthetic_identities(self):
        small = sample_row(event="gallery-small")
        large = sample_row(event="gallery-large")
        large["gallerySampleCount"] = 50
        large["galleryLoadMilliseconds"] = 12
        large["candidateMatchingMilliseconds"] = 9
        summary = analysis.analyze([small, large])
        self.assertEqual(summary["gallerySizeSummary"]["15"]["count"], 1)
        self.assertEqual(summary["gallerySizeSummary"]["50"]["matchingLatency"]["p50"], 9)

    def test_small_dataset_warns_and_points_are_not_approval(self):
        summary = analysis.analyze([sample_row()])
        self.assertTrue(any("small" in warning.lower() for warning in summary["warnings"]))
        self.assertEqual(len(summary["operatingPoints"]), 3)
        self.assertEqual(summary["modelAdequacy"], "INSUFFICIENT DATA")

    def test_writes_all_required_artifacts_deterministically(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            rows = [sample_row()]
            analysis.write_outputs(analysis.analyze(rows), output)
            self.assertEqual({path.name for path in output.iterdir()}, {
                "recognition_calibration_summary.json",
                "recognition_calibration_summary.csv",
                "wrong_known_cases.csv", "scenario_summary.csv",
                "threshold_sweep.csv", "LUMI_RECOGNITION_CALIBRATION_REPORT.md",
            })
            report = (output / "LUMI_RECOGNITION_CALIBRATION_REPORT.md").read_text()
            self.assertIn("CALIBRATION RESULT IS NOT A PRODUCTION APPROVAL", report)
            self.assertIn("Correct Known %", report)


if __name__ == "__main__":
    unittest.main()
