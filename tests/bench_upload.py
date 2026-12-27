#!/usr/bin/env python3
"""Upload benchmark: baria2's chunked upload against curl's single-stream multipart POST.

aria2c is not in this comparison because it cannot upload over HTTP at all — every "upload"
option it documents is BitTorrent seeding (`--upload-file` is an unrecognised flag). The honest
baselines for an HTTP upload are curl (one multipart POST, no chunking) and baria2 against
itself across concurrency, which is what this measures.

Same protocol as the download benchmark: interleaved rounds with rotating order, a discarded
warm-up, median with a 95% bootstrap interval, and every run verified against the digest the
server computed after reassembling — a fast upload of the wrong bytes is a failure, not a result.
"""
import argparse
import json
import random
import statistics
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SERVER = ROOT / "tests" / "upload_server.py"
BIN = ROOT / "bin" / "baria2"


def status(port, session):
    with urllib.request.urlopen("http://127.0.0.1:%d/status?session=%s" % (port, session)) as fh:
        return json.load(fh)


def reset(port):
    urllib.request.urlopen("http://127.0.0.1:%d/reset" % port).read()


def interval95(values):
    if len(values) < 3:
        return (min(values), max(values))
    rng = random.Random(12345)
    meds = []
    for _ in range(2000):
        sample = [values[rng.randrange(len(values))] for _ in values]
        meds.append(statistics.median(sample))
    meds.sort()
    return meds[int(0.025 * len(meds))], meds[int(0.975 * len(meds)) - 1]


def run_baria2(url, path, chunk, conns, session):
    cmd = [str(BIN), "-q", "--upload=%s" % url, "--file=%s" % path,
           "--chunk-size=%d" % chunk, "--upload-concurrency=%d" % conns,
           "--upload-session=%s" % session]
    start = time.perf_counter()
    proc = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    elapsed = time.perf_counter() - start
    return elapsed, proc.returncode, proc.stderr.decode(errors="replace")


def run_curl(url, path, session):
    cmd = ["curl", "-sS", "-o", "/dev/null", "-F", "session=%s" % session,
           "-F", "chunk_index=0", "-F", "chunk_count=1", "-F", "file=@%s" % path, url]
    start = time.perf_counter()
    proc = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    elapsed = time.perf_counter() - start
    return elapsed, proc.returncode, proc.stderr.decode(errors="replace")


