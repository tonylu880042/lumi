"""Offline comparison of real camera queries against enrollment embeddings."""

import argparse
import csv
import json
import math
import pathlib
import re
import statistics
import uuid

from . import benchmark


ALLOWED_FIELDS = {
    "schemaVersion", "sampleClass", "timestamp", "eventID", "sessionID",
    "trialID", "scenario", "groundTruthToken", "observationIndex",
    "top1Token", "top2Token", "correctTop1", "top1Score", "top2Score",
    "candidateMargin", "genuineSimilarity", "maximumImpostorSimilarity",
    "faceQuality", "detectionConfidence", "relativeFaceSize", "edgeSafety",
    "poseScore", "qualityReasons", "continuityScore", "continuityBreakDetected",
    "productionDecisionType", "shadowDecisionType", "decisionReason",
    "gallerySampleCount", "faceDetectionMilliseconds",
    "cropPreprocessingMilliseconds", "embeddingGenerationMilliseconds",
    "galleryLoadMilliseconds", "candidateMatchingMilliseconds",
    "totalDecisionMilliseconds",
    "gallerySampleMatrixComplete", "gallerySampleSimilarities",
    "cropGeometry", "preprocessingFingerprint",
}
TOKEN = re.compile(r"P(?:0[1-9]|[1-9][0-9]{1,2})\Z")
SESSION = re.compile(r"session-[0-9-]{1,56}\Z")
TRIAL = re.compile(r"run-[0-9-]{1,60}\Z")
BASELINE_SCORE = .70  # Legacy pilot value for diagnostic flagging only.
BASELINE_MARGIN = .20  # Legacy pilot value for diagnostic flagging only.


