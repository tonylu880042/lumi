#!/usr/bin/env python3
"""Offline Lumi recognition calibration. Standard library only; no uploads.

Schema 2 JSONL is deliberately identity-token-only. Analysis is exploratory:
it cannot approve a production threshold or infer a population error bound.
"""

from __future__ import annotations

import argparse
import csv
import itertools
import json
import math
import re
import statistics
from collections import Counter, defaultdict
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path


SCENARIOS = frozenset({
    "FRONT_NORMAL", "SLIGHT_LEFT", "SLIGHT_RIGHT", "NEAR", "FAR",
    "BRIGHT", "DIM", "ENTERING", "STATIONARY", "LEAVING",
    "UNKNOWN_PERSON", "PERSON_HANDOFF",
})
DISAGREEMENTS = frozenset({
    "V1_KNOWN__V2_KNOWN_SAME", "V1_KNOWN__V2_KNOWN_DIFFERENT",
    "V1_KNOWN__V2_AMBIGUOUS", "V1_KNOWN__V2_UNKNOWN",
    "V1_UNKNOWN__V2_KNOWN", "V1_UNKNOWN__V2_AMBIGUOUS",
    "V1_UNKNOWN__V2_UNKNOWN",
})
TOKEN = re.compile(r"P(?:0[1-9]|[1-9][0-9]|[1-9][0-9]{2})\Z")
UNKNOWN_TOKEN = re.compile(r"U(?:0[1-9]|[1-9][0-9]|[1-9][0-9]{2})\Z")
CODE = re.compile(r"[A-Za-z0-9-]{1,64}\Z")
TRIAL_CODE = re.compile(r"run-[0-9-]{1,60}\Z")
SESSION_CODE = re.compile(r"session-[0-9-]{1,56}\Z")
FORBIDDEN_KEYS = frozenset({
    "memberID", "memberId", "memberName", "name", "email", "phone",
    "embedding", "embeddings", "image", "imageData", "faceImage",
})
STAGES = {
    "frameAvailability": "frameAvailabilityMilliseconds",
    "faceDetection": "faceDetectionMilliseconds",
    "faceQuality": "faceQualityMilliseconds",
    "cropPreprocessing": "cropPreprocessingMilliseconds",
    "embedding": "embeddingGenerationMilliseconds",
    "gallery": "galleryLoadMilliseconds",
    "galleryQuery": "galleryQueryMilliseconds",
    "galleryDecode": "galleryDecodeMilliseconds",
    "matching": "candidateMatchingMilliseconds",
    "observationCollection": "observationCollectionMilliseconds",
    "continuity": "continuityMilliseconds",
    "v1Decision": "productionDecisionMilliseconds",
    "v2Decision": "shadowDecisionMilliseconds",
    "totalDecision": "totalDecisionMilliseconds",
    "timeToStableIdentity": "faceDetectionToStableIdentityMilliseconds",
}
BUCKETS = ("0.00-0.25", "0.25-0.50", "0.50-0.75", "0.75-1.00", "unavailable")


class ValidationError(ValueError):
    """Malformed or privacy-unsafe validation input."""


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise ValidationError(message)


def _number(value, low: float, high: float) -> bool:
    return (type(value) in (int, float) and math.isfinite(value)
            and low <= value <= high)


def _optional_number(value, low: float, high: float) -> bool:
    return value is None or _number(value, low, high)


def _check_private_keys(value) -> None:
    if isinstance(value, dict):
        _require(not (FORBIDDEN_KEYS & value.keys()), "forbidden personal-data key")
        for child in value.values():
            _check_private_keys(child)
    elif isinstance(value, list):
        for child in value:
            _check_private_keys(child)


def _valid_prediction(token) -> bool:
    return isinstance(token, str) and (bool(TOKEN.fullmatch(token))
                                       or token == "OTHER_GALLERY")