def main():
    ap = argparse.ArgumentParser(description="Upload benchmark: baria2 vs curl.")
    ap.add_argument("--size", type=int, default=32, help="payload size in MiB")
    ap.add_argument("--chunk", default="4M", help="baria2 chunk size (K/M suffix)")
    ap.add_argument("--conns", default="1,4", help="baria2 upload concurrency values")
    ap.add_argument("--runs", type=int, default=5)
    ap.add_argument("--warmup", type=int, default=1)
    ap.add_argument("--port", type=int, default=49460)
    ap.add_argument("--out", default="")
    args = ap.parse_args()

    if not BIN.exists():
        sys.exit("baria2 binary not found at %s — run: make" % BIN)

    def size_bytes(text):
        text = text.strip().upper()
        if text.endswith("M"):
            return int(float(text[:-1]) * 1048576)
        if text.endswith("K"):
            return int(float(text[:-1]) * 1024)
        return int(text)

    chunk = size_bytes(args.chunk)
    conns_list = [int(c) for c in args.conns.split(",") if c.strip()]
    out_dir = Path(args.out) if args.out else Path(
        subprocess.run(["mktemp", "-d"], capture_output=True, text=True).stdout.strip())
    out_dir.mkdir(parents=True, exist_ok=True)
    payload = out_dir / "payload.bin"
    import hashlib, os
    with open(payload, "wb") as fh:
        fh.write(os.urandom(args.size * 1048576))
    local_sha = hashlib.sha256(payload.read_bytes()).hexdigest()

    srv = subprocess.Popen([sys.executable, str(SERVER), "--port", str(args.port)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(100):
        try:
            status(args.port, "probe")
            break
        except Exception:
            time.sleep(0.1)
    url = "http://127.0.0.1:%d/upload" % args.port

    print("baria2 upload vs curl (aria2 has no HTTP upload)")
    print("  payload: %d MiB, baria2 chunk %d KiB" % (args.size, chunk // 1024))
    print("  plan   : %d measured runs + %d warm-up per cell" % (args.runs, args.warmup))
    print()

    tools = [("baria2", c) for c in conns_list] + [("curl", 0)]
    rows = []
    try:
        for round_index in range(args.warmup + args.runs):
            rotated = tools[round_index % len(tools):] + tools[:round_index % len(tools)]
            for name, conns in rotated:
                reset(args.port)
                session = "r%d-%s-%d" % (round_index, name, conns)
                if name == "baria2":
                    elapsed, rc, err = run_baria2(url, payload, chunk, conns, session)
                else:
                    elapsed, rc, err = run_curl(url, payload, session)
                st = status(args.port, session)
                rows.append({
                    "tool": name, "conns": conns, "run": round_index,
                    "warmup": round_index < args.warmup,
                    "seconds": elapsed, "rc": rc,
                    "complete": bool(st.get("complete")),
                    "sha_ok": st.get("sha256") == local_sha,
                    "chunks": st.get("chunks", 0), "err": err.strip()[-160:],
                })
    finally:
        srv.terminate()
        srv.wait(timeout=10)

    for conns in conns_list + [0]:
        label = "concurrency=%d" % conns if conns else "curl (single POST)"
        cells = [r for r in rows if r["conns"] == conns and not r["warmup"] and r["tool"] != "curl"
                 or (conns == 0 and r["tool"] == "curl" and not r["warmup"])]
        if not cells:
            continue
        good = [r for r in cells if r["sha_ok"] and r["complete"] and r["rc"] == 0]
        if not good:
            print("%-22s FAILED: %s" % (label, cells[0]["err"] or "no successful run"))
            continue
        secs = [r["seconds"] for r in good]
        med = statistics.median(secs)
        lo, hi = interval95(secs)
        mbps = (args.size) / med if med > 0 else 0
        print("  %-22s median %6.3fs  [%.3f, %.3f]  %7.1f MiB/s  n=%d  integrity=%s"
              % (label, med, lo, hi, mbps, len(good),
                 "ok" if len(good) == len(cells) else "%d/%d" % (len(good), len(cells))))

    baseline = {}
    for conns in conns_list:
        good = [r["seconds"] for r in rows if r["tool"] == "baria2" and r["conns"] == conns
                and not r["warmup"] and r["sha_ok"] and r["rc"] == 0]
        if good:
            baseline[conns] = (statistics.median(good), interval95(good))
    curl_good = [r["seconds"] for r in rows if r["tool"] == "curl" and not r["warmup"]
                 and r["sha_ok"] and r["rc"] == 0]
    if curl_good and baseline:
        cmed = statistics.median(curl_good)
        clo, chi = interval95(curl_good)
        print()
        for conns in sorted(baseline):
            med, (lo, hi) = baseline[conns]
            overlap = not (chi < lo or hi < clo)
            factor = cmed / med if med else 0
            verdict = ("inconclusive (intervals overlap)" if overlap
                       else ("baria2 %.2fx faster" % factor if factor > 1
                             else "curl %.2fx faster" % (1 / factor)))
            print("  concurrency=%d vs curl: %s" % (conns, verdict))

    csv_path = out_dir / "bench-upload.csv"
    keys = ["tool", "conns", "run", "warmup", "seconds", "rc", "complete", "sha_ok", "chunks", "err"]
    with open(csv_path, "w") as fh:
        fh.write(",".join(keys) + "\n")
        for r in rows:
            fh.write(",".join(str(r[k]) for k in keys) + "\n")
    print()
    print("wrote %s" % csv_path)
    broken = [r for r in rows if not r["warmup"] and not (r["sha_ok"] and r["complete"])]
    if broken:
        print("FAILED: %d run(s) did not produce the right bytes" % len(broken))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