def load_rows(path):
    rows = []
    seen = set()
    with pathlib.Path(path).open(encoding="utf-8") as source:
        for line_number, line in enumerate(source, 1):
            if not line.strip():
                continue
            try:
                item = json.loads(line)
            except json.JSONDecodeError as error:
                raise ValueError(f"Malformed JSONL at line {line_number}") from error
            if not isinstance(item, dict) or set(item) - ALLOWED_FIELDS:
                raise ValueError(f"Unsupported or sensitive JSONL field at line {line_number}")
            if item.get("schemaVersion") != 1 or item.get("sampleClass") != "LIVE_CAMERA_QUERY":
                raise ValueError(f"Unexpected live-query schema at line {line_number}")
            truth = item.get("groundTruthToken")
            top1 = item.get("top1Token")
            top2 = item.get("top2Token")
            if not isinstance(truth, str) or not TOKEN.fullmatch(truth):
                raise ValueError(f"Invalid ground-truth token at line {line_number}")
            if not isinstance(top1, str) or not (TOKEN.fullmatch(top1) or top1 == "OTHER_GALLERY"):
                raise ValueError(f"Invalid Top-1 token at line {line_number}")
            if top2 is not None and (not isinstance(top2, str) or not
                                     (TOKEN.fullmatch(top2) or top2 == "OTHER_GALLERY")):
                raise ValueError(f"Invalid Top-2 token at line {line_number}")
            if item.get("correctTop1") is not (top1 == truth):
                raise ValueError(f"Inconsistent Top-1 correctness at line {line_number}")
            if not isinstance(item.get("sessionID"), str) or not SESSION.fullmatch(item["sessionID"]):
                raise ValueError(f"Invalid session ID at line {line_number}")
            if not isinstance(item.get("trialID"), str) or not TRIAL.fullmatch(item["trialID"]):
                raise ValueError(f"Invalid trial ID at line {line_number}")
            if item.get("scenario") != "FRONT_NORMAL":
                raise ValueError(f"Unexpected first-smoke scenario at line {line_number}")
            for field in ("genuineSimilarity", "top1Score", "top2Score",
                          "candidateMargin", "maximumImpostorSimilarity",
                          "faceQuality", "continuityScore"):
                value = item.get(field)
                if field in ("genuineSimilarity", "top1Score") and value is None:
                    raise ValueError(f"Missing score at line {line_number}")
                if value is not None and (isinstance(value, bool) or not
                                          isinstance(value, (int, float)) or not
                                          math.isfinite(value)):
                    raise ValueError(f"Invalid {field} at line {line_number}")
            try:
                uuid.UUID(item["eventID"])
            except (KeyError, TypeError, ValueError) as error:
                raise ValueError(f"Invalid event ID at line {line_number}") from error
            for field in ("totalDecisionMilliseconds", "observationIndex"):
                value = item.get(field)
                if not isinstance(value, int) or isinstance(value, bool) or value < 0:
                    raise ValueError(f"Invalid {field} at line {line_number}")
            gallery_count = item.get("gallerySampleCount")
            if gallery_count is not None and (
                not isinstance(gallery_count, int) or isinstance(gallery_count, bool)
                or gallery_count < 0
            ):
                raise ValueError(f"Invalid gallerySampleCount at line {line_number}")
            matrix = item.get("gallerySampleSimilarities")
            complete = item.get("gallerySampleMatrixComplete")
            if complete is not None and not isinstance(complete, bool):
                raise ValueError(f"Invalid sample matrix completion at line {line_number}")
            if matrix is not None:
                if not isinstance(matrix, list) or len(matrix) > 10_000:
                    raise ValueError(f"Invalid sample matrix at line {line_number}")
                seen_samples = set()
                for score in matrix:
                    if not isinstance(score, dict) or set(score) != {
                        "token", "sampleIndex", "similarity"
                    }:
                        raise ValueError(f"Invalid sample matrix at line {line_number}")
                    token = score["token"]
                    index = score["sampleIndex"]
                    similarity = score["similarity"]
                    if (not isinstance(token, str) or not
                            (TOKEN.fullmatch(token) or token == "OTHER_GALLERY")
                            or not isinstance(index, int) or isinstance(index, bool)
                            or not 1 <= index <= 100
                            or isinstance(similarity, bool) or not
                            isinstance(similarity, (int, float)) or not
                            math.isfinite(similarity) or not -1 <= similarity <= 1
                            or (token, index) in seen_samples):
                        raise ValueError(f"Invalid sample matrix at line {line_number}")
                    seen_samples.add((token, index))
                if complete is True and len(matrix) != gallery_count:
                    raise ValueError(f"Incomplete sample matrix at line {line_number}")
            elif complete is True:
                raise ValueError(f"Missing sample matrix at line {line_number}")
            geometry = item.get("cropGeometry")
            if geometry is not None:
                numeric_fields = {
                    "sourceWidth", "sourceHeight", "visionNormalizedX",
                    "visionNormalizedY", "visionNormalizedWidth",
                    "visionNormalizedHeight", "visionPixelX", "visionPixelY",
                    "visionPixelWidth", "visionPixelHeight",
                    "alignedCropWidth", "alignedCropHeight",
                }
                envelope_fields = {"affineSourceEnvelope", "affineClippedEnvelope"}
                if (not isinstance(geometry, dict)
                        or not numeric_fields <= set(geometry)
                        or set(geometry) - numeric_fields - envelope_fields
                        or any(isinstance(geometry[key], bool)
                               or not isinstance(geometry[key], (int, float))
                               or not math.isfinite(geometry[key])
                               for key in numeric_fields)):
                    raise ValueError(f"Invalid crop geometry at line {line_number}")
                for key in envelope_fields & set(geometry):
                    envelope = geometry[key]
                    if (not isinstance(envelope, dict) or set(envelope) != {
                        "minX", "minY", "maxX", "maxY"
                    } or any(isinstance(value, bool)
                             or not isinstance(value, (int, float))
                             or not math.isfinite(value)
                             for value in envelope.values())):
                        raise ValueError(f"Invalid crop geometry at line {line_number}")
            fingerprint = item.get("preprocessingFingerprint")
            if fingerprint is not None and (
                not isinstance(fingerprint, str) or len(fingerprint) > 200
                or not re.fullmatch(r"[A-Za-z0-9|.\-]+", fingerprint)
            ):
                raise ValueError(f"Invalid preprocessing fingerprint at line {line_number}")
            if item["observationIndex"] > 2:
                raise ValueError(f"Invalid observation index at line {line_number}")
            key = (item.get("sessionID"), item["eventID"])
            if key in seen:
                raise ValueError(f"Duplicate recognition event at line {line_number}")
            seen.add(key)
            rows.append(item)
    if not rows:
        raise ValueError("No live camera queries found")
    return rows


def _failure_reasons(item):
    reasons = []
    if not item["correctTop1"]:
        reasons.append("wrongTop1")
    if item["top1Score"] < BASELINE_SCORE:
        reasons.append("belowLegacyScore")
    margin = item.get("candidateMargin")
    if margin is not None and margin < BASELINE_MARGIN:
        reasons.append("belowLegacyMargin")
    if item.get("productionDecisionType") == "unknown":
        reasons.append("v1Unknown")
    if item.get("shadowDecisionType") != "known":
        reasons.append("v2NotKnown")
    return reasons


