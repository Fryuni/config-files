"""Replay Nix log events through nom; its exit code alone misses parse failures."""

import json
import re
import subprocess
import sys
import threading


def replay(events):
    process = subprocess.Popen(
        [sys.argv[1], "--json"],
        text=True,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    watchdog = threading.Timer(30, process.kill)
    watchdog.start()
    # nom drops the log lines of a frame it is still printing when its input
    # closes, so keep the input open until it has echoed a trailing plain line.
    process.stdin.write("".join("@nix " + json.dumps(event) + "\n" for event in events) + "replay-end\n")
    process.stdin.flush()
    output = ""
    while "replay-end" not in output and (line := process.stdout.readline()):
        output += line
    process.stdin.close()
    output += process.stdout.read()
    code = process.wait()
    watchdog.cancel()
    output = re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", output)
    assert code == 0 and "replay-end" in output, output
    return output


def start(activity, **extra):
    return dict(action="start", id=1, level=3, text="", type=activity, **extra)


# CopySourcePath from Determinate Nix 3.23, including its named payload.
for activity in (10113, 99999):
    output = replay([
        start(
            activity,
            name="CopySourcePath",
            parent=0,
            payload={"nix.source.path": "/tmp/source.patch"},
            sid="replay",
        ),
        {"action": "stop", "id": 1},
    ])
    assert "nix-output-monitor error:" not in output, output

# Unknown results need the same tolerance, including HTTP metrics (10111).
for result_type in (10111, 99999):
    output = replay([
        start(0),
        {"action": "result", "id": 1, "type": result_type, "fields": [200]},
        {"action": "result", "id": 1, "type": 106, "fields": [10113, 1]},
        {"action": "stop", "id": 1},
    ])
    assert "nix-output-monitor error:" not in output, output

# Known build/download events must still be parsed and rendered after unknowns.
drv = sys.argv[2]
path = "/nix/store/00000000000000000000000000000000-download-replay"
output = replay([
    start(10113),
    {"action": "stop", "id": 1},
    start(105, fields=[drv, "", 1, 1]),
    {"action": "result", "id": 1, "type": 104, "fields": ["building"]},
    {"action": "result", "id": 1, "type": 101, "fields": ["build-log-replay"]},
    {"action": "stop", "id": 1},
    start(100, fields=[path, "https://cache.nixos.org", ""]),
    {"action": "stop", "id": 1},
])
assert "nix-output-monitor error:" not in output, output
assert "progress-replay" in output and "build-log-replay" in output, output
assert "Builds" in output and "Downloads" in output, output

# Tolerating new types must not suppress errors in malformed known events.
assert "nix-output-monitor error:" in replay([start(105, fields=[])])
print("PASS: new activity/results accepted, build/download progress preserved")