def validate_record(row: dict) -> dict:
    """Reject records that cannot support a safe, reproducible analysis."""
    _require(isinstance(row, dict), "row must be an object")
    _check_private_keys(row)
    _require(row.get("schemaVersion") == 2, "schemaVersion 2 required")
    for key in ("eventID", "trialID"):
        _require(isinstance(row.get(key), str)
                 and bool(CODE.fullmatch(row[key])), f"invalid {key}")
    _require(bool(TRIAL_CODE.fullmatch(row["trialID"])),
             "trialID must be a numeric run code")
    try:
        datetime.fromisoformat(row["timestamp"].replace("Z", "+00:00"))
    except (KeyError, AttributeError, ValueError) as error:
        raise ValidationError("invalid timestamp") from error
    session = row.get("session")
    _require(isinstance(session, dict), "missing session")
    _require(isinstance(session.get("sessionID"), str)
             and bool(SESSION_CODE.fullmatch(session["sessionID"])),
             "invalid sessionID")
    _require(isinstance(session.get("configuration"), dict),
             "missing configuration snapshot")
    _require(type(session.get("expectedGallerySamples")) is int
             and session["expectedGallerySamples"] >= 0,
             "invalid expected gallery size")
    _require(type(session.get("plannedEvents")) is int
             and 1 <= session["plannedEvents"] <= 100,
             "invalid planned event count")
    for key in ("deviceModel", "osVersion", "appVersion", "buildNumber",
                "modelIdentifier"):
        value = session.get(key)
        _require(isinstance(value, str) and 0 < len(value) <= 80
                 and all(32 <= ord(character) <= 126 for character in value),
                 f"invalid session {key}")
    _require(row.get("scenario") in SCENARIOS, "unknown scenario")
    truth = row.get("groundTruthToken")
    truth_type = row.get("groundTruthType")
    _require((truth_type == "unknown" and isinstance(truth, str)
              and (truth == "UNKNOWN" or bool(UNKNOWN_TOKEN.fullmatch(truth))))
             or (truth_type == "known" and isinstance(truth, str)
                 and bool(TOKEN.fullmatch(truth))), "invalid ground truth")
    _require(row["scenario"] != "UNKNOWN_PERSON" or truth_type == "unknown",
             "UNKNOWN_PERSON requires unknown truth")
    for prefix, kinds in (("production", {"known", "unknown"}),
                          ("shadow", {"known", "unknown", "ambiguous"})):
        decision = row.get(prefix + "DecisionType")
        predicted = row.get(prefix + "PredictedToken")
        correct = row.get(prefix + "KnownCorrect")
        _require(decision in kinds, f"invalid {prefix} decision")
        if decision == "known":
            _require(_valid_prediction(predicted), f"missing {prefix} token")
            _require(type(correct) is bool
                     and correct == (predicted == truth and truth != "UNKNOWN"),
                     f"inconsistent {prefix} correctness")
        else:
            _require(predicted is None and correct is None,
                     f"non-known {prefix} has identity")
    disagreement = row.get("disagreement")
    _require(disagreement in DISAGREEMENTS, "invalid disagreement")
    pair = (row["productionDecisionType"].upper(),
            row["shadowDecisionType"].upper())
    _require(disagreement.startswith(f"V1_{pair[0]}__V2_{pair[1]}"),
             "disagreement conflicts with decisions")
    if pair == ("KNOWN", "KNOWN"):
        first, second = (row["productionPredictedToken"],
                         row["shadowPredictedToken"])
        if first != "OTHER_GALLERY" and second != "OTHER_GALLERY":
            _require(disagreement.endswith("_SAME") == (first == second),
                     "known disagreement conflicts with tokens")
    _require(type(row.get("observationCount")) is int
             and row["observationCount"] >= 0, "invalid observation count")
    observations = row.get("observationScores")
    _require(isinstance(observations, list)
             and len(observations) == row["observationCount"],
             "observation count mismatch")
    for index, observation in enumerate(observations):
        _require(isinstance(observation, dict)
                 and observation.get("observationIndex") == index,
                 "observation indices must be consecutive")
        first = observation.get("top1Score")
        second = observation.get("top2Score")
        first_token = observation.get("top1Token")
        second_token = observation.get("top2Token")
        _require(_optional_number(first, -1, 1)
                 and _optional_number(second, -1, 1), "invalid candidate score")
        _require((first is None and first_token is None)
                 or (first is not None and _valid_prediction(first_token)),
                 "candidate score/token mismatch")
        _require((second is None and second_token is None)
                 or (second is not None and _valid_prediction(second_token)
                     and first is not None and second <= first),
                 "second candidate mismatch")
        match = observation.get("top1MatchesGroundTruth")
        _require((first is None and match is None)
                 or (first is not None and type(match) is bool
                     and match == (first_token == truth and truth != "UNKNOWN")),
                 "top1 truth mismatch")
        _require(_optional_number(observation.get("faceQuality"), 0, 1),
                 "invalid observation quality")
    for key, limits in (("top1Score", (-1, 1)), ("top2Score", (-1, 1)),
                        ("candidateMargin", (0, 2)), ("faceQuality", (0, 1)),
                        ("continuityScore", (0, 1))):
        _require(_optional_number(row.get(key), *limits), f"invalid {key}")
    _require(row.get("continuityBreakDetected") in (None, True, False),
             "invalid continuity break")
    for key in STAGES.values():
        _require(_optional_number(row.get(key), 0, 86_400_000),
                 f"invalid timing {key}")
    _require(_optional_number(row.get("gallerySampleCount"), 0, 1_000_000),
             "invalid gallery size")
    return row


def load_records(paths: list[Path]) -> list[dict]:
    files = sorted(path for source in paths for path in
                   (source.glob("*.jsonl") if source.is_dir() else [source]))
    _require(bool(files), "no JSONL files found")
    records = []
    seen = set()
    sessions = {}
    for path in files:
        with path.open(encoding="utf-8") as stream:
            for line_number, line in enumerate(stream, 1):
                if not line.strip():
                    continue
                try:
                    row = validate_record(json.loads(line))
                except (json.JSONDecodeError, ValidationError) as error:
                    raise ValidationError(f"{path}:{line_number}: {error}") from error
                event = row["eventID"]
                _require(event not in seen, f"duplicate eventID: {event}")
                session = row["session"]
                session_id = session["sessionID"]
                _require(session_id not in sessions or sessions[session_id] == session,
                         f"sessionID reused with changed metadata: {session_id}")
                sessions[session_id] = session
                seen.add(event)
                records.append(row)
    _require(bool(records), "no validation decisions found")
    return sorted(records, key=lambda row: (row["timestamp"], row["eventID"]))


def percentile(sorted_values: list[float], fraction: float) -> float:
    position = (len(sorted_values) - 1) * fraction
    lower = math.floor(position)
    upper = math.ceil(position)
    return sorted_values[lower] + (sorted_values[upper] - sorted_values[lower]) * (position - lower)


