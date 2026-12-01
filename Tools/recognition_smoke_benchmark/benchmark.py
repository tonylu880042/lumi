"""Read-only enrollment embedding comparison. Never exports IDs or vectors."""

import argparse
import csv
import json
import math
import pathlib
import secrets
import sqlite3
import statistics
import struct


MODEL_VERSION = "sface-opencv-zoo-4.10.0-fp32"
DIMENSIONS = 128
SAMPLE_CLASS = "ENROLLMENT_CROSS_SAMPLE"


def distribution(values):
    values = sorted(values)
    if not values:
        return {"count": 0, "minimum": None, "maximum": None, "mean": None,
                "median": None, "p05": None, "p95": None}

    def percentile(fraction):
        position = (len(values) - 1) * fraction
        lower = math.floor(position)
        upper = math.ceil(position)
        return values[lower] + (values[upper] - values[lower]) * (position - lower)

    return {"count": len(values), "minimum": values[0], "maximum": values[-1],
            "mean": statistics.mean(values), "median": statistics.median(values),
            "p05": percentile(.05), "p95": percentile(.95)}


def _decode(blob):
    if not isinstance(blob, bytes) or len(blob) != DIMENSIONS * 4:
        raise ValueError("Invalid SFace embedding byte length")
    components = struct.unpack("<128f", blob)
    if not all(math.isfinite(component) for component in components):
        raise ValueError("Non-finite SFace embedding")
    magnitude = math.sqrt(sum(component * component for component in components))
    if not math.isfinite(magnitude) or magnitude == 0:
        raise ValueError("Zero or invalid SFace embedding")
    return tuple(component / magnitude for component in components), magnitude


def _similarity(left, right):
    return max(-1.0, min(1.0, sum(a * b for a, b in zip(left, right))))


def _load(database):
    if not database.is_file():
        raise FileNotFoundError("SQLite gallery file not found")
    connection = sqlite3.connect(database.as_uri() + "?mode=ro", uri=True)
    try:
        connection.execute("PRAGMA query_only=ON")
        if connection.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
            raise ValueError("SQLite copy failed integrity check")
        rows = connection.execute(
            "SELECT member_id, embedding, created_at FROM face_embeddings "
            "WHERE model_version=? ORDER BY member_id, created_at, id", (MODEL_VERSION,)
        ).fetchall()
        if not rows:
            raise ValueError("No SFace enrollment embeddings found")
        # Random experiment-local assignment; the in-memory map is never exported.
        members = sorted({row[0] for row in rows})
        secrets.SystemRandom().shuffle(members)
        tokens = {member: f"P{index:02}" for index, member in enumerate(members, 1)}
        samples = []
        for member, blob, timestamp in rows:
            vector, stored_norm = _decode(blob)
            samples.append((tokens[member], vector, timestamp, stored_norm))
        return samples
    finally:
        connection.close()


