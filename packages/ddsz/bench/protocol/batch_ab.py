#!/usr/bin/env python3
"""Checked before/after SHM batches with identical settings and retained logs."""
import argparse
import hashlib
import json
import os
import pathlib
import platform
import subprocess
import tempfile
import time

from benchmark import ROOT, build_info, run_pair


def fingerprint(root):
    return {
        str(path.relative_to(root)): hashlib.sha256(path.read_bytes()).hexdigest()
        for folder in ("src", "bench/protocol")
        for path in sorted((root / folder).rglob("*.zig"))
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=pathlib.Path, required=True,
                        help="commz reference tree with its protocol adapter built")
    parser.add_argument("--before-revision", required=True)
    parser.add_argument("--output", type=pathlib.Path, required=True)
    parser.add_argument("--repeats", type=int, default=3)
    parser.add_argument("--count", type=int, default=1000)
    parser.add_argument("--payload", type=int, default=65536)
    parser.add_argument("--cpus", default="12,13")
    parser.add_argument("--domain", type=int, default=186)
    args = parser.parse_args()
    cpus = tuple(map(int, args.cpus.split(",")))
    if len(cpus) != 2 or len(set(cpus)) != 2 or not set(cpus) <= os.sched_getaffinity(0):
        raise RuntimeError("two available distinct CPUs required")
    baseline = args.baseline.resolve() / "packages/ddsz"
    programs = {name: root / "zig-out/bin/ddsz-protocol-bench"
                for name, root in (("before", baseline), ("after", ROOT))}
    builds = {name: build_info(path) for name, path in programs.items()}
    for info in builds.values():
        if info["library_mode"] != "ReleaseFast" or info["adapter_mode"] != "ReleaseFast":
            raise RuntimeError("both adapters and libraries must use ReleaseFast")
    settings = {"DDSZ_BENCH_LOCAL_IPC": "1", "DDSZ_BENCH_LEAN": "1",
                "DDSZ_BENCH_IPC_PAYLOAD": "4194304", "DDSZ_BENCH_GROW": "0"}
    os.environ.update(settings)
    logs = args.output.with_suffix(".logs")
    logs.mkdir(parents=True, exist_ok=True)
    manifest = {
        "date": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "uname": platform.uname()._asdict(), "cpus": cpus,
        "load": os.getloadavg(), "settings": settings,
        "before_revision": args.before_revision,
        "after_revision": subprocess.check_output(
            ["git", "-C", str(ROOT), "rev-parse", "HEAD"], text=True).strip(),
        "after_diff": subprocess.check_output(
            ["git", "-C", str(ROOT), "diff", "--", "src", "bench/protocol"], text=True),
        "binary_sha256": {name: hashlib.sha256(path.read_bytes()).hexdigest()
                          for name, path in programs.items()},
        "builds": builds,
        "source_sha256": {"before": fingerprint(baseline), "after": fingerprint(ROOT)},
        "cpu_governors": {cpu: pathlib.Path(
            f"/sys/devices/system/cpu/cpu{cpu}/cpufreq/scaling_governor").read_text().strip()
                          for cpu in cpus},
        "count": args.count, "payload": args.payload,
        "reliable": True, "batched": True, "repeats": args.repeats,
        "transport": "negotiated local SHM; RTPS discovery and ACKs",
    }
    rows, failures = [], []

    def save():
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps({"manifest": manifest, "runs": rows,
                                          "failures": failures}, indent=2) + "\n")

    try:
        for repeat in range(args.repeats):
            order = ("before", "after") if repeat % 2 == 0 else ("after", "before")
            for name in order:
                tag = f"r{repeat}"
                with tempfile.TemporaryDirectory(prefix="ddsz-batch-ab-") as registry:
                    os.environ["DDSZ_BENCH_IPC_REGISTRY"] = registry
                    try:
                        row = run_pair(programs, name, name, "pub", args.domain,
                                       args.count, args.payload, True, True, cpus, logs,
                                       timeout=30, tag=tag)
                        row["repeat"] = repeat
                        rows.append(row)
                        print(json.dumps(row), flush=True)
                    except Exception as error:
                        failure = {"engine": name, "repeat": repeat, "error": str(error)}
                        failures.append(failure)
                        print(json.dumps({"failed": failure}), flush=True)
                    save()
    finally:
        save()
    if failures:
        raise RuntimeError(f"{len(failures)} checked cases failed; see {args.output}")


if __name__ == "__main__":
    main()
