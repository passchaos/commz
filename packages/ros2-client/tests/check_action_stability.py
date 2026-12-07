#!/usr/bin/env python3
"""Retain every action lifecycle attempt, including failed fault injections."""
import argparse
import hashlib
import json
import pathlib
import re
import subprocess
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
REPO = ROOT.parents[1]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--rounds", type=int, default=20)
    parser.add_argument("--output", type=pathlib.Path, required=True)
    args = parser.parse_args()
    if args.rounds <= 0:
        parser.error("--rounds must be positive")
    args.output.mkdir(parents=True, exist_ok=True)
    build = subprocess.run(
        ["zig", "build", "test-integration", "-Dtest-filter=action client", "-j1", "--verbose"],
        cwd=ROOT, capture_output=True, text=True, timeout=180,
    )
    build_log = build.stdout + build.stderr
    (args.output / "build.log").write_text(build_log)
    if build.returncode:
        raise RuntimeError(build_log)
    paths = re.findall(r"\./\.zig-cache/o/[0-9a-f]+/test\b", build_log)
    if not paths:
        raise RuntimeError("Action test executable missing from build log")
    executable = ROOT / paths[-1]
    source_paths = [ROOT / "tests/action.zig", ROOT / "tests/helpers.zig",
                    ROOT.parent / "ddsz/src/dds/writer/backpressure.zig"]
    manifest = {str(path.relative_to(REPO)): hashlib.sha256(path.read_bytes()).hexdigest()
                for path in source_paths}
    rows = []
    for index in range(args.rounds):
        seed = 0x9E3F1404 + index
        started = time.monotonic()
        try:
            result = subprocess.run(
                [str(executable), f"--seed=0x{seed:x}"], cwd=ROOT,
                capture_output=True, text=True, timeout=30,
            )
            output = result.stdout + result.stderr
            exit_code = result.returncode
        except subprocess.TimeoutExpired as error:
            output = error.stdout or ""
            if isinstance(output, bytes):
                output = output.decode(errors="replace")
            stderr = error.stderr or ""
            if isinstance(stderr, bytes):
                stderr = stderr.decode(errors="replace")
            output += stderr
            output += "\naction test timed out after 30 seconds\n"
            exit_code = 124
        name = f"run-{index:02d}-{seed:x}.log"
        (args.output / name).write_text(output)
        rows.append({"run": index, "seed": seed, "exit": exit_code,
                     "elapsed_seconds": time.monotonic() - started, "log": name})
        (args.output / "results.json").write_text(
            json.dumps({"source": manifest, "runs": rows}, indent=2) + "\n")
        print(f"action round {index + 1}: exit={exit_code}", flush=True)
    failed = sum(row["exit"] != 0 for row in rows)
    print(f"rounds={len(rows)} failures={failed}", flush=True)
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