def analyze(database):
    samples = _load(pathlib.Path(database).resolve())
    tokens = sorted({sample[0] for sample in samples})
    by_token = {token: [sample for sample in samples if sample[0] == token]
                for token in tokens}
    genuine, impostor = [], []
    pairwise = []
    excluded_self_match_pairs = 0
    for i, left in enumerate(samples):
        for right in samples[i + 1:]:  # Excludes the same stored row by construction.
            if left[1] == right[1]:
                excluded_self_match_pairs += 1
                continue  # A duplicate vector in another row is still a self-match.
            score = _similarity(left[1], right[1])
            (genuine if left[0] == right[0] else impostor).append(score)
            pairwise.append((left[0], right[0], score))

    matrix = []
    per_identity = []
    for left in tokens:
        own = [score for a, b, score in pairwise if a == b == left]
        other = [(b if a == left else a, score) for a, b, score in pairwise
                 if (a == left) != (b == left)]
        nearest = max(other, key=lambda pair: pair[1]) if other else None
        per_identity.append({"token": left, "sampleCount": len(by_token[left]),
                             "samePerson": distribution(own),
                             "nearestImpostorToken": nearest[0] if nearest else None,
                             "nearestImpostorScore": nearest[1] if nearest else None,
                             "differentPersonMaximum": nearest[1] if nearest else None})
        for right in tokens:
            scores = [score for a, b, score in pairwise
                      if (a == left and b == right) or (a == right and b == left)]
            matrix.append({"rowToken": left, "columnToken": right,
                           "relationship": "genuine" if left == right else "impostor",
                           **distribution(scores)})

    leave_one_out = []
    excluded_self_match_queries = 0
    for index, (truth, query, _, _) in enumerate(samples):
        if len(by_token[truth]) < 2:
            continue
        gallery = [sample for offset, sample in enumerate(samples) if offset != index]
        if any(candidate[1] == query for candidate in gallery):
            excluded_self_match_queries += 1
            continue
        ranked = sorted(
            ((token, max(_similarity(query, candidate[1]) for candidate in gallery
                         if candidate[0] == token)) for token in tokens
             if any(candidate[0] == token for candidate in gallery)),
            key=lambda pair: (-pair[1], pair[0]),
        )
        top1, top2 = ranked[0], ranked[1] if len(ranked) > 1 else None
        leave_one_out.append({"queryToken": truth, "predictedToken": top1[0],
                              "correct": top1[0] == truth, "top1Score": top1[1],
                              "top2Score": top2[1] if top2 else None,
                              "margin": top1[1] - top2[1] if top2 else None,
                              "gallerySampleCount": len(gallery),
                              "sampleClass": SAMPLE_CLASS})

    sweep = []
    for minimum_score in (.65, .70, .75):
        for minimum_margin in (.15, .20, .25):
            accepted = [row for row in leave_one_out
                        if row["top1Score"] >= minimum_score
                        and (row["margin"] is None or row["margin"] >= minimum_margin)]
            sweep.append({"minimumScore": minimum_score, "minimumMargin": minimum_margin,
                          "acceptedCorrect": sum(row["correct"] for row in accepted),
                          "acceptedWrong": sum(not row["correct"] for row in accepted),
                          "abstained": len(leave_one_out) - len(accepted),
                          "scope": "single-enrollment-query-score-gates-only"})
    gap = min(genuine) - max(impostor) if genuine and impostor else None
    return {
        "label": "DEVELOPMENT SMOKE BENCHMARK ONLY",
        "benchmarkLevel": 1, "modelVersion": MODEL_VERSION,
        "identityCount": len(tokens), "sampleCount": len(samples),
        "embeddingDimensions": DIMENSIONS, "embeddingFormat": "128 little-endian Float32",
        "distinctEmbeddingCount": len({sample[1] for sample in samples}),
        "excludedSelfMatchPairCount": excluded_self_match_pairs,
        "excludedSelfMatchQueryCount": excluded_self_match_queries,
        "storedL2NormMinimum": min(sample[3] for sample in samples),
        "storedL2NormMaximum": max(sample[3] for sample in samples),
        "galleryRevision": None,
        "samplesPerIdentity": {token: len(by_token[token]) for token in tokens},
        "distinctTimestampCountPerIdentity": {token: len({row[2] for row in by_token[token]})
                                              for token in tokens},
        "genuineDistribution": distribution(genuine),
        "impostorDistribution": distribution(impostor),
        "separationGap": gap, "pairwiseMatrix": matrix, "perIdentity": per_identity,
        "leaveOneOut": leave_one_out,
        "leaveOneOutCorrect": sum(row["correct"] for row in leave_one_out),
        "leaveOneOutWrong": sum(not row["correct"] for row in leave_one_out),
        "leaveOneOutTop1Distribution": distribution([row["top1Score"] for row in leave_one_out]),
        "leaveOneOutTop2Distribution": distribution([row["top2Score"] for row in leave_one_out
                                                        if row["top2Score"] is not None]),
        "leaveOneOutMarginDistribution": distribution([row["margin"] for row in leave_one_out
                                                      if row["margin"] is not None]),
        "thresholdSmokeSweep": sweep,
        "v1V2Comparison": None,
        "unavailableEvidence": ["camera frames", "quality", "pose", "lighting", "continuity",
                                "true unknown people", "device latency", "recognition sequences"],
    }