def filter_sessions(rows, manifest):
    state = json.loads(pathlib.Path(manifest).read_text(encoding="utf-8"))
    entries = state.get("sessions")
    if state.get("schemaVersion") != 1 or not isinstance(entries, list):
        raise ValueError("Invalid capture session manifest")
    sessions = set()
    for entry in entries:
        if (not isinstance(entry, dict) or not isinstance(entry.get("sessionID"), str)
                or not SESSION.fullmatch(entry["sessionID"])):
            raise ValueError("Invalid capture session ID")
        sessions.add(entry["sessionID"])
    selected = [item for item in rows if item["sessionID"] in sessions]
    if not selected:
        raise ValueError("No live queries for the selected capture sessions")
    return selected


def analyze(enrollment, rows):
    if not rows:
        raise ValueError("No live camera queries found")
    live_genuine = benchmark.distribution([item["genuineSimilarity"] for item in rows])
    live_impostor = benchmark.distribution([
        item["maximumImpostorSimilarity"] for item in rows
        if item.get("maximumImpostorSimilarity") is not None
    ])
    live_margin = benchmark.distribution([
        item["candidateMargin"] for item in rows
        if item.get("candidateMargin") is not None
    ])
    live_quality = benchmark.distribution([
        item["faceQuality"] for item in rows if item.get("faceQuality") is not None
    ])
    live_latency = benchmark.distribution([
        item["totalDecisionMilliseconds"] for item in rows
        if item.get("totalDecisionMilliseconds") is not None
    ])
    baseline_genuine = enrollment["genuineDistribution"]
    baseline_impostor = enrollment["impostorDistribution"]
    baseline_margin = enrollment["leaveOneOutMarginDistribution"]
    domain_shift = {
        "medianGenuineDifference": live_genuine["median"] - baseline_genuine["median"],
        "minimumGenuineDifference": live_genuine["minimum"] - baseline_genuine["minimum"],
        "medianMarginDifference": (
            live_margin["median"] - baseline_margin["median"]
            if live_margin["median"] is not None and baseline_margin["median"] is not None
            else None
        ),
    }
    per_person = {}
    for token in sorted({item["groundTruthToken"] for item in rows}):
        group = [item for item in rows if item["groundTruthToken"] == token]
        own = benchmark.distribution([item["genuineSimilarity"] for item in group])
        other = benchmark.distribution([
            item["maximumImpostorSimilarity"] for item in group
            if item.get("maximumImpostorSimilarity") is not None
        ])
        margins = benchmark.distribution([
            item["candidateMargin"] for item in group
            if item.get("candidateMargin") is not None
        ])
        per_person[token] = {
            "liveQueryCount": len(group),
            "correctTop1Count": sum(item["correctTop1"] for item in group),
            "wrongTop1Count": sum(not item["correctTop1"] for item in group),
            "genuine": own, "maximumImpostorScore": other["maximum"],
            "margin": margins,
            "faceQuality": benchmark.distribution([
                item["faceQuality"] for item in group
                if item.get("faceQuality") is not None
            ]),
            "latencyMilliseconds": benchmark.distribution([
                item["totalDecisionMilliseconds"] for item in group
                if item.get("totalDecisionMilliseconds") is not None
            ]),
        }
    failures = [{key: item.get(key) for key in RESULT_FIELDS} |
                {"reasons": _failure_reasons(item)} for item in rows
                if _failure_reasons(item)]
    sample_matrix_rows = []
    for item in rows:
        if item.get("gallerySampleMatrixComplete") is not True:
            continue
        for token in sorted({score["token"] for score in item["gallerySampleSimilarities"]}):
            scores = {score["sampleIndex"]: score["similarity"]
                      for score in item["gallerySampleSimilarities"]
                      if score["token"] == token}
            sample_matrix_rows.append({
                "eventID": item["eventID"], "token": token,
                "sample1": scores.get(1), "sample2": scores.get(2),
                "sample3": scores.get(3),
            })
    diagnosis = []
    if len(rows) < 40 or len(per_person) < 4:
        diagnosis.append("INCOMPLETE_FIRST_SMOKE_DATASET")
    if domain_shift["medianGenuineDifference"] <= -.15:
        diagnosis.append("POSSIBLE_LIVE_DOMAIN_SHIFT")
    elif domain_shift["medianGenuineDifference"] >= -.10:
        diagnosis.append("ENROLLMENT_LIVE_MEDIANS_CLOSE")
    else:
        diagnosis.append("MODERATE_MEDIAN_DROP")
    if (live_impostor["maximum"] is not None
            and live_genuine["minimum"] > live_impostor["maximum"]):
        diagnosis.append("OBSERVED_LIVE_SCORE_SEPARATION")
    # Quality, preprocessing and thresholds need unknowns / varied controlled
    # conditions; front-normal only cannot determine causality.
    diagnosis.append("CAUSE_NOT_PROVEN_BY_FRONT_NORMAL_ONLY")
    return {
        "label": "DEVELOPMENT LIVE QUERY SMOKE BENCHMARK ONLY",
        "queryCount": len(rows), "perPerson": per_person,
        "enrollmentGenuine": baseline_genuine,
        "enrollmentImpostor": baseline_impostor,
        "enrollmentMargin": baseline_margin,
        "liveGenuine": live_genuine, "liveImpostor": live_impostor,
        "liveMargin": live_margin, "liveQuality": live_quality,
        "liveLatencyMilliseconds": live_latency,
        "domainShift": domain_shift,
        "failureCases": failures, "diagnosis": diagnosis,
        "sampleMatrixQueryCount": sum(
            item.get("gallerySampleMatrixComplete") is True for item in rows
        ),
        "sampleMatrixRows": sample_matrix_rows,
        "v1DecisionCounts": {state: sum(item.get("productionDecisionType") == state
                                        for item in rows) for state in ("known", "unknown")},
        "v2DecisionCounts": {state: sum(item.get("shadowDecisionType") == state
                                        for item in rows)
                             for state in ("known", "ambiguous", "unknown")},
    }


