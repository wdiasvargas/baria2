#!/bin/bash
# Benchmark 100 MiB: baria2 vs aria2c vs curl (wall time, MB/s, peak RSS).
set -u
cd "$(dirname "$0")/.." || exit 1

PORT=${PORT:-49082}
BODY_SIZE=${SIZE:-104857600}
RUNS=${RUNS:-3}
WORK=$(mktemp -d)
BIN=./bin/baria2
SRV=""

command -v aria2c >/dev/null || { echo "aria2c not installed: brew install aria2"; exit 2; }

cleanup() { [ -n "$SRV" ] && kill "$SRV" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

python3 tests/server.py --port "$PORT" --size "$BODY_SIZE" >"$WORK/server.log" 2>&1 &
SRV=$!
for _ in $(seq 1 60); do
  curl -sS -o /dev/null "http://127.0.0.1:$PORT/missing" 2>/dev/null && break
  sleep 0.1
done
URL="http://127.0.0.1:$PORT/file.bin"

# stats <time-report> -> "<ms> <rss_mib> <mb_per_s>"
stats() {
  python3 - "$1" "$BODY_SIZE" <<'PY'
import sys
path, size = sys.argv[1], int(sys.argv[2])
real, rss = None, 0
for line in open(path).read().splitlines():
    parts = line.split()
    if len(parts) >= 2 and parts[1] == "real":
        real = float(parts[0])
    if "maximum resident set size" in line and parts:
        rss = max(rss, int(parts[0]))
if real is None or real <= 0:
    print("0 0 0")
else:
    print(int(round(real * 1000)), rss // (1024 * 1024), round((size / 1048576) / real, 1))
PY
}

# measure <label> <cmd...>
measure() {
  local label="$1"; shift
  local best_ms=0 best_rss=0 best_mbs=0
  local i=0
  while [ "$i" -lt "$RUNS" ]; do
    rm -rf "$WORK/out"; mkdir -p "$WORK/out"
    /usr/bin/time -l "$@" >/dev/null 2>"$WORK/time.txt"
    read -r ms rss mbs <<<"$(stats "$WORK/time.txt")"
    if [ "$best_ms" -eq 0 ] || { [ "$ms" -gt 0 ] && [ "$ms" -lt "$best_ms" ]; }; then
      best_ms=$ms; best_mbs=$mbs
    fi
    [ "$rss" -gt "$best_rss" ] && best_rss=$rss
    i=$((i + 1))
  done
  printf '%-8s %7d ms   %7s MB/s   %5d MiB peak RSS\n' "$label" "$best_ms" "$best_mbs" "$best_rss"
}

echo "payload: $BODY_SIZE bytes, best wall time of $RUNS runs, loopback HTTP server"
measure "baria2" $BIN -q -x 8 -s 8 -d "$WORK/out" -o f.bin "$URL"
measure "aria2c" aria2c -q -x 8 -s 8 -d "$WORK/out" -o f.bin "$URL"
measure "curl"   curl -sS -o "$WORK/out/f.bin" "$URL"