def distribution(values) -> dict:
    numbers = sorted(float(value) for value in values if _number(value, -1e12, 1e12))
    if not numbers:
        return {"count": 0, **{key: None for key in
                ("mean", "median", "standardDeviation", "minimum", "maximum",
                 "p05", "p25", "p50", "p75", "p90", "p95")}}
    return {
        "count": len(numbers), "mean": statistics.fmean(numbers),
        "median": statistics.median(numbers),
        "standardDeviation": statistics.pstdev(numbers),
        "minimum": numbers[0], "maximum": numbers[-1],
        **{f"p{int(p * 100):02d}": percentile(numbers, p)
           for p in (0.05, 0.25, 0.5, 0.75, 0.9, 0.95)},
    }


def outcome(row: dict, prefix: str) -> str:
    decision = row[prefix + "DecisionType"]
    if decision != "known":
        return decision
    return "correctKnown" if row[prefix + "KnownCorrect"] else "wrongKnown"


def policy_metrics(rows: list[dict], prefix: str) -> dict:
    counts = Counter(outcome(row, prefix) for row in rows)
    enrolled = sum(row["groundTruthType"] == "known" for row in rows)
    unknown = len(rows) - enrolled
    unknown_known = sum(row["groundTruthType"] == "unknown"
                        and row[prefix + "DecisionType"] == "known" for row in rows)
    return {
        **{name: counts[name] for name in
           ("correctKnown", "wrongKnown", "ambiguous", "unknown")},
        "total": len(rows), "enrolledCount": enrolled, "unknownPersonCount": unknown,
        "correctKnownRate": counts["correctKnown"] / enrolled if enrolled else None,
        "wrongKnownRate": counts["wrongKnown"] / len(rows) if rows else None,
        "ambiguousRate": counts["ambiguous"] / len(rows) if rows else None,
        "unknownRate": counts["unknown"] / len(rows) if rows else None,
        "falseAcceptRateUnknown": unknown_known / unknown if unknown else None,
        "missedPersonalizationRate":
            (enrolled - counts["correctKnown"]) / enrolled if enrolled else None,
    }


def bucket(value) -> str:
    if value is None:
        return "unavailable"
    return BUCKETS[min(3, int(value * 4))]


def bucket_analysis(rows: list[dict], field: str) -> dict:
    grouped = {name: [] for name in BUCKETS}
    for row in rows:
        grouped[bucket(row.get(field))].append(row)
    return {name: {
        "count": len(group), "v2": policy_metrics(group, "shadow"),
        "top1": distribution(row.get("top1Score") for row in group),
        "margin": distribution(row.get("candidateMargin") for row in group),
    } for name, group in grouped.items()}


def signal_assessment(rows: list[dict], field: str) -> dict:
    """Exploratory event-level correlation, not a causal quality validation."""
    groups = {"low": [], "high": []}
    for row in rows:
        if row["groundTruthType"] != "known" or row.get(field) is None:
            continue
        observations = [item for item in row["observationScores"]
                        if item.get("top1Score") is not None]
        if not observations:
            continue
        representative = max(observations, key=lambda item: item["top1Score"])
        target = ("low" if row[field] < 0.5
                  else "high" if row[field] >= 0.75 else None)
        if target:
            groups[target].append(bool(representative["top1MatchesGroundTruth"]))
    low = groups["low"]
    high = groups["high"]
    if len(low) < 20 or len(high) < 20:
        status = "INSUFFICIENT_DATA"
    else:
        difference = sum(high) / len(high) - sum(low) / len(low)
        status = ("SUPPORTED_IN_PILOT" if difference >= 0.10
                  else "NO_OBSERVED_SIGNAL" if abs(difference) < 0.05
                  else "INVERSE_SIGNAL" if difference <= -0.05
                  else "INCONCLUSIVE")
    return {
        "status": status, "measure": "representative Top1 correct on enrolled decisions",
        "lowCount": len(low), "highCount": len(high),
        "lowCorrectRate": sum(low) / len(low) if low else None,
        "highCorrectRate": sum(high) / len(high) if high else None,
    }


@dataclass(frozen=True)
class Thresholds:
    score: float
    margin: float
    quality: float
    continuity: float


def offline_decision(row: dict, gates: Thresholds) -> tuple[str, str | None]:
    """Reconstruct a conservative three-frame local decision from tokenized evidence.

    This is a sweep policy, not a claim of exact V1 or Phase 3 V2 replay.
    """
    ranked = [item for item in row["observationScores"] if item["top1Score"] is not None]
    if not ranked:
        return "unknown", None
    strong = [item for item in ranked if item["top1Score"] >= gates.score]
    if not strong:
        return "unknown", None
    quality = row.get("faceQuality")
    if gates.quality > 0 and (quality is None or quality < gates.quality):
        return "ambiguous", None
    if row.get("continuityBreakDetected") is True:
        return "ambiguous", None
    continuity = row.get("continuityScore")
    if gates.continuity > 0 and (continuity is None or continuity < gates.continuity):
        return "ambiguous", None
    if row["observationCount"] < 3:
        return "ambiguous", None
    if any(item["top2Score"] is not None
           and item["top1Score"] - item["top2Score"] < gates.margin
           for item in strong):
        return "ambiguous", None
    members = {item["top1Token"] for item in strong}
    if len(members) != 1 or len(strong) < 2:
        return "ambiguous", None
    candidate = next(iter(members))
    votes = sum(item["top1Token"] == candidate for item in row["observationScores"])
    if votes / row["observationCount"] < 2 / 3:
        return "ambiguous", None
    return "known", candidate