def _write_csv(path, rows, fields):
    with path.open("w", newline="", encoding="utf-8") as destination:
        writer = csv.DictWriter(destination, fieldnames=fields, extrasaction="ignore")
        writer.writeheader()
        writer.writerows(rows)


def _report(summary):
    def fmt(value):
        return "N/A" if value is None else f"{value:.3f}"
    lines = ["# Lumi live camera query smoke benchmark", "",
             "**DEVELOPMENT SMOKE BENCHMARK ONLY — NOT PRODUCTION THRESHOLD APPROVAL.**", "",
             f"{summary['queryCount']} independent encounter-level live queries recorded.", "",
             "## Enrollment versus live camera", "",
             "| Source | Genuine min / median / max | Impostor min / median / max | Median margin |",
             "| --- | --- | --- | ---: |"]
    for label, genuine, impostor, margin in (
        ("ENROLLMENT CROSS-SAMPLE", summary["enrollmentGenuine"],
         summary["enrollmentImpostor"], summary["enrollmentMargin"]),
        ("LIVE CAMERA", summary["liveGenuine"], summary["liveImpostor"],
         summary["liveMargin"]),
    ):
        lines.append("| " + label + " | " + " / ".join(
            fmt(genuine[key]) for key in ("minimum", "median", "maximum"))
            + " | " + " / ".join(fmt(impostor[key]) for key in
                                   ("minimum", "median", "maximum"))
            + " | " + fmt(margin["median"]) + " |")
    shift = summary["domainShift"]
    lines += ["", "## Domain shift", "",
              f"Live minus enrollment median genuine: **{fmt(shift['medianGenuineDifference'])}**; minimum genuine: **{fmt(shift['minimumGenuineDifference'])}**; median margin: **{fmt(shift['medianMarginDifference'])}**.", "",
              "## Per-person live queries", "",
              "| Token | Queries | Top-1 correct / wrong | Genuine min / mean / median / max | Max impostor | Margin min / median | Quality median | Latency median ms |",
              "| --- | ---: | ---: | --- | ---: | --- | ---: | ---: |"]
    for token, values in summary["perPerson"].items():
        genuine, margin = values["genuine"], values["margin"]
        lines.append(f"| {token} | {values['liveQueryCount']} | {values['correctTop1Count']} / {values['wrongTop1Count']} | "
                     + " / ".join(fmt(genuine[key]) for key in ("minimum", "mean", "median", "maximum"))
                     + f" | {fmt(values['maximumImpostorScore'])} | {fmt(margin['minimum'])} / {fmt(margin['median'])} | "
                     + f"{fmt(values['faceQuality']['median'])} | {fmt(values['latencyMilliseconds']['median'])} |")
    lines += ["", "## Failure cases", "",
              f"{len(summary['failureCases'])} queries triggered the diagnostic rules; see `live_query_failure_cases.csv`. Wrong Top-1, low legacy score/margin, V1 Unknown, and V2 Ambiguous/Unknown are listed separately in each row's reasons. These are not necessarily wrong personalized greetings.", "",
              "## V1 versus V2", "",
              f"V1: {summary['v1DecisionCounts']}; V2: {summary['v2DecisionCounts']}.", "",
              "## Per-enrollment-sample diagnostic", "",
              f"{summary['sampleMatrixQueryCount']} queries have a complete anonymous sample matrix. See `live_query_sample_similarity.csv` for P01–P04 sample 1–3 scores. Older captures cannot reconstruct this matrix because query embeddings were not exported.", "",
              ]
    if summary["sampleMatrixRows"]:
        lines += ["| Event | Identity | Sample 1 | Sample 2 | Sample 3 |",
                  "| --- | --- | ---: | ---: | ---: |"]
        for matrix in summary["sampleMatrixRows"]:
            lines.append("| " + matrix["eventID"][-8:] + " | "
                         + matrix["token"] + " | "
                         + " | ".join(fmt(matrix[key]) for key in
                                        ("sample1", "sample2", "sample3")) + " |")
        lines.append("")
    lines += ["## Pipeline diagnosis", "",
              ", ".join(summary["diagnosis"]) + ". These are exploratory descriptive flags, not causal findings.", "",
              "## Limits and next test", "",
              "This first FRONT_NORMAL run has only four enrolled people. It does not test real unknown visitors, distance, pose, lighting, handoff, or rare wrong-greeting risk. A quality score without variation cannot prove or exclude a preprocessing fault. Do not change SFace or thresholds based on this report.", ""]
    return "\n".join(lines)


