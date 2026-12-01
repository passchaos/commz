#!/usr/bin/env python3
"""Checked ddsz vs RustDDS comparison using benchmark.py's run_pair gates.

RustDDS is driven through bench/protocol/rustdds (a small adapter that mirrors
the ddsz adapter's frame, roles and JSON accounting). Both engines are paired
with themselves, with the same CPUs, payloads, QoS, end markers and payload
validation as the FastDDS/Cyclone checked comparison.
"""
import json
import os
import pathlib
import subprocess
import sys
import time

ROOT = pathlib.Path("/nav_env/project-z/ddsz")
RUSTDDS_SRC = pathlib.Path("/nav_env/Work/rustdds")
RUSTDDS_TARGET = pathlib.Path("/tmp/ddsz-rustdds-target")
RUSTDDS_BIN = RUSTDDS_TARGET / "release" / "rustdds-protocol"

sys.path.insert(0, str(ROOT / "bench" / "protocol"))
import benchmark  # noqa: E402


def build_rustdds():
    if RUSTDDS_BIN.exists():
        return
    subprocess.run(
        ["cargo", "build", "--release"],
        cwd=ROOT / "bench" / "protocol" / "rustdds",
        check=True,
        env={**os.environ, "CARGO_TARGET_DIR": str(RUSTDDS_TARGET)},
    )


def revision(path):
    try:
        return subprocess.check_output(
            ["git", "-C", str(path), "rev-parse", "HEAD"], text=True
        ).strip()
    except subprocess.CalledProcessError:
        return None


def main():
    build_rustdds()
    programs = {
        "ddsz": ROOT / "zig-out/bin/ddsz-protocol-bench",
        "rustdds": RUSTDDS_BIN,
    }
    cpus = (12, 13)
    output = ROOT / "bench/protocol/evidence/rustdds-comparison.json"
    logs = output.with_suffix(".logs")
    logs.mkdir(parents=True, exist_ok=True)
    count = 50000
    latency_count = 2000
    repeats = 2
    manifest = {
        "date": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "cpus": list(cpus),
        "load": os.getloadavg(),
        "ddsz_revision": revision(ROOT),
        "rustdds_revision": revision(RUSTDDS_SRC),
        "rustdds_version": "0.14.3",
        "count": count,
        "latency_count": latency_count,
        "warmup": 500,
        "repeats": repeats,
        "transport": "UDP loopback; RustDDS same-host loopback enabled",
        "notes": "Both engines are paired with themselves; the RustDDS adapter "
        "uses its serde CDR little-endian path and batched take(max_samples).",
    }
    rows = []
    failures = []

    def save():
        output.write_text(
            json.dumps({"manifest": manifest, "runs": rows, "failures": failures}, indent=2)
            + "\n"
        )

    engines = list(programs)
    for repeat in range(repeats):
        order = engines[repeat % len(engines):] + engines[: repeat % len(engines)]
        for payload in (256, 1024, 4096):
            for reliable in (False, True):
                for batched in (False, True):
                    for engine in order:
                        try:
                            row = benchmark.run_pair(
                                programs,
                                engine,
                                engine,
                                "pub",
                                205,
                                count,
                                payload,
                                reliable,
                                batched,
                                cpus,
                                logs,
                                timeout=60,
                                tag=f"r{repeat}",
                            )
                            row["repeat"] = repeat
                            rows.append(row)
                            print(json.dumps(row), flush=True)
                        except Exception as error:
                            failure = {
                                "tx": engine,
                                "rx": engine,
                                "workload": "pub",
                                "payload": payload,
                                "reliable": reliable,
                                "batched": batched,
                                "repeat": repeat,
                                "error": str(error)[:2000],
                            }
                            failures.append(failure)
                            print(json.dumps({"failed": failure}), flush=True)
                        save()
        for reliable in (False, True):
            for engine in order:
                try:
                    row = benchmark.run_pair(
                        programs,
                        engine,
                        engine,
                        "ping",
                        205,
                        latency_count,
                        256,
                        reliable,
                        False,
                        cpus,
                        logs,
                        timeout=60,
                        tag=f"r{repeat}",
                    )
                    row["repeat"] = repeat
                    rows.append(row)
                    print(json.dumps(row), flush=True)
                except Exception as error:
                    failure = {
                        "tx": engine,
                        "rx": engine,
                        "workload": "ping",
                        "payload": 256,
                        "reliable": reliable,
                        "batched": False,
                        "repeat": repeat,
                        "error": str(error)[:2000],
                    }
                    failures.append(failure)
                    print(json.dumps({"failed": failure}), flush=True)
                save()
    save()
    if failures:
        print(f"{len(failures)} cases failed", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