def sweep_eligible(row: dict) -> bool:
    return all(item.get("top1Token") != "OTHER_GALLERY"
               and item.get("top2Token") != "OTHER_GALLERY"
               for item in row["observationScores"])


def evaluate_thresholds(rows: list[dict], gates: Thresholds) -> dict:
    counts = Counter()
    unknown_count = sum(row["groundTruthType"] == "unknown" for row in rows)
    enrolled_count = len(rows) - unknown_count
    false_accepts = 0
    for row in rows:
        decision, candidate = offline_decision(row, gates)
        if decision == "known":
            name = ("correctKnown" if candidate == row["groundTruthToken"]
                    and row["groundTruthType"] == "known" else "wrongKnown")
            if row["groundTruthType"] == "unknown":
                false_accepts += 1
        else:
            name = decision
        counts[name] += 1
    return {
        "minimumKnownScore": gates.score,
        "minimumCandidateMargin": gates.margin,
        "minimumFaceQuality": gates.quality,
        "minimumContinuity": gates.continuity,
        **{key: counts[key] for key in
           ("correctKnown", "wrongKnown", "ambiguous", "unknown")},
        "sampleCount": len(rows),
        "correctKnownRate": counts["correctKnown"] / enrolled_count if enrolled_count else None,
        "wrongKnownRate": counts["wrongKnown"] / len(rows) if rows else None,
        "ambiguousRate": counts["ambiguous"] / len(rows) if rows else None,
        "unknownRate": counts["unknown"] / len(rows) if rows else None,
        "falseAcceptRateUnknown": false_accepts / unknown_count if unknown_count else None,
        "missedPersonalizationRate":
            (enrolled_count - counts["correctKnown"]) / enrolled_count
            if enrolled_count else None,
    }


def _grid(values, anchors, limit):
    measured = sorted(value for value in values if value is not None)
    quantiles = ([round(percentile(measured, p) / 0.02) * 0.02
                  for p in (0.25, 0.5, 0.75)] if measured else [])
    return sorted({round(max(0, min(1, value)), 3)
                   for value in [*anchors, *quantiles]})[:limit]


def threshold_sweep(rows: list[dict]) -> list[dict]:
    eligible = [row for row in rows if sweep_eligible(row)]
    if not eligible:
        return []
    scores = _grid((row.get("top1Score") for row in eligible),
                   (0.5, 0.6, 0.7, 0.8, 0.9), 8)
    margins = _grid((row.get("candidateMargin") for row in eligible),
                    (0, 0.1, 0.2, 0.3), 7)
    qualities = (0, 0.25, 0.5, 0.65, 0.8)
    continuities = (0, 0.25, 0.5, 0.75)
    return [evaluate_thresholds(eligible, Thresholds(*values))
            for values in itertools.product(scores, margins, qualities, continuities)]


def operating_points(sweep: list[dict]) -> list[dict]:
    if not sweep:
        return []
    strictness = lambda row: sum(row[key] for key in (
        "minimumKnownScore", "minimumCandidateMargin",
        "minimumFaceQuality", "minimumContinuity"))
    conservative = min(sweep, key=lambda row: (
        row["wrongKnown"], -row["correctKnown"], -strictness(row)))
    balanced = min(sweep, key=lambda row: (
        1_000 * row["wrongKnown"] + 2 * row["ambiguous"]
        + row["unknown"] - 3 * row["correctKnown"],
        row["wrongKnown"], -row["correctKnown"]))
    aggressive = min(sweep, key=lambda row: (
        -row["correctKnown"], row["wrongKnown"],
        row["ambiguous"] + row["unknown"]))
    return [{"label": label, **point, "productionApproved": False}
            for label, point in zip(
                ("CONSERVATIVE", "BALANCED", "AGGRESSIVE"),
                (conservative, balanced, aggressive))]


def score_groups(rows: list[dict]) -> dict:
    groups = {name: [] for name in ("genuine", "impostor", "unknownPerson")}
    for row in rows:
        for item in row["observationScores"]:
            if item["top1Score"] is None:
                continue
            name = ("unknownPerson" if row["groundTruthType"] == "unknown"
                    else "genuine" if item["top1MatchesGroundTruth"] else "impostor")
            groups[name].append((row, item))
    result = {name: {
        "observationCount": len(group),
        **{metric: distribution(
            item.get(key) if key in item else row.get(key)
            for row, item in group)
           for metric, key in (("top1", "top1Score"), ("top2", "top2Score"),
                               ("margin", "candidateMargin"),
                               ("quality", "faceQuality"),
                               ("continuity", "continuityScore"))},
    } for name, group in groups.items()}
    result["differentPersonCandidates"] = distribution(
        score for row in rows if row["groundTruthType"] == "known"
        for item in row["observationScores"]
        for score, token in ((item.get("top1Score"), item.get("top1Token")),
                             (item.get("top2Score"), item.get("top2Token")))
        if score is not None and token != row["groundTruthToken"]
    )
    return result


