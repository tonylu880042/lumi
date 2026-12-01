"""Launch the installed Debug-Live app for one independent live-query batch."""

import argparse
import datetime
import json
import os
import pathlib
import subprocess

from .live_capture_setup import gallery_participants, load_local_map


BUNDLE_ID = "com.curves.lumi.live"


def launch_environment(token_map, token, count, gallery_size, session_id):
    if token not in token_map or not 1 <= count <= 100:
        raise ValueError("Choose a mapped P01-P04 token and 1-100 queries")
    identity_map = ",".join(f"{key}={token_map[key]}" for key in sorted(token_map))
    settings = {
        "LUMI_VALIDATION_ENABLED": "1",
        "LUMI_VALIDATION_SESSION_ID": session_id,
        "LUMI_VALIDATION_TRIAL_ID": "run-" + session_id.removeprefix("session-"),
        "LUMI_VALIDATION_SCENARIO": "FRONT_NORMAL",
        "LUMI_VALIDATION_GROUND_TRUTH_TOKEN": token,
        "LUMI_VALIDATION_IDENTITY_MAP": identity_map,
        "LUMI_VALIDATION_EXPECTED_GALLERY_SAMPLES": str(gallery_size),
        "LUMI_VALIDATION_PLANNED_EVENTS": str(count),
        "LUMI_LIVE_QUERY_CAPTURE_ENABLED": "1",
        "LUMI_LIVE_QUERY_TARGET_VALID_QUERIES": str(count),
    }
    return {"DEVICECTL_CHILD_" + key: value for key, value in settings.items()}


def append_session(path, session_id, token, count):
    path = pathlib.Path(path)
    if path.exists():
        if path.stat().st_mode & 0o077:
            raise ValueError("Session manifest must have mode 0600")
        state = json.loads(path.read_text(encoding="utf-8"))
    else:
        state = {"schemaVersion": 1, "sessions": []}
    if state.get("schemaVersion") != 1 or not isinstance(state.get("sessions"), list):
        raise ValueError("Invalid session manifest")
    state["sessions"].append({"sessionID": session_id, "token": token,
                              "target": count})
    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC
    descriptor = os.open(path, flags, 0o600)
    with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
        json.dump(state, stream, sort_keys=True)
        stream.write("\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gallery", type=pathlib.Path, required=True)
    parser.add_argument("--map", type=pathlib.Path, required=True)
    parser.add_argument("--token", choices=["P01", "P02", "P03", "P04"], required=True)
    parser.add_argument("--count", type=int, default=10)
    parser.add_argument("--device", required=True)
    parser.add_argument("--sessions-file", type=pathlib.Path, required=True)
    args = parser.parse_args()
    gallery = gallery_participants(args.gallery)
    tokens = load_local_map(args.map, gallery)
    session_id = "session-" + datetime.datetime.now(
        datetime.timezone.utc).strftime("%Y%m%d%H%M%S%f")
    environment = os.environ.copy()
    environment.update(launch_environment(
        tokens, args.token, args.count, sum(row[1] for row in gallery), session_id
    ))
    subprocess.run(
        ["xcrun", "devicectl", "device", "process", "launch", "--terminate-existing",
         "--device", args.device, BUNDLE_ID],
        env=environment, check=True, stdout=subprocess.DEVNULL,
    )
    append_session(args.sessions_file, session_id, args.token, args.count)
    print(f"{BUNDLE_ID}: {args.token} FRONT_NORMAL × {args.count} armed; "
          f"session {session_id}")
    print("Watch for LIVE-QUERY-CAPTURE-ARMED; enter/leave until "
          "LIVE-QUERY-CAPTURE-COMPLETE.")


if __name__ == "__main__":
    main()
