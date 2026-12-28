#!/usr/bin/env bash
# Remote downloads against the OVH speed-test files (https://proof.ovh.net/files/).
#
# For each file: baria2 downloads it, then curl downloads the same URL, and the two
# SHA-256 sums must match (plus the announced Content-Length). Runs on the VPS.
#
# Usage: remote_proof_ovh.sh [binary] [workdir]
# Env:   CONN=1  connections per download (default 1; the host rate-limits bursts)
#        MAXTRY=2 attempts per file before calling it a failure
set -u
BIN=${1:-/root/baria2/bin/baria2}
WORK=${2:-/tmp/baria2-proof}
BASE=${BASE:-https://was1-vin.speedtest.network.ovh.net/files}
CONN=${CONN:-1}
MAXTRY=${MAXTRY:-2}

mkdir -p "$WORK" || exit 1
cd "$WORK" || exit 1

pass=0
fail=0
ok()  { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad() { fail=$((fail + 1)); printf '  FAIL %s\n' "$*"; }

content_length() {
  curl -sI -m 20 "$1" | tr -d '\r' | awk 'tolower($1) == "content-length:" { print $2 }'
}

try_one() {
  name=$1
  conns=$2
  url="$BASE/$name"
  want=$(content_length "$url")
  if [ -z "$want" ]; then bad "$name: no Content-Length"; return 1; fi

  rm -f "$WORK/$name" "$WORK/$name.curl" "$WORK/$name.part" "$WORK/$name.baria2"
  # 10 Gb needs the full window; a stall on a small file must fail fast and retry.
  local limit=300
  case "$name" in 10Gb.*) limit=1800 ;; esac
  t0=$(date +%s%N)
  timeout "$limit" "$BIN" -q -x "$conns" -s "$conns" -d "$WORK" -o "$name" "$url"
  rc=$?
  t1=$(date +%s%N)
  if [ "$rc" -ne 0 ]; then
    bad "$name: baria2 exit $rc (x$conns)"
    rm -f "$WORK/$name"
    return 1
  fi

  got=$(stat -c%s "$WORK/$name" 2>/dev/null || echo 0)
  if [ "$got" != "$want" ]; then
    bad "$name: size $got != $want"
    rm -f "$WORK/$name"
    return 1
  fi

  hb=$(sha256sum "$WORK/$name" | cut -d' ' -f1)
  secs=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f", (b - a) / 1e9 }')
  mib=$(awk -v n="$got" -v t="$secs" 'BEGIN { printf "%.1f", n / 1048576 / t }')

  # Free the baria2 copy before the reference download so a 10 Gb pair never
  # has to live on disk at the same time.
  rm -f "$WORK/$name"
  curl -s -m 600 -o "$WORK/$name.curl" "$url"
  crc=$?
  if [ "$crc" -ne 0 ]; then
    bad "$name: curl reference download failed ($crc)"
    rm -f "$WORK/$name.curl"
    return 1
  fi
  hc=$(sha256sum "$WORK/$name.curl" | cut -d' ' -f1)
  rm -f "$WORK/$name.curl"

  if [ "$hb" = "$hc" ]; then
    ok "$name: ${got} B, sha256 == curl, ${secs}s (${mib} MiB/s, x$conns)"
  else
    bad "$name: sha256 differs from curl ($hb vs $hc)"
  fi
}

for spec in "1Mb.dat 8" "10Mb.dat 8" "100Mb.dat 1" "1Gb.dat 1" "10Gb.dat 1"; do
  set -- $spec
  name=$1
  conns=$2
  attempt=1
  while [ "$attempt" -le "$MAXTRY" ]; do
    echo "== $name (attempt ${attempt}/${MAXTRY}, x${conns}) =="
    if try_one "$name" "$conns"; then break; fi
    attempt=$((attempt + 1))
    if [ "$attempt" -le "$MAXTRY" ]; then sleep 60; fi
  done
  sleep 60
done

echo
echo "passed: ${pass}  failed: ${fail}"
[ "$fail" -eq 0 ]