def roc_points(groups: dict) -> list[dict]:
    genuine = [row["top1Score"] for row in groups["genuine"]]
    negative = [row["top1Score"] for row in
                groups["impostor"] + groups["unknownPerson"]]
    if len(genuine) < 30 or len(negative) < 30:
        return []
    thresholds = sorted({round(value, 3) for value in genuine + negative})
    return [{"threshold": threshold,
             "trueAcceptRate": sum(value >= threshold for value in genuine) / len(genuine),
             "falseAcceptRate": sum(value >= threshold for value in negative) / len(negative),
             "falseRejectRate": sum(value < threshold for value in genuine) / len(genuine)}
            for threshold in thresholds]


def model_adequacy(rows: list[dict], groups: dict) -> tuple[str, str]:
    genuine = sorted(row["top1Score"] for row in groups["genuine"])
    negative = sorted(row["top1Score"] for row in
                      groups["impostor"] + groups["unknownPerson"])
    participants = {row["groundTruthToken"] for row in rows
                    if row["groundTruthType"] == "known"}
    if len(genuine) < 30 or len(negative) < 30 or len(participants) < 5:
        return "INSUFFICIENT DATA", "INSUFFICIENT DATA"
    if percentile(genuine, 0.05) > percentile(negative, 0.95):
        return "CLEARLY SEPARABLE", "NO NEED"
    thresholds = sorted(set(genuine + negative))
    best_error = min((sum(value < threshold for value in genuine) / len(genuine)
                      + sum(value >= threshold for value in negative) / len(negative)) / 2
                     for threshold in thresholds)
    if best_error < 0.15:
        return "PARTIALLY OVERLAPPING", "POTENTIALLY USEFUL"
    return "POORLY SEPARABLE", "UNLIKELY TO HELP"