def _csv(path, rows, fields):
    with path.open("w", newline="", encoding="utf-8") as file:
        writer = csv.DictWriter(file, fieldnames=fields, extrasaction="ignore")
        writer.writeheader()
        writer.writerows(rows)


def write_outputs(result, output_directory):
    output_directory = pathlib.Path(output_directory)
    output_directory.mkdir(parents=True, exist_ok=True)
    (output_directory / "recognition_smoke_summary.json").write_text(
        json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    _csv(output_directory / "pairwise_similarity.csv", result["pairwiseMatrix"],
         ["rowToken", "columnToken", "relationship", "count", "minimum", "maximum",
          "mean", "median", "p05", "p95"])
    _csv(output_directory / "leave_one_out_results.csv", result["leaveOneOut"],
         ["queryToken", "predictedToken", "correct", "top1Score", "top2Score", "margin",
          "gallerySampleCount", "sampleClass"])
    _csv(output_directory / "wrong_match_cases.csv",
         [row for row in result["leaveOneOut"] if not row["correct"]],
         ["queryToken", "predictedToken", "top1Score", "top2Score", "margin", "sampleClass"])
    (output_directory / "LUMI_RECOGNITION_SMOKE_REPORT.md").write_text(
        render_report(result), encoding="utf-8")


def render_report(result):
    def number(value):
        return "N/A" if value is None else f"{value:.4f}"

    genuine, impostor = result["genuineDistribution"], result["impostorDistribution"]
    baseline = next(row for row in result["thresholdSmokeSweep"]
                    if row["minimumScore"] == .70 and row["minimumMargin"] == .20)
    people = ", ".join(f"{token}: {count}" for token, count
                       in result["samplesPerIdentity"].items())
    lines = [
        "# Lumi recognition enrollment smoke benchmark", "",
        "**DEVELOPMENT SMOKE BENCHMARK ONLY — NOT PRODUCTION THRESHOLD APPROVAL.**", "",
        "## Dataset inspection and level", "",
        f"Level 1: {result['identityCount']} identities, {result['sampleCount']} stored SFace embeddings, "
        f"{result['embeddingDimensions']} dimensions, {result['embeddingFormat']}; {people}.",
        "The Live Debug app stores `Application Support/Lumi/IdentityCalibration.sqlite` in its app container. `face_embeddings` has `id`, `member_id`, `model_version`, `embedding` and `created_at`; `local_member_profiles` holds spoken labels and consent/completion times, and is not exported.",
        "The gallery stores enrollment embeddings and timestamps, not reusable images or recognition sequences. No persistent gallery revision is stored; the runtime's SQLite data-version signal is connection-local.",
        f"{result['distinctEmbeddingCount']} distinct embedding BLOBs; stored L2 norms {number(result['storedL2NormMinimum'])}–{number(result['storedL2NormMaximum'])} (approximately normalized).",
        "Distinct enrollment timestamps by token: " + ", ".join(
            f"{token}: {count}" for token, count
            in result["distinctTimestampCountPerIdentity"].items())
        + ". Conversational enrollment records completion time for each sample, not individual frame time; separate records do not prove independent capture conditions.", "",
        "## Self-match warning", "",
        f"No query is compared with its identical stored row. Duplicate vectors in separate rows are also excluded ({result['excludedSelfMatchPairCount']} pairs; {result['excludedSelfMatchQueryCount']} leave-one-out queries). Pairwise genuine results compare different enrollment records; leave-one-out removes the query row from the temporary in-memory gallery. These are ENROLLMENT_CROSS_SAMPLE, not HELD_OUT_SAMPLE or live recognition trials.", "",
        "## Genuine and impostor distributions", "",
        "| Distribution | Count | Min | Max | Mean | Median | P05 | P95 |", "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for label, group in (("Genuine", genuine), ("Impostor", impostor)):
        lines.append(f"| {label} | {group['count']} | {number(group['minimum'])} | {number(group['maximum'])} | {number(group['mean'])} | {number(group['median'])} | {number(group['p05'])} | {number(group['p95'])} |")
    lines += ["", f"Minimum genuine minus maximum impostor: **{number(result['separationGap'])}**.", "",
              "## Pairwise separation", "", "Each cell is the mean cosine of distinct enrollment sample pairs. Diagonal cells exclude self-comparisons.", "",
              "| | " + " | ".join(result["samplesPerIdentity"]) + " |",
              "| --- | " + " | ".join("---:" for _ in result["samplesPerIdentity"]) + " |"]
    for token in result["samplesPerIdentity"]:
        cells = [number(next(row["mean"] for row in result["pairwiseMatrix"]
                             if row["rowToken"] == token and row["columnToken"] == other))
                 for other in result["samplesPerIdentity"]]
        lines.append("| " + token + " | " + " | ".join(cells) + " |")
    lines += ["", "Per-identity same-person range and nearest impostor:", "",
              "| Token | Same min | Same mean | Same max | Nearest impostor | Impostor max |",
              "| --- | ---: | ---: | ---: | --- | ---: |"]
    for row in result["perIdentity"]:
        same = row["samePerson"]
        lines.append(f"| {row['token']} | {number(same['minimum'])} | {number(same['mean'])} | "
                     f"{number(same['maximum'])} | {row['nearestImpostorToken'] or 'N/A'} | "
                     f"{number(row['nearestImpostorScore'])} |")
    lines += ["", "## Leave-one-sample-out and margin", "",
              f"{result['leaveOneOutCorrect']} correct Top-1; {result['leaveOneOutWrong']} wrong Top-1 among {len(result['leaveOneOut'])} cross-enrollment queries. This is **not** a real-world recognition accuracy estimate.",
              f"Top-1 median {number(result['leaveOneOutTop1Distribution']['median'])}; Top-2 median {number(result['leaveOneOutTop2Distribution']['median'])}; margin median {number(result['leaveOneOutMarginDistribution']['median'])}.", "",
              "## V1/V2 comparison", "", "Unavailable: no three-frame recognition observations, face quality or continuity were stored. A single held-out enrollment vector is not a valid replay of either decision engine.", "",
              "## 0.70 / 0.20 smoke assessment", "",
              f"Applying **only** score ≥ 0.70 and inter-member margin ≥ 0.20 to leave-one-out rankings: {baseline['acceptedCorrect']} correct accepted, {baseline['acceptedWrong']} wrong accepted, {baseline['abstained']} abstained. The actual V1 three-observation rule and V2 quality/continuity policy were not replayed. Nearby gates are in the JSON summary.", "",
              "## Failure cases", "",
              f"{result['leaveOneOutWrong']} wrong Top-1 enrollment cross-sample comparisons; see `wrong_match_cases.csv` for token-only details. A wrong Top-1 is not necessarily a wrong personalized greeting.", "",
              "## Dataset limitations and physical iPad work", "",
              "Four enrolled identities and samples from enrollment sessions cannot test true unknown visitors, camera detection/crop/orientation, distance, pose, lighting, blur, physical-device latency, temporal continuity, handoff, or actual wrong-greeting risk. Continue the consented Phase 4 live iPad protocol with enrolled and non-enrolled participants.", "",
              "## Recommendation", "",
              "Treat any separation here as evidence only about this tiny enrollment gallery. Do not change V1/V2 thresholds or user-visible behavior. Collect independent recognition trials before approving a threshold or model decision.", ""]
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--database", required=True, type=pathlib.Path)
    parser.add_argument("--output-dir", required=True, type=pathlib.Path)
    args = parser.parse_args()
    result = analyze(args.database)
    write_outputs(result, args.output_dir)
    gap = "N/A" if result["separationGap"] is None else f"{result['separationGap']:.4f}"
    print(f"Level 1: {result['identityCount']} identities, {result['sampleCount']} embeddings; "
          f"genuine/impostor gap {gap}; "
          f"leave-one-out {result['leaveOneOutCorrect']}/{len(result['leaveOneOut'])} "
          "enrollment cross-sample Top-1 correct. DEVELOPMENT SMOKE BENCHMARK ONLY.")


if __name__ == "__main__":
    main()