RESULT_FIELDS = ["sessionID", "trialID", "eventID", "groundTruthToken", "scenario",
                 "top1Token", "top2Token", "correctTop1", "top1Score", "top2Score",
                 "candidateMargin", "genuineSimilarity", "maximumImpostorSimilarity",
                 "faceQuality", "continuityScore", "productionDecisionType",
                 "shadowDecisionType", "totalDecisionMilliseconds"]


def write_outputs(summary, rows, output_directory):
    output = pathlib.Path(output_directory)
    output.mkdir(parents=True, exist_ok=True)
    (output / "live_query_summary.json").write_text(
        json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    fields = RESULT_FIELDS
    _write_csv(output / "live_query_results.csv", rows, fields)
    _write_csv(output / "live_query_sample_similarity.csv", [
        {"sessionID": item["sessionID"], "eventID": item["eventID"],
         "groundTruthToken": item["groundTruthToken"],
         "token": sample["token"], "sampleIndex": sample["sampleIndex"],
         "similarity": sample["similarity"]}
        for item in rows for sample in item.get("gallerySampleSimilarities") or []
    ], ["sessionID", "eventID", "groundTruthToken", "token", "sampleIndex", "similarity"])
    failures = [{**item, "reasons": ",".join(_failure_reasons(item))}
                for item in rows if _failure_reasons(item)]
    _write_csv(output / "live_query_failure_cases.csv", failures, fields + ["reasons"])
    _write_csv(output / "enrollment_vs_live_distribution.csv", [
        {"source": name, "metric": metric, **summary[key]}
        for name, metric, key in (
            ("enrollment", "genuine", "enrollmentGenuine"),
            ("enrollment", "impostor", "enrollmentImpostor"),
            ("live", "genuine", "liveGenuine"),
            ("live", "impostor", "liveImpostor"),
        )
    ], ["source", "metric", "count", "minimum", "median", "maximum", "mean", "p05", "p95"])
    (output / "LUMI_LIVE_QUERY_SMOKE_REPORT.md").write_text(
        _report(summary), encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gallery", type=pathlib.Path, required=True)
    parser.add_argument("--input", type=pathlib.Path, required=True)
    parser.add_argument("--output-dir", type=pathlib.Path, required=True)
    parser.add_argument("--sessions-file", type=pathlib.Path,
                        help="Private launcher manifest; includes only selected capture sessions")
    args = parser.parse_args()
    enrollment = benchmark.analyze(args.gallery)
    rows = load_rows(args.input)
    if args.sessions_file:
        rows = filter_sessions(rows, args.sessions_file)
    summary = analyze(enrollment, rows)
    write_outputs(summary, rows, args.output_dir)
    print(f"Live queries: {len(rows)}; failures: {len(summary['failureCases'])}; "
          "DEVELOPMENT SMOKE BENCHMARK ONLY")


if __name__ == "__main__":
    main()