def analyze(rows: list[dict]) -> dict:
    rows = [validate_record(row) for row in rows]
    _require(bool(rows), "no records")
    grouped = score_groups(rows)
    flat_groups = {name: [item for row in rows for item in row["observationScores"]
                          if item["top1Score"] is not None
                          and ((name == "unknownPerson" and row["groundTruthType"] == "unknown")
                               or (name == "genuine" and row["groundTruthType"] == "known"
                                   and item["top1MatchesGroundTruth"])
                               or (name == "impostor" and row["groundTruthType"] == "known"
                                   and not item["top1MatchesGroundTruth"]))]
                   for name in ("genuine", "impostor", "unknownPerson")}
    flat_groups["impostor"] = [
        {"top1Score": score}
        for row in rows if row["groundTruthType"] == "known"
        for item in row["observationScores"]
        for score, token in ((item.get("top1Score"), item.get("top1Token")),
                             (item.get("top2Score"), item.get("top2Token")))
        if score is not None and token != row["groundTruthToken"]
    ]
    sweep = threshold_sweep(rows)
    adequacy, reasoning = model_adequacy(rows, flat_groups)
    scenarios = {name: {
        "count": len(group), "v1": policy_metrics(group, "production"),
        "v2": policy_metrics(group, "shadow"),
        "top1": distribution(row.get("top1Score") for row in group),
        "margin": distribution(row.get("candidateMargin") for row in group),
    } for name in sorted(SCENARIOS)
        if (group := [row for row in rows if row["scenario"] == name])}
    gallery_groups = defaultdict(list)
    for row in rows:
        if row.get("gallerySampleCount") is not None:
            gallery_groups[int(row["gallerySampleCount"])].append(row)
    gallery_size_summary = {
        str(size): {
            "count": len(group),
            "galleryLatency": distribution(
                row.get("galleryLoadMilliseconds") for row in group),
            "matchingLatency": distribution(
                row.get("candidateMatchingMilliseconds") for row in group),
            "totalLatency": distribution(
                row.get("totalDecisionMilliseconds") for row in group),
            "v1": policy_metrics(group, "production"),
            "v2": policy_metrics(group, "shadow"),
        } for size, group in sorted(gallery_groups.items())
    }
    confusion = {}
    for prefix in ("production", "shadow"):
        by_truth = defaultdict(Counter)
        for row in rows:
            if row["groundTruthType"] != "known":
                continue
            predicted = (row[prefix + "PredictedToken"]
                         if row[prefix + "DecisionType"] == "known"
                         else row[prefix + "DecisionType"].upper())
            by_truth[row["groundTruthToken"]][predicted] += 1
        confusion[prefix] = {truth: dict(sorted(counts.items()))
                             for truth, counts in sorted(by_truth.items())}
    confusion_rates = {
        prefix: {truth: {prediction: count / sum(counts.values())
                         for prediction, count in counts.items()}
                 for truth, counts in table.items()}
        for prefix, table in confusion.items()
    }
    wrong_cases = [{
        "policy": prefix, "sessionID": row["session"]["sessionID"],
        "eventID": row["eventID"], "trialID": row["trialID"],
        "scenario": row["scenario"], "groundTruthToken": row["groundTruthToken"],
        "predictedToken": row[prefix + "PredictedToken"],
        "top1Score": row.get("top1Score"), "top2Score": row.get("top2Score"),
        "margin": row.get("candidateMargin"), "quality": row.get("faceQuality"),
        "continuity": row.get("continuityScore"),
        "v1Decision": row["productionDecisionType"],
        "v2Decision": row["shadowDecisionType"],
        "latencyMilliseconds": row.get("totalDecisionMilliseconds"),
    } for row in rows for prefix in ("production", "shadow")
        if outcome(row, prefix) == "wrongKnown"]
    warnings = []
    known_people = {row["groundTruthToken"] for row in rows
                    if row["groundTruthType"] == "known"}
    unknown_sessions = {row["session"]["sessionID"] for row in rows
                        if row["groundTruthType"] == "unknown"}
    if len(rows) < 280 or len(known_people) < 5:
        warnings.append("Small pilot dataset: target at least 280 trials and five enrolled participants.")
    unknown_tokens = {row["groundTruthToken"] for row in rows
                      if row["groundTruthType"] == "unknown"
                      and row["groundTruthToken"] != "UNKNOWN"}
    if (sum(row["groundTruthType"] == "unknown" for row in rows) < 60
            or len(unknown_tokens) < 3):
        warnings.append("Small unknown-person sample: target at least 60 trials from three U-coded people; UNKNOWN alone cannot establish participant count.")
    if sum(row["scenario"] == "PERSON_HANDOFF" for row in rows) < 20:
        warnings.append("Small handoff sample: target at least 20 labeled sequences.")
    if any(not sweep_eligible(row) for row in rows):
        warnings.append("OTHER_GALLERY candidates are excluded from threshold sweep; complete the token map.")
    if any(row.get("gallerySampleCount") != row["session"]["expectedGallerySamples"]
           for row in rows):
        warnings.append("Observed gallery sample count differs from declared session size or is unavailable.")
    session_counts = Counter(row["session"]["sessionID"] for row in rows)
    if any(session_counts[row["session"]["sessionID"]]
           != row["session"]["plannedEvents"] for row in rows):
        warnings.append("A session has fewer or more exported decisions than its planned event count; check operator labels and recorder cap.")
    if any(row.get("faceQuality") is None or row.get("continuityScore") is None
           for row in rows):
        warnings.append("Missing quality/continuity metrics limit gate analysis.")
    warnings.append("No participant/session holdout is encoded; candidate points are exploratory.")
    return {
        "disclaimer": "CALIBRATION RESULT IS NOT A PRODUCTION APPROVAL",
        "dataset": {
            "decisionCount": len(rows), "sessionCount": len({row["session"]["sessionID"] for row in rows}),
            "enrolledParticipants": len(known_people),
            "unknownPersonDecisionCount": sum(row["groundTruthType"] == "unknown" for row in rows),
            "unknownParticipants": len({row["groundTruthToken"] for row in rows
                                        if row["groundTruthType"] == "unknown"
                                        and row["groundTruthToken"] != "UNKNOWN"}),
            "unknownSessions": len(unknown_sessions),
            "handoffDecisionCount": sum(row["scenario"] == "PERSON_HANDOFF" for row in rows),
            "sweepEligibleCount": sum(sweep_eligible(row) for row in rows),
            "gallerySampleCounts": sorted({row["gallerySampleCount"] for row in rows
                                           if row.get("gallerySampleCount") is not None}),
        },
        "sessions": sorted({row["session"]["sessionID"]: row["session"]
                            for row in rows}.values(), key=lambda item: item["sessionID"]),
        "v1": policy_metrics(rows, "production"),
        "v2": policy_metrics(rows, "shadow"),
        "disagreements": dict(sorted(Counter(row["disagreement"] for row in rows).items())),
        "scoreDistributions": grouped,
        "qualityBuckets": bucket_analysis(rows, "faceQuality"),
        "continuityBuckets": bucket_analysis(rows, "continuityScore"),
        "signalAssessment": {
            "quality": signal_assessment(rows, "faceQuality"),
            "continuity": signal_assessment(rows, "continuityScore"),
        },
        "scenarioSummary": scenarios,
        "gallerySizeSummary": gallery_size_summary,
        "confusion": confusion,
        "confusionRates": confusion_rates,
        "wrongKnownCases": wrong_cases,
        "latency": {name: distribution(row.get(field) for row in rows)
                    for name, field in STAGES.items()},
        "thresholdSweep": sweep,
        "operatingPoints": operating_points(sweep),
        "scoreOnlyDetectionCurve": roc_points(flat_groups),
        "modelAdequacy": adequacy,
        "reasoningReadiness": reasoning,
        "warnings": warnings,
    }


def _csv(path: Path, rows: list[dict], fields: list[str]) -> None:
    with path.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=fields, extrasaction="ignore")
        writer.writeheader()
        writer.writerows(rows)


def _format(value) -> str:
    if value is None:
        return "N/A"
    if isinstance(value, float):
        return f"{value:.3f}"
    return str(value)


def _percent(value) -> str:
    return "N/A" if value is None else f"{value:.1%}"


