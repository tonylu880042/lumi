import json
import pathlib
import tempfile
import unittest

from Tools.recognition_smoke_benchmark import analyze_live_queries


def row(**changes):
    value = {
        "schemaVersion": 1, "sampleClass": "LIVE_CAMERA_QUERY",
        "timestamp": "2026-10-26T10:00:00Z", "eventID": "00000000-0000-0000-0000-000000000001",
        "sessionID": "session-001", "trialID": "run-001",
        "groundTruthToken": "P01", "scenario": "FRONT_NORMAL",
        "observationIndex": 0, "top1Token": "P01", "top2Token": "P02",
        "correctTop1": True, "top1Score": .82, "top2Score": .25,
        "candidateMargin": .57, "genuineSimilarity": .82,
        "maximumImpostorSimilarity": .25, "faceQuality": .8,
        "continuityScore": .9, "productionDecisionType": "known",
        "shadowDecisionType": "known", "decisionReason": "strongMatch",
        "gallerySampleCount": 12, "totalDecisionMilliseconds": 180,
    }
    value.update(changes)
    return value


class LiveAnalysisTests(unittest.TestCase):
    def test_compares_enrollment_and_live_and_detects_failures(self):
        enrollment = {
            "genuineDistribution": {"count": 12, "minimum": .813,
                                    "median": .946, "maximum": .984},
            "impostorDistribution": {"count": 54, "minimum": .098,
                                     "median": .214, "maximum": .312},
            "leaveOneOutMarginDistribution": {"median": .680},
        }
        rows = [row(), row(eventID="00000000-0000-0000-0000-000000000002", top1Token="P02",
                           correctTop1=False, top1Score=.66, top2Score=.64,
                           candidateMargin=.02, genuineSimilarity=.60,
                           maximumImpostorSimilarity=.66,
                           productionDecisionType="unknown",
                           shadowDecisionType="ambiguous")]
        result = analyze_live_queries.analyze(enrollment, rows)
        self.assertEqual(result["liveGenuine"]["count"], 2)
        self.assertAlmostEqual(result["domainShift"]["medianGenuineDifference"],
                               (.82 + .60) / 2 - .946)
        self.assertEqual(result["perPerson"]["P01"]["correctTop1Count"], 1)
        self.assertEqual(result["perPerson"]["P01"]["wrongTop1Count"], 1)
        self.assertEqual(len(result["failureCases"]), 1)
        self.assertIn("wrongTop1", result["failureCases"][0]["reasons"])
        self.assertIn("belowLegacyScore", result["failureCases"][0]["reasons"])

    def test_rejects_duplicate_event_and_sensitive_payload(self):
        with tempfile.TemporaryDirectory() as root:
            path = pathlib.Path(root) / "live_queries.jsonl"
            path.write_text(json.dumps(row()) + "\n" + json.dumps(row()) + "\n")
            with self.assertRaises(ValueError):
                analyze_live_queries.load_rows(path)
            path.write_text(json.dumps(row(embedding=[.1, .2])) + "\n")
            with self.assertRaises(ValueError):
                analyze_live_queries.load_rows(path)

    def test_missing_optional_metrics_are_unavailable_not_zero(self):
        record = row(faceQuality=None, continuityScore=None,
                     candidateMargin=None, top2Score=None,
                     maximumImpostorSimilarity=None, gallerySampleCount=None)
        enrollment = {
            "genuineDistribution": {"count": 1, "minimum": .8,
                                    "median": .8, "maximum": .8},
            "impostorDistribution": {"count": 0, "minimum": None,
                                     "median": None, "maximum": None},
            "leaveOneOutMarginDistribution": {"median": None},
        }
        result = analyze_live_queries.analyze(enrollment, [record])
        self.assertEqual(result["liveQuality"]["count"], 0)
        self.assertEqual(result["liveImpostor"]["count"], 0)
        self.assertIsNone(result["domainShift"]["medianMarginDifference"])

    def test_private_session_manifest_filters_old_rows(self):
        with tempfile.TemporaryDirectory() as root:
            path = pathlib.Path(root) / "sessions.json"
            path.write_text(json.dumps({"schemaVersion": 1, "sessions": [
                {"sessionID": "session-002", "token": "P01", "target": 10}
            ]}))
            selected = analyze_live_queries.filter_sessions([
                row(), row(sessionID="session-002", eventID="00000000-0000-0000-0000-000000000002")
            ], path)
            self.assertEqual(len(selected), 1)
            self.assertEqual(selected[0]["sessionID"], "session-002")

    def test_anonymous_sample_matrix_is_accepted_but_member_ids_are_rejected(self):
        matrix = [
            {"token": "P01", "sampleIndex": 1, "similarity": .24},
            {"token": "P03", "sampleIndex": 1, "similarity": .63},
        ]
        with tempfile.TemporaryDirectory() as root:
            path = pathlib.Path(root) / "live_queries.jsonl"
            path.write_text(json.dumps(row(
                gallerySampleCount=2,
                gallerySampleMatrixComplete=True,
                gallerySampleSimilarities=matrix,
            )) + "\n")
            rows = analyze_live_queries.load_rows(path)
            self.assertEqual(len(rows), 1)
            enrollment = {
                "genuineDistribution": {"count": 1, "minimum": .8,
                                        "median": .8, "maximum": .8},
                "impostorDistribution": {"count": 1, "minimum": .2,
                                         "median": .2, "maximum": .2},
                "leaveOneOutMarginDistribution": {"median": .6},
            }
            output = pathlib.Path(root) / "results"
            analyze_live_queries.write_outputs(
                analyze_live_queries.analyze(enrollment, rows), rows, output
            )
            self.assertIn("P03,1,0.63", (output / "live_query_sample_similarity.csv")
                          .read_text())
            self.assertIn("| P03 | 0.630 |", (output / "LUMI_LIVE_QUERY_SMOKE_REPORT.md")
                          .read_text())
            bad = [{**matrix[0], "memberID": "sensitive-id"}, matrix[1]]
            path.write_text(json.dumps(row(
                gallerySampleCount=2,
                gallerySampleMatrixComplete=True,
                gallerySampleSimilarities=bad,
            )) + "\n")
            with self.assertRaises(ValueError):
                analyze_live_queries.load_rows(path)

    def test_affine_crop_envelope_is_geometry_only(self):
        geometry = {
            "sourceWidth": 1000, "sourceHeight": 800,
            "visionNormalizedX": .2, "visionNormalizedY": .3,
            "visionNormalizedWidth": .4, "visionNormalizedHeight": .5,
            "visionPixelX": 200, "visionPixelY": 160,
            "visionPixelWidth": 400, "visionPixelHeight": 400,
            "alignedCropWidth": 112, "alignedCropHeight": 112,
            "affineSourceEnvelope": {"minX": 180, "minY": 140,
                                     "maxX": 620, "maxY": 580},
            "affineClippedEnvelope": {"minX": 180, "minY": 140,
                                      "maxX": 620, "maxY": 580},
        }
        with tempfile.TemporaryDirectory() as root:
            path = pathlib.Path(root) / "live_queries.jsonl"
            path.write_text(json.dumps(row(cropGeometry=geometry)) + "\n")
            self.assertEqual(len(analyze_live_queries.load_rows(path)), 1)
            geometry["faceImage"] = "sensitive"
            path.write_text(json.dumps(row(cropGeometry=geometry)) + "\n")
            with self.assertRaises(ValueError):
                analyze_live_queries.load_rows(path)


if __name__ == "__main__":
    unittest.main()
