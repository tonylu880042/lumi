"""Local-only participant assignment for real camera trials.

This file reads a copied Debug-Live gallery. Its map contains member IDs and
must remain on the developer Mac; it is never an analysis export.
"""

import argparse
import datetime
import json
import os
import pathlib
import sqlite3
from zoneinfo import ZoneInfo

from .benchmark import MODEL_VERSION


def gallery_participants(database):
    path = pathlib.Path(database).resolve()
    if not path.is_file():
        raise FileNotFoundError("Copied SQLite gallery not found")
    db = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)
    try:
        db.execute("PRAGMA query_only=ON")
        if db.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
            raise ValueError("Copied gallery failed integrity check")
        rows = db.execute(
            "SELECT e.member_id, COUNT(*), p.spoken_label "
            "FROM face_embeddings e LEFT JOIN local_member_profiles p "
            "ON p.member_id=e.member_id WHERE e.model_version=? "
            "GROUP BY e.member_id ORDER BY e.member_id", (MODEL_VERSION,)
        ).fetchall()
        if not rows:
            raise ValueError("No SFace enrollment rows")
        return rows
    finally:
        db.close()


def gallery_enrollment_times(database):
    path = pathlib.Path(database).resolve()
    db = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)
    try:
        db.execute("PRAGMA query_only=ON")
        return dict(db.execute(
            "SELECT member_id, MIN(created_at) FROM face_embeddings "
            "WHERE model_version=? GROUP BY member_id", (MODEL_VERSION,)
        ).fetchall())
    finally:
        db.close()


def has_duplicate_labels(participants):
    labels = [(label or "").strip().casefold() for _, _, label in participants]
    return len(set(labels)) != len(labels)


def participant_display_lines(participants, enrollment_times):
    lines = []
    for index, (member, count, label) in enumerate(participants, 1):
        timestamp = enrollment_times.get(member)
        enrolled = (datetime.datetime.fromtimestamp(
            timestamp, ZoneInfo("Asia/Taipei")
        ).strftime("%Y-%m-%d %H:%M") if timestamp is not None else "unavailable")
        lines.append(f"{index}. {label or '[no spoken label]'} "
                     f"({count} samples; enrolled {enrolled} Taiwan time)")
    return lines


def assign_tokens(participants, order):
    if len(participants) != 4:
        raise ValueError("First live smoke requires exactly four enrolled identities")
    if sorted(order) != list(range(1, len(participants) + 1)):
        raise ValueError("Choose each participant number exactly once")
    return {f"P{position:02}": participants[number - 1][0]
            for position, number in enumerate(order, 1)}


def save_local_map(destination, token_map):
    path = pathlib.Path(destination).resolve()
    path.parent.mkdir(parents=True, exist_ok=True)
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    descriptor = os.open(path, flags, 0o600)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
            json.dump({"schemaVersion": 1, "tokens": token_map}, stream,
                      sort_keys=True)
            stream.write("\n")
    except BaseException:
        path.unlink(missing_ok=True)
        raise
    return path


def load_local_map(path, gallery):
    location = pathlib.Path(path)
    if location.stat().st_mode & 0o077:
        raise ValueError("Local participant map must have mode 0600")
    data = json.loads(location.read_text(encoding="utf-8"))
    tokens = data.get("tokens")
    if (data.get("schemaVersion") != 1 or not isinstance(tokens, dict)
            or set(tokens) != {"P01", "P02", "P03", "P04"}
            or len(set(tokens.values())) != 4
            or set(tokens.values()) != {row[0] for row in gallery}):
        raise ValueError("Local map does not match the copied four-person gallery")
    if any(not isinstance(value, str) or not value or "," in value or "=" in value
           for value in tokens.values()):
        raise ValueError("Invalid gallery member identifier")
    return tokens


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gallery", type=pathlib.Path, required=True)
    parser.add_argument("--output", type=pathlib.Path, required=True)
    args = parser.parse_args()
    participants = gallery_participants(args.gallery)
    if len(participants) != 4:
        raise ValueError("Expected four enrolled identities for this first run")
    print("Select people by their local enrollment labels; nothing here is exported.")
    for line in participant_display_lines(
        participants, gallery_enrollment_times(args.gallery)
    ):
        print(line)
    if has_duplicate_labels(participants):
        print("Duplicate labels found. Confirm the person's enrollment date "
              "before assigning a ground-truth token; do not guess from a "
              "recognition prediction.")
    selected = input("Numbers for P01,P02,P03,P04 (example 3,1,4,2): ")
    try:
        order = [int(part.strip()) for part in selected.split(",")]
    except ValueError as error:
        raise ValueError("Enter four comma-separated participant numbers") from error
    mapping = assign_tokens(participants, order)
    save_local_map(args.output, mapping)
    print(f"Local-only participant map saved at {args.output} (mode 0600).")


if __name__ == "__main__":
    main()