def markdown_report(summary: dict) -> str:
    dataset = summary["dataset"]
    lines = ["# Lumi Recognition Calibration Report", "",
             "**CALIBRATION RESULT IS NOT A PRODUCTION APPROVAL.**", ""]
    def section(title: str, body: list[str]) -> None:
        lines.extend([f"## {title}", "", *body, ""])
    def distribution_table(group: dict) -> list[str]:
        columns = ("count", "mean", "median", "standardDeviation", "minimum",
                   "maximum", "p05", "p25", "p50", "p75", "p95")
        result = ["| Metric | " + " | ".join(columns) + " |",
                  "| --- | " + " | ".join("---" for _ in columns) + " |"]
        for name in ("top1", "top2", "margin", "quality", "continuity"):
            stats = group[name]
            result.append("| " + name + " | "
                          + " | ".join(_format(stats[key]) for key in columns) + " |")
        return result
    section("1. Dataset Overview", [
        f"Decisions: {dataset['decisionCount']}; sessions: {dataset['sessionCount']}; "
        f"enrolled tokens: {dataset['enrolledParticipants']}; unknown decisions: "
        f"{dataset['unknownPersonDecisionCount']}; handoff decisions: "
        f"{dataset['handoffDecisionCount']}.",
        f"Sweep-eligible decisions: {dataset['sweepEligibleCount']}.",
    ])
    section("2. Device / Build / Model", [
        f"- {item['sessionID']}: {item['deviceModel']} / {item['osVersion']}; "
        f"app {item['appVersion']} ({item['buildNumber']}); {item['modelIdentifier']}; "
        f"expected gallery samples {item['expectedGallerySamples']}"
        for item in summary["sessions"]])
    section("3. Overall Results", [
        f"V1: {summary['v1']['correctKnown']} correct Known, "
        f"{summary['v1']['wrongKnown']} wrong Known, {summary['v1']['unknown']} Unknown.",
        f"V2: {summary['v2']['correctKnown']} correct Known, "
        f"{summary['v2']['wrongKnown']} wrong Known, "
        f"{summary['v2']['ambiguous']} Ambiguous, {summary['v2']['unknown']} Unknown.",
        "Wrong-Known rate uses all decisions; unknown-person false accept rate uses "
        "only Unknown ground-truth decisions; missed personalization uses enrolled decisions.",
    ])
    for number, label, key in ((4, "Genuine Match Distribution", "genuine"),
                               (5, "Impostor Match Distribution", "impostor"),
                               (6, "Unknown-Person Distribution", "unknownPerson")):
        item = summary["scoreDistributions"][key]
        section(f"{number}. {label}", [
            f"Observation count: {item['observationCount']}.",
            *distribution_table(item),
            *(["Different-person candidate scores include non-truth Top1 and Top2 from enrolled trials: "
               f"n={summary['scoreDistributions']['differentPersonCandidates']['count']}, "
               f"median={_format(summary['scoreDistributions']['differentPersonCandidates']['median'])}, "
               f"P05={_format(summary['scoreDistributions']['differentPersonCandidates']['p05'])}, "
               f"P95={_format(summary['scoreDistributions']['differentPersonCandidates']['p95'])}. "
               "This is not a full pairwise gallery distribution."] if key == "impostor" else []),
        ])
    section("7. Margin Analysis", [
        f"Genuine margin median: {_format(summary['scoreDistributions']['genuine']['margin']['median'])}; "
        f"impostor: {_format(summary['scoreDistributions']['impostor']['margin']['median'])}; "
        f"unknown person: {_format(summary['scoreDistributions']['unknownPerson']['margin']['median'])}.",
        f"Score-only detection curve points: {len(summary['scoreOnlyDetectionCurve'])}. "
        "When present, true/false accept and false reject rates are candidate-level; "
        "the full curve is in recognition_calibration_summary.json. Ambiguous remains a "
        "separate decision and is not forced into this binary curve.",
    ])
    for number, title, field in ((8, "Face Quality Analysis", "qualityBuckets"),
                                 (9, "Continuity Analysis", "continuityBuckets")):
        section(f"{number}. {title}", [
            f"- {name}: n={item['count']}; V2 correct={item['v2']['correctKnown']}, "
            f"wrong={item['v2']['wrongKnown']}, ambiguous={item['v2']['ambiguous']}, "
            f"unknown={item['v2']['unknown']}; Top1 median={_format(item['top1']['median'])}"
            for name, item in summary[field].items()
        ] + [f"Pilot signal assessment: "
             f"{summary['signalAssessment']['quality' if field == 'qualityBuckets' else 'continuity']['status']}."
             ] + (["Handoff must be interpreted separately from these pooled bins."]
                  if field == "continuityBuckets" else []))
    section("10. Scenario Analysis", [
        f"- {name}: n={item['count']}; V1 wrong={item['v1']['wrongKnown']}; "
        f"V2 wrong={item['v2']['wrongKnown']}; V2 ambiguous={item['v2']['ambiguous']}"
        for name, item in summary["scenarioSummary"].items()])
    section("11. Wrong-Known Cases", [
        f"{len(summary['wrongKnownCases'])} policy-event rows in wrong_known_cases.csv; "
        "review every row against consented trial notes before causal conclusions."])
    section("12. V1 vs V2", [
        *[f"- {name}: {count}" for name, count in summary["disagreements"].items()],
        "Confusion uses experiment tokens only; OTHER_GALLERY is an unmapped identity.",
        *[f"- {policy} truth {truth}: "
          + ", ".join(
              f"{prediction}={count} ({summary['confusionRates'][policy][truth][prediction]:.1%})"
              for prediction, count in counts.items())
          for policy, table in summary["confusion"].items()
          for truth, counts in table.items()],
    ])
    section("13. Latency", [
        f"- {name}: n={item['count']}, P50={_format(item['p50'])} ms, "
        f"P90={_format(item['p90'])} ms, P95={_format(item['p95'])} ms, "
        f"max={_format(item['maximum'])} ms"
        for name, item in summary["latency"].items()]
        + [f"Gallery samples {size}: n={item['count']}, "
           f"gallery P50={_format(item['galleryLatency']['p50'])} ms, "
           f"matching P50={_format(item['matchingLatency']['p50'])} ms, "
           f"total P50={_format(item['totalLatency']['p50'])} ms"
           for size, item in summary["gallerySizeSummary"].items()])
    section("14. Candidate Operating Points", [
        *[f"- {point['label']}: score≥{point['minimumKnownScore']}, "
          f"margin≥{point['minimumCandidateMargin']}, "
          f"quality≥{point['minimumFaceQuality']}, "
          f"continuity≥{point['minimumContinuity']}; "
          f"correct={point['correctKnown']}, wrong={point['wrongKnown']}, "
          f"ambiguous={point['ambiguous']}, unknown={point['unknown']}; "
          f"Correct Known %={_percent(point['correctKnownRate'])}, "
          f"Wrong Known %={_percent(point['wrongKnownRate'])}, "
          f"Ambiguous %={_percent(point['ambiguousRate'])}, "
          f"Unknown %={_percent(point['unknownRate'])}"
          for point in summary["operatingPoints"]],
        "These are illustrative observed-data points, not optimized or approved thresholds.",
    ])
    section("15. Limitations", [
        *[f"- {warning}" for warning in summary["warnings"]],
        "Observations within one decision and decisions from one participant are correlated; "
        "frame counts are not independent participant counts.",
        "The score-only detection curve treats Known-versus-not-known as binary and "
        "does not represent V2 Ambiguous. No curve is emitted below 30 positive and "
        "30 negative observations.",
    ])
    section("16. Recommendation", [
        f"Model adequacy: **{summary['modelAdequacy']}**. "
        f"Secondary reasoning readiness: **{summary['reasoningReadiness']}**.",
        "Keep V1 authoritative and V2 shadow-only. Inspect Wrong Known first. "
        "Do not change thresholds or add Jev from this report alone.",
    ])
    section("17. Is More Data Required?", [
        "Yes." if summary["warnings"] else "Recheck a held-out participant/session set.",
        "Use separate participants and sessions for exploration versus held-out evaluation; "
        "report uncertainty before any product decision.",
    ])
    return "\n".join(lines)


