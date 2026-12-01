#!/usr/bin/env python3
"""Compare identical CDR2 samples on one CPU, retaining every timing run."""
import argparse
import hashlib
import json
import os
import re
import statistics
import subprocess

parser = argparse.ArgumentParser()
parser.add_argument("--before", required=True)
parser.add_argument("--current", required=True)
parser.add_argument("--fastcdr", required=True)
parser.add_argument("--before-ref", required=True)
parser.add_argument("--output", required=True)
args = parser.parse_args()
cpu = max(os.sched_getaffinity(0))
engines = [("ddsz_before", args.before), ("ddsz", args.current), ("fastcdr", args.fastcdr)]
rows = []
for count in (32, 128, 512, 4096):
    # Validate full serialized bytes before measuring, not just byte counts.
    dumps = []
    for _, exe in engines:
        result = subprocess.run([exe, "dump", "1", str(count)], capture_output=True, text=True, check=True)
        dumps.append(bytes.fromhex((result.stdout + result.stderr).strip()))
    assert dumps[0] == dumps[1] == dumps[2], f"wire bytes differ at count={count}"
    for mode in ("encode", "decode"):
        iterations = max(10000, 10000000 // count)
        runs = {name: [] for name, _ in engines}
        checksums = set()
        for repeat in range(5):
            rotated = engines[repeat % 3:] + engines[:repeat % 3]
            for name, exe in rotated:
                result = subprocess.run(["taskset", "-c", str(cpu), exe, mode, str(iterations), str(count)], capture_output=True, text=True, check=True)
                output = result.stdout + result.stderr
                runs[name].append(float(re.search(r"ns_per_sample=([0-9.]+)", output)[1]))
                assert int(re.search(r"bytes=([0-9]+)", output)[1]) == len(dumps[0])
                checksums.add(int(re.search(r"checksum=([0-9]+)", output)[1]))
        assert len(checksums) == 1
        row = {"count": count, "mode": mode, "bytes": len(dumps[0]), "iterations": iterations,
               "ns": {name: statistics.median(times) for name, times in runs.items()}, "runs": runs}
        rows.append(row)
        print(count, mode, row["ns"], flush=True)
with open(args.output, "w") as out:
    json.dump({"cpu": cpu, "before_ref": args.before_ref,
               "cdr_source_sha256": hashlib.sha256(open("src/cdr.zig", "rb").read()).hexdigest(),
               "allocator": "malloc via c_allocator/std::vector; exact preallocation",
               "rows": rows}, out, indent=2)
