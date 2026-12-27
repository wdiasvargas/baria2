#!/usr/bin/env python3
"""Parametrized, replicated benchmark: baria2 vs aria2c (and curl as a baseline).

The point is not "which is faster once" — a single run on a laptop measures the fan, not the
tool. Each cell runs every tool R times in interleaved rounds (rotating the order), discards a
warm-up round, and reports the median with a 95% interval plus mean/stdev, so a difference has
to survive replication to be believable. Every download is hashed: a tool that is fast because
it produced the wrong bytes is reported as broken, not as fast.

Usage:
  tests/bench.py --size 64 --conns 1,8 --runs 7
  tests/bench.py --size 256 --conns 16 --tools baria2,aria2c --out /tmp/bench
  tests/bench.py --url https://mirror/file.iso --conns 1,8   # against a remote host

Outputs: human table on stdout, plus CSV and JSON in --out for later analysis.
"""
import argparse
import csv
import hashlib
import json
import os
import random
import resource
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SERVER = ROOT / "tests" / "server.py"
DEFAULT_BIN = ROOT / "bin" / "baria2"


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for block in iter(lambda: fh.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def which_or_die(tools):
    missing = [t for t in tools if shutil.which(t) is None]
    if missing:
        sys.exit("missing tool(s): %s — install with: brew install %s"
                 % (", ".join(missing), " ".join(missing)))


def command_for(tool, conns, workdir, url, bin_path):
    out = workdir / "payload.bin"
    if tool == "baria2":
        return [str(bin_path), "-q", "-x", str(conns), "-s", str(max(conns, 1)),
                "-d", str(workdir), "-o", out.name, url]
    if tool == "aria2c":
        # aria2c's -s must be >= -x; --file-allocation=none keeps the SSD out of the measurement
        return ["aria2c", "-q", "-x", str(conns), "-s", str(max(conns, 1)),
                "--file-allocation=none", "--allow-overwrite=true", "--auto-file-renaming=false",
                "-d", str(workdir), "-o", out.name, url]
    if tool == "curl":
        return ["curl", "-sS", "-o", str(out), url]
    raise SystemExit("unknown tool %s" % tool)


def run_once(cmd, workdir):
    """Runs one download and returns (wall_s, user_s, sys_s)."""
    payload = workdir / "payload.bin"
    if payload.exists():
        try:
            payload.unlink()
        except OSError:
            pass
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    start = time.perf_counter()
    proc = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    wall = time.perf_counter() - start
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    if proc.returncode != 0:
        tail = proc.stderr.decode(errors="replace").strip().splitlines()[-1:] or [""]
        raise RuntimeError("exit %d: %s" % (proc.returncode, tail[0]))
    return wall, after.ru_utime - before.ru_utime, after.ru_stime - before.ru_stime


def interval95(values):
    """95% interval for the median via bootstrap — no distribution assumption, no numpy."""
    if len(values) < 3:
        return (min(values), max(values))
    rng = random.Random(12345)
    medians = []
    for _ in range(2000):
        sample = [values[rng.randrange(len(values))] for _ in values]
        medians.append(statistics.median(sample))
    medians.sort()
    return medians[int(0.025 * len(medians))], medians[int(0.975 * len(medians)) - 1]


def bench_cell(url, size_bytes, conns, tools, runs, warmup, workdir, reference_sha):
    rows = []
    workdir.mkdir(parents=True, exist_ok=True)
    order = list(tools)
    for round_index in range(warmup + runs):
        # Rotating the order each round cancels a slow first-run (page cache) effect that would
        # otherwise always favour whichever tool happens to run first.
        rotated = order[round_index % len(order):] + order[:round_index % len(order)]
        for tool in rotated:
            cmd = command_for(tool, conns, workdir, url, DEFAULT_BIN)
            try:
                wall, user, system = run_once(cmd, workdir)
            except RuntimeError as exc:
                rows.append({"tool": tool, "run": round_index, "failed": str(exc)})
                continue
            payload = workdir / "payload.bin"
            digest = sha256_file(payload) if payload.exists() else ""
            ok = digest == reference_sha
            rows.append({
                "tool": tool, "run": round_index, "warmup": round_index < warmup,
                "wall_s": wall, "user_s": user, "sys_s": system,
                "mbps": (size_bytes / 1048576) / wall if wall > 0 else 0.0,
                "sha_ok": ok, "size_ok": payload.exists() and payload.stat().st_size == size_bytes,
            })
    return rows


def summarize(rows, size_bytes):
    out = []
    for tool in sorted({r["tool"] for r in rows}):
        measured = [r for r in rows if r["tool"] == tool and not r.get("warmup", False)]
        failed = [r for r in measured if "failed" in r]
        if failed:
            out.append({"tool": tool, "failed": failed[0]["failed"]})
            continue
        walls = [r["wall_s"] for r in measured]
        if not walls:
            continue
        med = statistics.median(walls)
        lo, hi = interval95(walls)
        out.append({
            "tool": tool,
            "runs": len(walls),
            "median_s": med,
            "ci_low_s": lo,
            "ci_high_s": hi,
            "mean_s": statistics.fmean(walls),
            "stdev_s": statistics.stdev(walls) if len(walls) > 1 else 0.0,
            "min_s": min(walls),
            "max_s": max(walls),
            "mbps": (size_bytes / 1048576) / med if med > 0 else 0.0,
            "cpu_s": statistics.fmean([r["user_s"] + r["sys_s"] for r in measured]),
            "sha_ok": all(r["sha_ok"] for r in measured),
            "size_ok": all(r["size_ok"] for r in measured),
        })
    return out


def main():
    global DEFAULT_BIN
    ap = argparse.ArgumentParser(description="Benchmark baria2 against aria2c.")
    ap.add_argument("--size", type=int, default=256, help="payload size in MiB (local server)")
    ap.add_argument("--conns", default="1,8", help="comma-separated connection counts")
    ap.add_argument("--runs", type=int, default=7, help="measured runs per cell")
    ap.add_argument("--warmup", type=int, default=1, help="discarded warm-up rounds")
    ap.add_argument("--tools", default="baria2,aria2c,curl")
    ap.add_argument("--url", default="", help="benchmark this URL instead of the local server")
    ap.add_argument("--port", type=int, default=49390)
    ap.add_argument("--out", default="", help="directory for CSV/JSON (default: temp)")
    ap.add_argument("--bin", default=str(DEFAULT_BIN), help="baria2 binary")
    args = ap.parse_args()

    DEFAULT_BIN = Path(args.bin).resolve()
    tools = [t.strip() for t in args.tools.split(",") if t.strip()]
    which_or_die([t for t in tools if t != "baria2"])
    if "baria2" in tools and not DEFAULT_BIN.exists():
        sys.exit("baria2 binary not found at %s — run: make" % DEFAULT_BIN)

    out_dir = Path(args.out) if args.out else Path(
        subprocess.run(["mktemp", "-d"], capture_output=True, text=True).stdout.strip())
    out_dir.mkdir(parents=True, exist_ok=True)
    conns_list = [int(c) for c in args.conns.split(",") if c.strip()]
    size_bytes = args.size * 1048576

    server = None
    if args.url:
        url = args.url
        label = url.split("/")[2]
        reference_sha = ""  # unknown for a remote host; integrity only checks size
    else:
        label = "local loopback"
        server = subprocess.Popen(
            [sys.executable, str(SERVER), "--port", str(args.port), "--size", str(size_bytes)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        url = "http://127.0.0.1:%d/file.bin" % args.port
        for _ in range(100):
            probe = subprocess.run(["curl", "-sS", "-o", "/dev/null", "-I", url],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if probe.returncode == 0:
                break
            time.sleep(0.1)
        ref = out_dir / "reference.bin"
        subprocess.run(["curl", "-sS", "-o", str(ref), url], check=True)
        reference_sha = sha256_file(ref)
        size_bytes = ref.stat().st_size

    print("baria2 vs aria2c")
    print("  target : %s" % label)
    print("  payload: %.1f MiB" % (size_bytes / 1048576))
    print("  plan   : %d measured runs + %d warm-up, tools %s"
          % (args.runs, args.warmup, ", ".join(tools)))
    print("  ref sha: %s" % (reference_sha[:16] + "…" if reference_sha else "n/a (remote)"))
    print()

    all_rows, all_cells = [], []
    try:
        for conns in conns_list:
            workdir = out_dir / ("conns-%d" % conns)
            rows = bench_cell(url, size_bytes, conns, tools, args.runs, args.warmup,
                              workdir, reference_sha)
            cells = summarize(rows, size_bytes)
            for row in rows:
                row["conns"] = conns
                row["size_mib"] = round(size_bytes / 1048576, 2)
            all_rows.extend(rows)
            all_cells.append({"conns": conns, "tools": cells})

            print("connections = %d" % conns)
            print("  %-8s %8s %-19s %7s %8s %7s  %s"
                  % ("tool", "median", "95% interval", "MB/s", "mean±sd", "cpu s", "integrity"))
            for cell in cells:
                if "failed" in cell:
                    print("  %-8s FAILED: %s" % (cell["tool"], cell["failed"]))
                    continue
                print("  %-8s %7.3fs  [%.3f, %.3f]  %7.1f  %6.3f±%.3f  %6.2f  %s"
                      % (cell["tool"], cell["median_s"], cell["ci_low_s"], cell["ci_high_s"],
                         cell["mbps"], cell["mean_s"], cell["stdev_s"], cell["cpu_s"],
                         "ok" if (cell["sha_ok"] or not reference_sha) and cell["size_ok"]
                         else "MISMATCH"))
            baseline = {c["tool"]: c for c in cells if "median_s" in c}
            if "baria2" in baseline and "aria2c" in baseline:
                a, b = baseline["aria2c"], baseline["baria2"]
                # Intervals that overlap mean the difference does not survive replication.
                overlap = not (a["ci_high_s"] < b["ci_low_s"] or b["ci_high_s"] < a["ci_low_s"])
                ratio = a["median_s"] / b["median_s"]
                who = "baria2" if ratio > 1 else "aria2c"
                factor = ratio if ratio > 1 else 1 / ratio
                if overlap:
                    print("  -> inconclusive: the 95%% intervals overlap (medians %.3fs vs %.3fs)"
                          % (a["median_s"], b["median_s"]))
                else:
                    print("  -> %s faster %.2fx and the intervals do not overlap" % (who, factor))
            print()
    finally:
        if server is not None:
            server.terminate()
            server.wait(timeout=10)

    csv_path = out_dir / "bench.csv"
    with open(csv_path, "w", newline="") as fh:
        writer = csv.DictWriter(fh, fieldnames=["size_mib", "conns", "tool", "run", "warmup",
                                                "wall_s", "user_s", "sys_s", "mbps", "sha_ok",
                                                "size_ok", "failed"])
        writer.writeheader()
        for row in all_rows:
            writer.writerow({k: row.get(k, "") for k in writer.fieldnames})
    json_path = out_dir / "bench.json"
    with open(json_path, "w") as fh:
        json.dump({"target": label, "size_bytes": size_bytes, "runs": args.runs,
                   "warmup": args.warmup, "cells": all_cells, "raw": all_rows}, fh, indent=2)

    print("wrote %s" % csv_path)
    print("wrote %s" % json_path)

    broken = [r for r in all_rows if r.get("sha_ok") is False or r.get("size_ok") is False
              or "failed" in r]
    if broken:
        print("FAILED: %d run(s) produced wrong bytes or failed" % len(broken))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