def write_outputs(summary: dict, output: Path) -> None:
    output.mkdir(parents=True, exist_ok=True)
    (output / "recognition_calibration_summary.json").write_text(
        json.dumps(summary, indent=2, sort_keys=True, allow_nan=False) + "\n",
        encoding="utf-8")
    metrics = [{"policy": prefix, **summary[prefix]} for prefix in ("v1", "v2")]
    _csv(output / "recognition_calibration_summary.csv", metrics, list(metrics[0]))
    wrong_fields = ["policy", "sessionID", "eventID", "trialID", "scenario",
                    "groundTruthToken", "predictedToken", "top1Score", "top2Score",
                    "margin", "quality", "continuity", "v1Decision", "v2Decision",
                    "latencyMilliseconds"]
    _csv(output / "wrong_known_cases.csv", summary["wrongKnownCases"], wrong_fields)
    scenario_rows = [{"scenario": name, "count": item["count"],
                      "v1CorrectKnown": item["v1"]["correctKnown"],
                      "v1WrongKnown": item["v1"]["wrongKnown"],
                      "v2CorrectKnown": item["v2"]["correctKnown"],
                      "v2WrongKnown": item["v2"]["wrongKnown"],
                      "v2Ambiguous": item["v2"]["ambiguous"],
                      "v2Unknown": item["v2"]["unknown"]}
                     for name, item in summary["scenarioSummary"].items()]
    _csv(output / "scenario_summary.csv", scenario_rows,
         ["scenario", "count", "v1CorrectKnown", "v1WrongKnown",
          "v2CorrectKnown", "v2WrongKnown", "v2Ambiguous", "v2Unknown"])
    sweep_fields = (["minimumKnownScore", "minimumCandidateMargin",
                     "minimumFaceQuality", "minimumContinuity", "sampleCount",
                     "correctKnown", "wrongKnown", "ambiguous", "unknown",
                     "correctKnownRate", "wrongKnownRate", "ambiguousRate",
                     "unknownRate", "falseAcceptRateUnknown",
                     "missedPersonalizationRate"])
    _csv(output / "threshold_sweep.csv", summary["thresholdSweep"], sweep_fields)
    (output / "LUMI_RECOGNITION_CALIBRATION_REPORT.md").write_text(
        markdown_report(summary), encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("inputs", nargs="+", type=Path,
                        help="schema-2 JSONL files or directories")
    parser.add_argument("--output-dir", required=True, type=Path)
    args = parser.parse_args()
    try:
        summary = analyze(load_records(args.inputs))
        write_outputs(summary, args.output_dir)
    except (ValidationError, OSError) as error:
        parser.error(str(error))
    print(summary["disclaimer"])
    print(f"Analyzed {summary['dataset']['decisionCount']} decisions; "
          f"V1 wrong Known {summary['v1']['wrongKnown']}, "
          f"V2 wrong Known {summary['v2']['wrongKnown']}.")
    print(f"Report: {args.output_dir / 'LUMI_RECOGNITION_CALIBRATION_REPORT.md'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
