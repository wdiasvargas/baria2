#!/bin/bash
# Functional suite for baria2: byte-exact checks against a local Range-capable server.
set -u
cd "$(dirname "$0")/.." || exit 1

BIN=./bin/baria2
PORT=${PORT:-49081}
BODY_SIZE=${SIZE:-5242880}      # 5 MiB keeps the suite quick
WORK=$(mktemp -d)
PASS=0; FAIL=0
SRV=""
TLSSRV=""
SEED_PID=""
SEEDJOB=""
CHAINJOB=""
RPC_PID=""
RPC_SRV=""
B35_OFF_PID=""
V6_SRV=""
NNTP_PID=""
NNTP_PIDS=""

say() { printf '%s\n' "$*"; }
ok()  { PASS=$((PASS+1)); say "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); say "  FAIL $*"; }

expect_code() { # name expected actual
  if [ "$2" = "$3" ]; then ok "$1 (exit $3)"; else bad "$1 (exit $3, wanted $2)"; fi
}

cleanup() {
  [ -n "$SRV" ] && kill "$SRV" 2>/dev/null
  [ -n "$TLSSRV" ] && kill "$TLSSRV" 2>/dev/null
  [ -n "$SEED_PID" ] && kill "$SEED_PID" 2>/dev/null
  [ -n "${SEEDJOB:-}" ] && kill "$SEEDJOB" 2>/dev/null
  [ -n "${CHAINJOB:-}" ] && kill "$CHAINJOB" 2>/dev/null
  [ -n "${SHJOB:-}" ] && kill "$SHJOB" 2>/dev/null
  [ -n "${VF_COUNTER:-}" ] && kill "$VF_COUNTER" 2>/dev/null
  [ -n "${TLSB34:-}" ] && kill "$TLSB34" 2>/dev/null
  [ -n "${RPC_PID:-}" ] && kill "$RPC_PID" 2>/dev/null
  [ -n "${RPC_SRV:-}" ] && kill "$RPC_SRV" 2>/dev/null
  [ -n "${B35_OFF_PID:-}" ] && kill "$B35_OFF_PID" 2>/dev/null
  [ -n "${V6_SRV:-}" ] && kill "$V6_SRV" 2>/dev/null
  [ -n "${B26_SRV:-}" ] && kill "$B26_SRV" 2>/dev/null
  [ -n "${NNTP_PID:-}" ] && kill "$NNTP_PID" 2>/dev/null
  [ -n "${B39_FIX:-}" ] && kill "$B39_FIX" 2>/dev/null
  for p in ${NNTP_PIDS:-}; do kill "$p" 2>/dev/null; done
  rm -rf "$WORK"
}
trap cleanup EXIT

python3 tests/server.py --port "$PORT" --size "$BODY_SIZE" --header-log "$WORK/hdr.log" >"$WORK/server.log" 2>&1 &
SRV=$!
for _ in $(seq 1 60); do
  curl -sS -o /dev/null "http://127.0.0.1:$PORT/missing" 2>/dev/null && break
  sleep 0.1
done

BASE="http://127.0.0.1:$PORT"
curl -sS "$BASE/file.bin" -o "$WORK/ref.bin" || { say "reference download failed"; exit 1; }
REF=$(shasum -a 256 "$WORK/ref.bin" | cut -d' ' -f1)
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'; }
free_port6() { python3 -c 'import socket; s=socket.socket(socket.AF_INET6); s.bind(("::1",0)); print(s.getsockname()[1]); s.close()'; }

cmp_hash() { # name file
  if [ -f "$2" ] && [ "$(shasum -a 256 "$2" | cut -d' ' -f1)" = "$REF" ]; then
    ok "$1"
  else
    bad "$1 (bytes differ)"
  fi
}

say "== single connection =="
$BIN -q -x 1 -s 1 -d "$WORK/a" -o f.bin "$BASE/file.bin"
expect_code "exit" 0 $?
cmp_hash "content matches curl" "$WORK/a/f.bin"

say "== 8 connections / 8 segments =="
$BIN -q -x 8 -s 8 -d "$WORK/b" -o f.bin "$BASE/file.bin"
expect_code "exit" 0 $?
cmp_hash "content matches curl" "$WORK/b/f.bin"

say "== flag forms =="
$BIN -q --max-connection-per-server=4 --split 4 --dir="$WORK/c" --out=f.bin "$BASE/file.bin"
expect_code "--flag=value and --flag value" 0 $?
cmp_hash "content matches curl" "$WORK/c/f.bin"
$BIN -q -x4 -s4 -d"$WORK/d" -o f.bin "$BASE/file.bin"
expect_code "glued short flags -x4 -s4" 0 $?

say "== custom headers (B-07) =="
$BIN -q -x 1 -s 1 -d "$WORK/h1" -o echo.txt \
  --header "X-Baria2-Test: hello" \
  --header "Cookie: session=abc" \
  --header "Authorization: Bearer tok" \
  --user-agent "baria2-test/1.0" \
  "$BASE/echo"
expect_code "download with custom headers" 0 $?
grep -q "^User-Agent: baria2-test/1.0$" "$WORK/h1/echo.txt" && ok "custom User-Agent sent" || bad "custom User-Agent missing"
grep -q "^X-Baria2-Test: hello$" "$WORK/h1/echo.txt" && ok "custom header sent" || bad "custom header missing"
grep -q "^Cookie: session=abc$" "$WORK/h1/echo.txt" && ok "Cookie header sent" || bad "Cookie header missing"
grep -q "^Authorization: Bearer tok$" "$WORK/h1/echo.txt" && ok "Authorization header sent" || bad "Authorization header missing"

$BIN -q -d "$WORK/h2" -o echo.txt "$BASE/echo"
expect_code "download with default headers" 0 $?
grep -q "^User-Agent: baria2/0.1$" "$WORK/h2/echo.txt" && ok "default User-Agent still sent" || bad "default User-Agent missing"

$BIN -q -d "$WORK/h3" -o echo.txt --header "User-Agent: from-header/3" "$BASE/echo"
expect_code "download with a header-supplied User-Agent" 0 $?
grep -q "^User-Agent: from-header/3$" "$WORK/h3/echo.txt" && ok "--header User-Agent overrides the default" || bad "header-supplied User-Agent missing"

# Headers must reach the probe HEAD and every ranged GET, not just the first request.
$BIN -q -x 4 -s 4 -d "$WORK/h4" -o f.bin \
  --header "X-Seg: yes" --user-agent "ua-seg/9" \
  "$BASE/file.bin"
expect_code "segmented download with headers" 0 $?
cmp_hash "segmented content matches curl" "$WORK/h4/f.bin"
if [ "$(grep -c '^X-Seg: yes$' "$WORK/hdr.log")" -ge 3 ] && grep -q "^User-Agent: ua-seg/9$" "$WORK/hdr.log"; then
  ok "headers sent on the probe and every range request"
else
  bad "headers missing on a ranged request (see $WORK/hdr.log)"
fi

$BIN -q --header "no-colon-here" "$BASE/file.bin" >/dev/null 2>&1
expect_code "malformed --header rejected" 2 $?

say "== min-split-size floor =="
$BIN -q -s 8 --min-split-size=999999999 -d "$WORK/e" -o f.bin "$BASE/file.bin"
expect_code "huge floor -> single segment" 0 $?
cmp_hash "content matches curl" "$WORK/e/f.bin"

say "== redirects =="
$BIN -q -d "$WORK/f" -o f.bin "$BASE/redirect"
expect_code "302 followed" 0 $?
cmp_hash "content matches curl" "$WORK/f/f.bin"
$BIN -q -d "$WORK/g" -o f.bin "$BASE/hop?n=3"
expect_code "3 chained 302s" 0 $?
cmp_hash "content matches curl" "$WORK/g/f.bin"

say "== fallback paths =="
$BIN -q -d "$WORK/h" -o f.bin "$BASE/norange.bin"
expect_code "no Accept-Ranges -> 1 connection" 0 $?
cmp_hash "content matches curl" "$WORK/h/f.bin"
$BIN -q -d "$WORK/i" -o f.bin "$BASE/chunked.bin"
expect_code "chunked / unknown length" 0 $?
cmp_hash "content matches curl" "$WORK/i/f.bin"

say "== keep-alive connection reuse (B-01/B-02) =="
stats_field() { # path field
  curl -sS "$BASE/stats?path=$1" | python3 -c "import json,sys;print(json.load(sys.stdin)['$2'])"
}
stats_reset() { curl -sS "$BASE/stats?path=$1&reset=1" >/dev/null; }

# 8 ranges over 2 workers: one TCP connection per worker, not one per request.
stats_reset /ka/file.bin
$BIN -q -x 2 -s 8 -d "$WORK/ka1" -o f.bin "$BASE/ka/file.bin"
expect_code "B-02: 8 ranges over 2 workers" 0 $?
cmp_hash "B-02: reused-connection content matches curl" "$WORK/ka1/f.bin"
KA_CONNS=$(stats_field /ka/file.bin connections)
KA_REQS=$(stats_field /ka/file.bin requests)
if [ "$KA_REQS" -ge 8 ] && [ "$KA_CONNS" -le 4 ]; then
  ok "B-02: $KA_REQS requests on $KA_CONNS connection(s)"
else
  bad "B-02: $KA_REQS requests opened $KA_CONNS connections (no reuse)"
fi

# A server that answers Connection: close must still work: every request reconnects.
stats_reset /close/file.bin
$BIN -q -x 2 -s 8 -d "$WORK/ka2" -o f.bin "$BASE/close/file.bin"
expect_code "B-02: server closing every connection" 0 $?
cmp_hash "B-02: close-on-response content matches curl" "$WORK/ka2/f.bin"
CL_CONNS=$(stats_field /close/file.bin connections)
CL_REQS=$(stats_field /close/file.bin requests)
if [ "$CL_CONNS" -eq "$CL_REQS" ] && [ "$CL_REQS" -ge 8 ]; then
  ok "B-02: Connection: close honored ($CL_REQS requests, $CL_CONNS connections)"
else
  bad "B-02: close-on-response reused a dead socket ($CL_REQS requests, $CL_CONNS connections)"
fi

say "== adaptive splitting (B-03) =="
# The pool is fixed and pulls smaller work units from one queue. /uneven*/file.bin
# throttles the first connection that asks for a range to ~320 KiB/s, so a client that
# pins one large segment per connection can only finish at that connection's share of the
# file. The server's own byte counter is the honest measure: with N connections a static
# split hands the throttled one 1/N of the body, an adaptive plan hands it one unit.
range_count() { # header-log line count before the run
  tail -n +$(( $1 + 1 )) "$WORK/hdr.log" | grep -c '^Range: bytes='
}
adaptive_case() { # conns split path dir
  local conns=$1 split=$2 path=$3 dir=$4 before t0 t1
  before=$(wc -l < "$WORK/hdr.log")
  stats_reset "$path"
  t0=$(date +%s%N)
  "$BIN" -q -x "$conns" -s "$split" -d "$dir" -o f.bin "$BASE$path"
  AC_RC=$?
  t1=$(date +%s%N)
  AC_SECS=$(( (t1 - t0) / 1000000000 ))
  AC_SLOW=$(stats_field "$path" slow_bytes)
  AC_BYTES=$(stats_field "$path" bytes)
  AC_RANGES=$(range_count "$before")
}

# `-s 1` keeps its old meaning: no splitting, one unit, one range request.
adaptive_case 1 1 /ka/file.bin "$WORK/ad0"
expect_code "B-03: -s 1 stays a single unit" 0 "$AC_RC"
cmp_hash "B-03: -s 1 content" "$WORK/ad0/f.bin"
if [ "$AC_RANGES" -eq 1 ]; then
  ok "B-03: -s 1 made exactly one range request"
else
  bad "B-03: -s 1 made $AC_RANGES range requests"
fi

# Two connections, two segments: a static plan gives the throttled connection half of the
# body, and nothing can finish before that half arrives.
adaptive_case 2 2 /uneven-a/file.bin "$WORK/ad1"
expect_code "B-03: 2 connections, one throttled" 0 "$AC_RC"
cmp_hash "B-03: 2-connection content is byte-exact" "$WORK/ad1/f.bin"
if [ "$AC_BYTES" -eq "$BODY_SIZE" ]; then
  ok "B-03: every byte fetched once ($AC_BYTES)"
else
  bad "B-03: server served $AC_BYTES bytes for a $BODY_SIZE-byte file"
fi
if [ "$AC_RANGES" -gt 2 ]; then
  ok "B-03: -s 2 planned $AC_RANGES work units"
else
  bad "B-03: -s 2 planned only $AC_RANGES unit(s)"
fi
if [ "$AC_SLOW" -lt $(( BODY_SIZE / 4 )) ]; then
  ok "B-03: throttled connection carried $AC_SLOW of $BODY_SIZE bytes (<25%; a static split gives it 50%)"
else
  bad "B-03: throttled connection carried $AC_SLOW bytes — the download is pinned to it"
fi
if [ "$AC_SECS" -lt 12 ]; then
  ok "B-03: finished in ${AC_SECS}s despite the throttled connection"
else
  bad "B-03: took ${AC_SECS}s — throughput was capped by the throttled connection"
fi

adaptive_case 4 4 /uneven-b/file.bin "$WORK/ad2"
expect_code "B-03: 4 connections, one throttled" 0 "$AC_RC"
cmp_hash "B-03: 4-connection content is byte-exact" "$WORK/ad2/f.bin"
if [ "$AC_SLOW" -lt $(( BODY_SIZE / 5 )) ]; then
  ok "B-03: throttled connection carried $AC_SLOW of $BODY_SIZE bytes (<20%; a static split gives it 25%)"
else
  bad "B-03: throttled connection carried $AC_SLOW bytes (a static split gives it 25%)"
fi

say "== per-segment retry after a dropped connection =="
$BIN -q -x 2 -s 2 -d "$WORK/l" -o f.bin "$BASE/flaky.bin"
expect_code "two dropped bodies recovered" 0 $?
cmp_hash "retried content matches curl" "$WORK/l/f.bin"

say "== TLS (https) =="
# Blood is TLS 1.3 only, so the TLS server must not be LibreSSL (system python here).
TLSPY=""
for cand in /opt/homebrew/bin/python3 /usr/local/bin/python3 python3; do
  if command -v "$cand" >/dev/null 2>&1; then
    ver=$("$cand" -c "import ssl;print(ssl.OPENSSL_VERSION)" 2>/dev/null)
    case "$ver" in LibreSSL*) ;; *) TLSPY="$cand"; break ;; esac
  fi
done
TLSPORT=$((PORT + 1))
if [ -z "$TLSPY" ]; then
  say "  skip TLS: no OpenSSL 1.1.1+/3.x python found (Blood speaks TLS 1.3 only)"
else
  TLS=$WORK/tls; mkdir -p "$TLS"
  cat > "$TLS/ca.cnf" <<'CNF'
[req]
distinguished_name=dn
x509_extensions=v3_ca
prompt=no
[dn]
CN=baria2 test CA
[v3_ca]
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid:always
CNF
  cat > "$TLS/leaf.cnf" <<'CNF'
[req]
distinguished_name=dn
prompt=no
[dn]
CN=localhost
[v3_leaf]
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:localhost,IP:127.0.0.1
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid:always
CNF
  # RSA leaf: the 0.0.25 validator rejects ECDSA anchors (see README).
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$TLS/ca.key" -out "$TLS/ca.pem" -days 2 -config "$TLS/ca.cnf" >/dev/null 2>&1
  openssl req -newkey rsa:2048 -nodes -keyout "$TLS/srv.key" -out "$TLS/srv.csr" -config "$TLS/leaf.cnf" >/dev/null 2>&1
  openssl x509 -req -in "$TLS/srv.csr" -CA "$TLS/ca.pem" -CAkey "$TLS/ca.key" -CAcreateserial -out "$TLS/srv.pem" -days 2 -extfile "$TLS/leaf.cnf" -extensions v3_leaf >/dev/null 2>&1
  "$TLSPY" tests/server.py --port "$TLSPORT" --size "$BODY_SIZE" --tls-cert "$TLS/srv.pem" --tls-key "$TLS/srv.key" >"$WORK/tls-server.log" 2>&1 &
  TLSSRV=$!
  for _ in $(seq 1 60); do
    curl -sS --cacert "$TLS/ca.pem" -o /dev/null "https://localhost:$TLSPORT/missing" 2>/dev/null && break
    sleep 0.1
  done
  SBASE="https://localhost:$TLSPORT"

  $BIN -q -x 4 -s 4 --ca-certificate="$TLS/ca.pem" -d "$WORK/m" -o f.bin "$SBASE/file.bin"
  expect_code "https ranged download (+ --ca-certificate)" 0 $?
  cmp_hash "https content matches curl" "$WORK/m/f.bin"

  $BIN -q --ca-certificate="$TLS/ca.pem" -d "$WORK/n" -o f.bin "$SBASE/chunked.bin"
  expect_code "https chunked / unknown length" 0 $?
  cmp_hash "https chunked content matches curl" "$WORK/n/f.bin"

  $BIN -q --ca-certificate="$TLS/ca.pem" -d "$WORK/o" -o f.bin "$SBASE/redirect"
  expect_code "https 302 followed" 0 $?
  cmp_hash "https redirect content matches curl" "$WORK/o/f.bin"

  $BIN -q -d "$WORK/p" -o f.bin "$SBASE/file.bin" >/dev/null 2>&1
  expect_code "untrusted certificate rejected" 6 $?

  # B-02 also covers TLS: a keep-alive connection must survive the handshake it paid for.
  curl -sS --cacert "$TLS/ca.pem" -o /dev/null "$SBASE/stats?path=/ka/file.bin&reset=1"
  $BIN -q -x 2 -s 8 --ca-certificate="$TLS/ca.pem" -d "$WORK/ka3" -o f.bin "$SBASE/ka/file.bin"
  expect_code "B-02: reused connection over TLS" 0 $?
  cmp_hash "B-02: TLS reused-connection content matches curl" "$WORK/ka3/f.bin"
  TLS_CONNS=$(curl -sS --cacert "$TLS/ca.pem" "$SBASE/stats?path=/ka/file.bin" | python3 -c "import json,sys;print(json.load(sys.stdin)['connections'])")
  if [ "$TLS_CONNS" -le 4 ]; then
    ok "B-02: 2 TLS workers opened $TLS_CONNS connection(s)"
  else
    bad "B-02: TLS connections were not reused ($TLS_CONNS)"
  fi

  kill "$TLSSRV" 2>/dev/null
fi

# B-38: NNTP/NZB. The fixture is a deterministic yEnc-encoded payload behind TLS, with
# RFC 4643 auth, dot-stuffing, a 430 article and a one-shot truncated article for resume.
# Counters in stats.json prove the connection pool, the STARTTLS upgrade and the pipeline
# depth from the server's side; the same process can serve the NZB over HTTP(S).
if [ -n "$TLSPY" ] && [ -f "$TLS/ca.pem" ]; then
  nntp_stat() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get(sys.argv[2],0))' "$1" "$2"; }
  nntp_by_id() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("bodies_by_id",{}).get(sys.argv[2],0))' "$1" "$2"; }
  start_nntp() { # dir [extra fixture args...]
    local dir=$1
    shift
    NNTPPORT=$(free_port)
    "$TLSPY" tests/nntp_server.py --port "$NNTPPORT" --cert "$TLS/srv.pem" --key "$TLS/srv.key" \
      --user baria2 --pass s3cret \
      --nzb-out "$dir/good.nzb" --nzb-missing-out "$dir/missing.nzb" \
      --nzb-pipelined-out "$dir/pipelined.nzb" --nzb-broken-out "$dir/broken.nzb" \
      --expect-out "$dir/expected.bin" --stats-out "$dir/stats.json" "$@" \
      >"$dir/server.log" 2>&1 &
    NNTP_PID=$!
    NNTP_PIDS="$NNTP_PIDS $NNTP_PID"
    for _ in $(seq 1 60); do
      [ -s "$dir/stats.json" ] && break
      sleep 0.1
    done
    sleep 0.2
  }
  wait_http() { # port
    for _ in $(seq 1 40); do
      curl -sS -o /dev/null "http://127.0.0.1:$1/absent.nzb" 2>/dev/null && break
      sleep 0.1
    done
  }

  say "== NNTP / NZB (B-38) =="
  NT="$WORK/nntp1"
  mkdir -p "$NT"
  start_nntp "$NT"
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --nntp-connections=2 --ca-certificate="$TLS/ca.pem" -d "$NT/out" -o got.bin --nzb="$NT/good.nzb"
  expect_code "B-38: NZB assembled over NNTP+TLS" 0 $?
  if cmp -s "$NT/out/got.bin" "$NT/expected.bin"; then
    ok "B-38: assembled file is byte-exact (yEnc escapes + dot-stuffing + CRLF)"
  else
    bad "B-38: assembled file differs from the decoded payload"
  fi
  NT_ESCAPED=$(nntp_stat "$NT/stats.json" escaped_bytes)
  NT_DOTS=$(nntp_stat "$NT/stats.json" dot_stuffed_lines)
  if [ "$NT_ESCAPED" -gt 0 ] && [ "$NT_DOTS" -gt 0 ]; then
    ok "B-38: fixture carried $NT_ESCAPED yEnc escape(s) and $NT_DOTS dot-stuffed line(s)"
  else
    bad "B-38: fixture did not exercise escapes ($NT_ESCAPED) and dot-stuffing ($NT_DOTS)"
  fi
  NT_MAX=$(nntp_stat "$NT/stats.json" max_active)
  NT_CONNS=$(nntp_stat "$NT/stats.json" connections)
  if [ "$NT_MAX" -le 2 ] && [ "$NT_CONNS" -eq 2 ]; then
    ok "B-38: 8 articles pooled over 2 persistent connections (server saw $NT_CONNS, max $NT_MAX)"
  else
    bad "B-38: pool ignored --nntp-connections=2 (server saw $NT_CONNS connections, max $NT_MAX)"
  fi
  # The default is strictly sequential: one BODY in flight per connection.
  NT_PIPE=$(nntp_stat "$NT/stats.json" pipelined_max)
  if [ "$NT_PIPE" -le 1 ]; then
    ok "B-38: default pipeline sends one BODY at a time (pipelined_max=$NT_PIPE)"
  else
    bad "B-38: default run pipelined $NT_PIPE commands"
  fi

  # The positional form is the documented convenience for `--nzb=` (path and URL).
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --ca-certificate="$TLS/ca.pem" -d "$NT/out2" -o got.bin "$NT/good.nzb"
  expect_code "B-38: positional FILE.nzb" 0 $?
  if cmp -s "$NT/out2/got.bin" "$NT/expected.bin"; then
    ok "B-38: positional NZB is byte-exact"
  else
    bad "B-38: positional NZB differs"
  fi
  kill "$NNTP_PID" 2>/dev/null

  NT2="$WORK/nntp2"
  mkdir -p "$NT2"
  start_nntp "$NT2"
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=wrong \
    --ca-certificate="$TLS/ca.pem" -d "$NT2/out" -o got.bin --nzb="$NT2/good.nzb" >/dev/null 2>&1
  expect_code "B-38: AUTHINFO PASS rejected" 6 $?
  if [ "$(nntp_stat "$NT2/stats.json" auth_failures)" -ge 1 ]; then
    ok "B-38: server recorded the rejected password"
  else
    bad "B-38: auth failure was not recorded"
  fi
  kill "$NNTP_PID" 2>/dev/null

  NT3="$WORK/nntp3"
  mkdir -p "$NT3"
  start_nntp "$NT3"
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --max-tries=2 --ca-certificate="$TLS/ca.pem" -d "$NT3/out" -o got.bin --nzb="$NT3/missing.nzb" >/dev/null 2>&1
  expect_code "B-38: 430 missing article fails (exit 3)" 3 $?
  NT_MISS=$(nntp_stat "$NT3/stats.json" missing_bodies)
  if [ "$NT_MISS" -eq 2 ]; then
    ok "B-38: 430 was retried twice (--max-tries=2)"
  else
    bad "B-38: 430 attempts were $NT_MISS, wanted 2"
  fi
  kill "$NNTP_PID" 2>/dev/null

  NT4="$WORK/nntp4"
  mkdir -p "$NT4"
  start_nntp "$NT4" --drop-id "part5@baria2.test" --drop-after 200
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --nntp-connections=2 --max-tries=1 --ca-certificate="$TLS/ca.pem" \
    -d "$NT4/out" -o got.bin --nzb="$NT4/good.nzb" >/dev/null 2>&1
  expect_code "B-38: truncated article leaves a resumable run (exit 7)" 7 $?
  if [ -f "$NT4/out/got.bin.part" ] && [ -f "$NT4/out/got.bin.baria2" ]; then
    ok "B-38: .part and .baria2 sidecar kept for resume"
  else
    bad "B-38: interrupted run did not keep its .part/sidecar"
  fi
  $BIN -q -c --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --nntp-connections=2 --ca-certificate="$TLS/ca.pem" \
    -d "$NT4/out" -o got.bin --nzb="$NT4/good.nzb"
  expect_code "B-38: -c resumes the NZB" 0 $?
  if cmp -s "$NT4/out/got.bin" "$NT4/expected.bin"; then
    ok "B-38: resumed file is byte-exact"
  else
    bad "B-38: resumed file differs"
  fi
  kill "$NNTP_PID" 2>/dev/null

  # -- phase 1: the NZB itself may come over HTTP(S), through the project's HTTP plumbing.
  say "== B-38 phase 1: NZB over HTTP(S) =="
  NT5="$WORK/nntp5"
  mkdir -p "$NT5"
  HTTPPORT=$(free_port)
  start_nntp "$NT5" --http-port "$HTTPPORT"
  wait_http "$HTTPPORT"
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --ca-certificate="$TLS/ca.pem" -d "$NT5/out" -o got.bin --nzb="http://127.0.0.1:$HTTPPORT/good.nzb"
  expect_code "B-38: NZB fetched over HTTP (--nzb=URL)" 0 $?
  if cmp -s "$NT5/out/got.bin" "$NT5/expected.bin"; then
    ok "B-38: HTTP-fetched NZB produced a byte-exact file"
  else
    bad "B-38: HTTP-fetched NZB differs from the decoded payload"
  fi
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --ca-certificate="$TLS/ca.pem" -d "$NT5/out2" -o got.bin "http://127.0.0.1:$HTTPPORT/good.nzb"
  expect_code "B-38: positional URL.nzb" 0 $?
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --ca-certificate="$TLS/ca.pem" -d "$NT5/out3" -o got.bin \
    --nzb="http://127.0.0.1:$HTTPPORT/redirect.nzb"
  expect_code "B-38: NZB URL 302 followed" 0 $?
  if cmp -s "$NT5/out3/got.bin" "$NT5/expected.bin"; then
    ok "B-38: redirected NZB is byte-exact"
  else
    bad "B-38: redirected NZB differs"
  fi
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --ca-certificate="$TLS/ca.pem" -d "$NT5/out4" -o got.bin \
    --nzb="http://127.0.0.1:$HTTPPORT/absent.nzb" >/dev/null 2>&1
  expect_code "B-38: NZB URL 404 fails (exit 3)" 3 $?
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --ca-certificate="$TLS/ca.pem" -d "$NT5/out5" -o got.bin \
    --nzb="http://127.0.0.1:$HTTPPORT/broken.nzb" >/dev/null 2>&1
  expect_code "B-38: a URL body that is not an NZB fails (exit 2)" 2 $?
  kill "$NNTP_PID" 2>/dev/null

  # Basic auth on the NZB fetch: --http-user/--http-passwd, not the NNTP credentials.
  NT6="$WORK/nntp6"
  mkdir -p "$NT6"
  HTTPPORT=$(free_port)
  start_nntp "$NT6" --http-port "$HTTPPORT" --http-user mirror --http-pass n3t
  wait_http "$HTTPPORT"
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --ca-certificate="$TLS/ca.pem" -d "$NT6/out" -o got.bin \
    --nzb="http://127.0.0.1:$HTTPPORT/good.nzb" >/dev/null 2>&1
  expect_code "B-38: NZB URL needs credentials (exit 3)" 3 $?
  if [ "$(nntp_stat "$NT6/stats.json" http_401)" -ge 1 ]; then
    ok "B-38: the HTTP fixture recorded the 401 challenge"
  else
    bad "B-38: no 401 was recorded for the unauthenticated NZB fetch"
  fi
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --http-user=mirror --http-passwd=n3t --ca-certificate="$TLS/ca.pem" \
    -d "$NT6/out2" -o got.bin --nzb="http://127.0.0.1:$HTTPPORT/good.nzb"
  expect_code "B-38: NZB URL with --http-user/--http-passwd" 0 $?
  if cmp -s "$NT6/out2/got.bin" "$NT6/expected.bin"; then
    ok "B-38: authenticated NZB fetch is byte-exact"
  else
    bad "B-38: authenticated NZB fetch differs"
  fi
  kill "$NNTP_PID" 2>/dev/null

  # HTTPS: the same NZB fetch over TLS, proving --ca-certificate and the CA policy apply.
  NT7="$WORK/nntp7"
  mkdir -p "$NT7"
  HTTPSPORT=$(free_port)
  start_nntp "$NT7" --https-port "$HTTPSPORT"
  for _ in $(seq 1 40); do
    curl -sS --cacert "$TLS/ca.pem" -o /dev/null "https://localhost:$HTTPSPORT/absent.nzb" 2>/dev/null && break
    sleep 0.1
  done
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --ca-certificate="$TLS/ca.pem" -d "$NT7/out" -o got.bin \
    --nzb="https://localhost:$HTTPSPORT/good.nzb"
  expect_code "B-38: NZB fetched over HTTPS" 0 $?
  if cmp -s "$NT7/out/got.bin" "$NT7/expected.bin"; then
    ok "B-38: HTTPS-fetched NZB is byte-exact"
  else
    bad "B-38: HTTPS-fetched NZB differs"
  fi
  kill "$NNTP_PID" 2>/dev/null

  # -- phase 2: STARTTLS on the plain port (RFC 4642), then AUTHINFO as usual.
  say "== B-38 phase 2: STARTTLS =="
  NT8="$WORK/nntp8"
  mkdir -p "$NT8"
  start_nntp "$NT8" --starttls
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-starttls --nntp-user=baria2 --nntp-pass=s3cret \
    --nntp-connections=2 --ca-certificate="$TLS/ca.pem" -d "$NT8/out" -o got.bin --nzb="$NT8/good.nzb"
  expect_code "B-38: download over STARTTLS" 0 $?
  if cmp -s "$NT8/out/got.bin" "$NT8/expected.bin"; then
    ok "B-38: STARTTLS run is byte-exact"
  else
    bad "B-38: STARTTLS run differs"
  fi
  if [ "$(nntp_stat "$NT8/stats.json" starttls)" -ge 2 ]; then
    ok "B-38: both pooled connections were upgraded by STARTTLS"
  else
    bad "B-38: STARTTLS upgrades were $(nntp_stat "$NT8/stats.json" starttls), wanted 2"
  fi
  if [ "$(nntp_stat "$NT8/stats.json" auth_failures)" -eq 0 ]; then
    ok "B-38: AUTHINFO succeeded over STARTTLS"
  else
    bad "B-38: AUTHINFO failed over STARTTLS"
  fi
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-starttls --nntp-user=baria2 --nntp-pass=wrong \
    --ca-certificate="$TLS/ca.pem" -d "$NT8/out2" -o got.bin --nzb="$NT8/good.nzb" >/dev/null 2>&1
  expect_code "B-38: AUTHINFO rejected over STARTTLS (exit 6)" 6 $?
  kill "$NNTP_PID" 2>/dev/null

  # A provider without a written port defaults to 119 once STARTTLS is on. Nothing listens
  # there, so the dial is refused and the message has to name the port it used.
  $BIN --nntp-starttls --nntp-server="127.0.0.1" --max-tries=1 \
    -d "$NT8/out3" -o got.bin --nzb="$NT8/good.nzb" >"$WORK/nntp8/port.out" 2>&1
  expect_code "B-38: STARTTLS provider without a port is unreachable" 6 $?
  if grep -q "127.0.0.1:119" "$WORK/nntp8/port.out"; then
    ok "B-38: --nntp-starttls defaulted the provider to port 119"
  else
    bad "B-38: STARTTLS default port was not 119 ($(head -1 "$WORK/nntp8/port.out"))"
  fi

  NT9="$WORK/nntp9"
  mkdir -p "$NT9"
  start_nntp "$NT9" --starttls --refuse-starttls 454
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-starttls --nntp-user=baria2 --nntp-pass=s3cret \
    --ca-certificate="$TLS/ca.pem" -d "$NT9/out" -o got.bin --nzb="$NT9/good.nzb" >/dev/null 2>&1
  expect_code "B-38: STARTTLS 454 fails cleanly (exit 6)" 6 $?
  kill "$NNTP_PID" 2>/dev/null

  NT10="$WORK/nntp10"
  mkdir -p "$NT10"
  start_nntp "$NT10" --starttls --refuse-starttls 500
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-starttls --nntp-user=baria2 --nntp-pass=s3cret \
    --ca-certificate="$TLS/ca.pem" -d "$NT10/out" -o got.bin --nzb="$NT10/good.nzb" >/dev/null 2>&1
  expect_code "B-38: STARTTLS 500 fails cleanly (exit 6)" 6 $?
  kill "$NNTP_PID" 2>/dev/null

  # -- phase 3: pipelined BODY commands.
  say "== B-38 phase 3: command pipelining =="
  NT11="$WORK/nntp11"
  mkdir -p "$NT11"
  start_nntp "$NT11"
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --nntp-connections=1 --nntp-pipeline=4 --ca-certificate="$TLS/ca.pem" \
    -d "$NT11/out" -o got.bin --nzb="$NT11/good.nzb"
  expect_code "B-38: pipelined NZB download" 0 $?
  if cmp -s "$NT11/out/got.bin" "$NT11/expected.bin"; then
    ok "B-38: pipelined run is byte-exact"
  else
    bad "B-38: pipelined run differs"
  fi
  NT_PIPE=$(nntp_stat "$NT11/stats.json" pipelined_max)
  if [ "$NT_PIPE" -gt 1 ]; then
    ok "B-38: --nntp-pipeline=4 kept $NT_PIPE BODY commands in flight"
  else
    bad "B-38: pipelining never had more than one command in flight ($NT_PIPE)"
  fi
  kill "$NNTP_PID" 2>/dev/null

  # --nntp-pipeline=0 is the documented spelling of "strictly sequential".
  NT13="$WORK/nntp13"
  mkdir -p "$NT13"
  start_nntp "$NT13"
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --nntp-connections=1 --nntp-pipeline=0 --ca-certificate="$TLS/ca.pem" \
    -d "$NT13/out" -o got.bin --nzb="$NT13/good.nzb"
  expect_code "B-38: --nntp-pipeline=0 downloads sequentially" 0 $?
  if cmp -s "$NT13/out/got.bin" "$NT13/expected.bin" \
     && [ "$(nntp_stat "$NT13/stats.json" pipelined_max)" -le 1 ]; then
    ok "B-38: --nntp-pipeline=0 kept one BODY in flight and stayed byte-exact"
  else
    bad "B-38: --nntp-pipeline=0 did not behave sequentially"
  fi
  kill "$NNTP_PID" 2>/dev/null

  # One 430 inside a pipeline must not desync the stream: the other articles still land at
  # their own offsets and the hole stays zero, then the run fails with exit 3.
  NT12="$WORK/nntp12"
  mkdir -p "$NT12"
  start_nntp "$NT12"
  $BIN -q --nntp-server="127.0.0.1:$NNTPPORT" --nntp-user=baria2 --nntp-pass=s3cret \
    --nntp-connections=1 --nntp-pipeline=8 --max-tries=1 --ca-certificate="$TLS/ca.pem" \
    -d "$NT12/out" -o got.bin --nzb="$NT12/pipelined.nzb" >/dev/null 2>&1
  expect_code "B-38: 430 inside the pipeline fails the run (exit 3)" 3 $?
  if python3 tests/nntp_pipelined_check.py "$NT12/out/got.bin.part" "$NT12/expected.bin" "$NT12/pipelined.nzb" >"$WORK/nntp12/check.log" 2>&1; then
    ok "B-38: pipelined 430 left every other article at its own offset ($(cat "$WORK/nntp12/check.log"))"
  else
    bad "B-38: pipelined 430 desynced the stream ($(cat "$WORK/nntp12/check.log"))"
  fi
  kill "$NNTP_PID" 2>/dev/null

  # -- phase 4: failover across providers, with per-provider credentials.
  say "== B-38 phase 4: multi-provider failover =="
  NTA="$WORK/nntp-a"
  NTB="$WORK/nntp-b"
  mkdir -p "$NTA" "$NTB"
  start_nntp "$NTA" --user "" --pass "" --hide-id "part2@baria2.test"
  PORA=$NNTPPORT
  start_nntp "$NTB" --user alt --pass other
  PORB=$NNTPPORT
  $BIN -q --nntp-server="127.0.0.1:$PORA" \
    --nntp-server="127.0.0.1:$PORB#alt:other" --nntp-connections=1 --max-tries=1 \
    --ca-certificate="$TLS/ca.pem" -d "$NTA/out" -o got.bin --nzb="$NTA/good.nzb"
  expect_code "B-38: 430 on provider 1 fetched from provider 2" 0 $?
  if cmp -s "$NTA/out/got.bin" "$NTA/expected.bin"; then
    ok "B-38: failover run is byte-exact"
  else
    bad "B-38: failover run differs"
  fi
  if [ "$(nntp_stat "$NTA/stats.json" missing_bodies)" -eq 1 ] \
     && [ "$(nntp_by_id "$NTB/stats.json" "part2@baria2.test")" -eq 1 ] \
     && [ "$(nntp_stat "$NTB/stats.json" bodies)" -eq 1 ]; then
    ok "B-38: provider 1 stayed primary and provider 2 served only the missing article"
  else
    bad "B-38: failover did not move the article to provider 2 (A missing=$(nntp_stat "$NTA/stats.json" missing_bodies), B bodies=$(nntp_stat "$NTB/stats.json" bodies))"
  fi
  kill "$NNTP_PID" 2>/dev/null

  # Every provider answers 430: exit 3, not the network code. Fresh directories, so the
  # counters read below belong to this pair only.
  NTC="$WORK/nntp-c1"
  NTD="$WORK/nntp-c2"
  mkdir -p "$NTC" "$NTD"
  start_nntp "$NTC" --user "" --pass "" --hide-id "part2@baria2.test"
  PORC=$NNTPPORT
  start_nntp "$NTD" --user "" --pass "" --hide-id "part2@baria2.test"
  PORD=$NNTPPORT
  $BIN -q --nntp-server="127.0.0.1:$PORC" --nntp-server="127.0.0.1:$PORD" \
    --nntp-connections=1 --max-tries=1 --ca-certificate="$TLS/ca.pem" \
    -d "$NTC/out2" -o got.bin --nzb="$NTC/good.nzb" >/dev/null 2>&1
  expect_code "B-38: 430 on every provider (exit 3)" 3 $?
  if [ "$(nntp_stat "$NTC/stats.json" missing_bodies)" -ge 1 ] \
     && [ "$(nntp_stat "$NTD/stats.json" missing_bodies)" -ge 1 ]; then
    ok "B-38: both providers were asked for the missing article"
  else
    bad "B-38: the second provider was never asked after provider 1 said 430"
  fi
  kill "$NNTP_PID" 2>/dev/null

  # No provider answers at all: exit 6 (both ports are free, so both dials are refused).
  DEAD1=$(free_port)
  DEAD2=$(free_port)
  $BIN -q --nntp-server="127.0.0.1:$DEAD1" --nntp-server="127.0.0.1:$DEAD2" \
    --max-tries=1 -d "$NTB/out2" -o got.bin --nzb="$NTB/good.nzb" >/dev/null 2>&1
  expect_code "B-38: every provider unreachable (exit 6)" 6 $?

  # A single provider still behaves exactly like the MVP: one flag, no credentials syntax.
  start_nntp "$NTB"
  PORB=$NNTPPORT
  $BIN -q --nntp-server="127.0.0.1:$PORB" --nntp-user=baria2 --nntp-pass=s3cret \
    --nntp-connections=2 --ca-certificate="$TLS/ca.pem" \
    -d "$NTB/out3" -o one.bin --nzb="$NTB/missing.nzb" >/dev/null 2>&1
  expect_code "B-38: single provider keeps the MVP exit code (exit 3)" 3 $?
  kill "$NNTP_PID" 2>/dev/null

  # More than four providers, and a provider spec without credentials: both are exit 2.
  $BIN -q --nntp-server=a:563 --nntp-server=b:563 --nntp-server=c:563 \
    --nntp-server=d:563 --nntp-server=e:563 -d "$NTA/out4" -o x.bin \
    --nzb="$NTA/good.nzb" >/dev/null 2>&1
  expect_code "B-38: more than 4 providers refused (exit 2)" 2 $?
  $BIN -q --nntp-server="news.example.net#nouser" -d "$NTA/out5" -o x.bin \
    --nzb="$NTA/good.nzb" >/dev/null 2>&1
  expect_code "B-38: '#' without USER:PASS refused (exit 2)" 2 $?

  # -- phase 5: credentials and providers from the environment.
  say "== B-38 phase 5: environment =="
  NTC="$WORK/nntp-c"
  mkdir -p "$NTC"
  start_nntp "$NTC"
  PORA=$NNTPPORT
  BARIA2_NNTP_SERVER="127.0.0.1:$PORA" BARIA2_NNTP_USER=baria2 BARIA2_NNTP_PASS=s3cret \
    $BIN -q --ca-certificate="$TLS/ca.pem" -d "$NTC/out" -o got.bin --nzb="$NTC/good.nzb"
  expect_code "B-38: provider and credentials from the environment" 0 $?
  if cmp -s "$NTC/out/got.bin" "$NTC/expected.bin"; then
    ok "B-38: env-provided provider is byte-exact"
  else
    bad "B-38: env-provided provider differs"
  fi
  # Flag > env: a dead BARIA2_NNTP_SERVER must not beat --nntp-server.
  BARIA2_NNTP_SERVER="127.0.0.1:$DEAD1" BARIA2_NNTP_USER=baria2 BARIA2_NNTP_PASS=s3cret \
    $BIN -q --nntp-server="127.0.0.1:$PORA" --ca-certificate="$TLS/ca.pem" \
    -d "$NTC/out2" -o got.bin --nzb="$NTC/good.nzb"
  expect_code "B-38: --nntp-server wins over BARIA2_NNTP_SERVER" 0 $?
  # Config file > env: the same, with ~/.baria2.toml holding the provider.
  CHOME="$WORK/nntp-c/home"
  mkdir -p "$CHOME"
  printf 'nntp-server = "127.0.0.1:%s"\n' "$PORA" > "$CHOME/.baria2.toml"
  BARIA2_NNTP_SERVER="127.0.0.1:$DEAD2" BARIA2_NNTP_USER=baria2 BARIA2_NNTP_PASS=s3cret \
    HOME="$CHOME" $BIN -q --ca-certificate="$TLS/ca.pem" \
    -d "$NTC/out3" -o got.bin --nzb="$NTC/good.nzb"
  expect_code "B-38: config file wins over BARIA2_NNTP_SERVER" 0 $?
  # And the credentials alone come from the environment when no flag/config names them.
  BARIA2_NNTP_USER=baria2 BARIA2_NNTP_PASS=s3cret \
    $BIN -q --nntp-server="127.0.0.1:$PORA" --ca-certificate="$TLS/ca.pem" \
    -d "$NTC/out4" -o got.bin --nzb="$NTC/good.nzb"
  expect_code "B-38: BARIA2_NNTP_USER/_PASS feed AUTHINFO" 0 $?
  # A wrong env password is still a failure, so the values are really used.
  BARIA2_NNTP_USER=baria2 BARIA2_NNTP_PASS=wrong \
    $BIN -q --nntp-server="127.0.0.1:$PORA" --ca-certificate="$TLS/ca.pem" \
    -d "$NTC/out5" -o got.bin --nzb="$NTC/good.nzb" >/dev/null 2>&1
  expect_code "B-38: a wrong BARIA2_NNTP_PASS fails (exit 6)" 6 $?
  kill "$NNTP_PID" 2>/dev/null
else
  say "  skip B-38 NNTP: needs an OpenSSL 3 python (TLS 1.3) and the suite's test certificate"
fi

say "== input file (-i) =="
BATCH="$WORK/batch.txt"
cat > "$BATCH" <<EOF
# comments and blank lines are ignored

$BASE/file.bin
  dir=$WORK/bt1
  out=one.bin
  split=4
  max-connection-per-server=4
EOF
# the mirror pair needs a real tab between the URIs
printf '%s\t%s\n  dir=%s\n  out=two.bin\n' \
  "http://127.0.0.1:9/dead.bin" "$BASE/chunked.bin" "$WORK/bt2" >> "$BATCH"
$BIN -q -i "$BATCH"
expect_code "batch file: two entries, per-entry options, dead mirror" 0 $?
cmp_hash "batch entry 1 matches curl" "$WORK/bt1/one.bin"
if [ -f "$WORK/bt2/two.bin" ] && [ "$(shasum -a 256 "$WORK/bt2/two.bin" | cut -d' ' -f1)" = "$REF" ]; then
  ok "mirror fallback downloaded the second URI"
else
  bad "mirror fallback failed"
fi

printf '%s\n  dir=%s\n  out=stdin.bin\n' "$BASE/file.bin" "$WORK/bt3" | $BIN -q -i -
expect_code "stdin (-i -)" 0 $?
cmp_hash "stdin entry matches curl" "$WORK/bt3/stdin.bin"

# one bad entry must not stop the rest, and the exit code reports the failure
cat > "$WORK/batch-mixed.txt" <<EOF
$BASE/missing.bin
  dir=$WORK/bt4
$BASE/file.bin
  dir=$WORK/bt4
  out=ok.bin
EOF
$BIN -q -i "$WORK/batch-mixed.txt" >/dev/null 2>&1
expect_code "one failing entry is reported (3)" 3 $?
cmp_hash "the other entry still completed" "$WORK/bt4/ok.bin"

printf '%s\n  bogus=1\n' "$BASE/file.bin" > "$WORK/batch-bad.txt"
$BIN -i "$WORK/batch-bad.txt" >/dev/null 2>&1
expect_code "unknown option in the input file" 2 $?

say "== checksum =="
REF256=$(shasum -a 256 "$WORK/ref.bin" | cut -d' ' -f1)
REF1=$(shasum -a 1 "$WORK/ref.bin" | cut -d' ' -f1)
REFMD5=$(python3 -c 'import hashlib,sys;print(hashlib.md5(open(sys.argv[1],"rb").read()).hexdigest())' "$WORK/ref.bin")

$BIN -q -d "$WORK/ck1" --checksum=sha-256="$REF256" "$BASE/file.bin"
expect_code "sha-256 matches" 0 $?
cmp_hash "verified file is byte-exact" "$WORK/ck1/file.bin"

$BIN -q -d "$WORK/ck2" --checksum=sha-1="$REF1" "$BASE/file.bin"
expect_code "sha-1 matches" 0 $?

$BIN -q -d "$WORK/ck3" --checksum=md5="$REFMD5" "$BASE/file.bin"
expect_code "md5 matches" 0 $?

ZERO64=$(python3 -c 'print("0"*64)')
$BIN -q -d "$WORK/ck4" --checksum=sha-256="$ZERO64" "$BASE/file.bin" >/dev/null 2>&1
expect_code "wrong checksum is reported (32)" 32 $?
if [ -e "$WORK/ck4/file.bin" ]; then
  bad "mismatched file was left on disk"
else
  ok "mismatched file removed"
fi

$BIN -q --checksum=bogus "$BASE/file.bin" >/dev/null 2>&1
expect_code "malformed checksum spec" 2 $?

printf '%s\n  dir=%s\n  out=good.bin\n  checksum=sha-256=%s\n' \
  "$BASE/file.bin" "$WORK/ck5" "$REF256" > "$WORK/ckb.txt"
$BIN -q -i "$WORK/ckb.txt"
expect_code "batch entry checksum passes" 0 $?
cmp_hash "batch-verified file is byte-exact" "$WORK/ck5/good.bin"

printf '%s\n  dir=%s\n  out=bad.bin\n  checksum=sha-1=%s\n' \
  "$BASE/file.bin" "$WORK/ck6" "0000000000000000000000000000000000000000" > "$WORK/ckc.txt"
$BIN -q -i "$WORK/ckc.txt" >/dev/null 2>&1
expect_code "batch entry checksum fails (32)" 32 $?
if [ -e "$WORK/ck6/bad.bin" ]; then bad "batch mismatch left the file"; else ok "batch mismatch removed the file"; fi

say "== streaming md5 (B-21) =="
# The incremental core's equality with the stdlib's one-shot md5 is proven directly: the RFC
# vectors, every length 0..255 and a 3 MiB body fed at odd boundaries. The suite then proves
# --checksum=md5 lands on that path: a normal download still verifies, a wrong digest still
# exits 32, and a file past the old 512 MiB ceiling is hashed instead of refused.
B21_BLOOD=${BLOOD:-$HOME/.blood/bin/blood}
if [ -x "$B21_BLOOD" ]; then
  for b21_case in "rfc 1321 vectors" "agrees with std.crypto.md5 for 0..255 bytes" "streams a multi-MiB body across odd chunk sizes"; do
    if "$B21_BLOOD" test "baria2.md5.${b21_case}" --engine native > "$WORK/b21-unit.log" 2>&1; then
      ok "B-21: ${b21_case}"
    else
      bad "B-21: ${b21_case}"
      tail -n 4 "$WORK/b21-unit.log" | sed 's/^/       /'
    fi
  done
else
  say "  skip B-21 md5 unit tests: no blood toolchain at $B21_BLOOD"
fi

BADMD5="00000000000000000000000000000000"
$BIN -q -d "$WORK/ck7" --checksum=md5="$BADMD5" "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-21: a wrong md5 on a normal download exits 32" 32 $?
if [ -e "$WORK/ck7/file.bin" ]; then bad "B-21: the md5-mismatched file was left"; else ok "B-21: the md5-mismatched file was removed"; fi

# Past the old ceiling: a 600 MiB sparse file (python writes it with truncate, so the suite
# costs no disk) must hash in the same 1 MiB loop sha-1/sha-256 use. The elapsed time is
# reported: it is a few seconds, which is why a full >512 MiB case fits in the suite.
SPARSE="$WORK/sparse.bin"
SPARSE_MD5=$(python3 - "$SPARSE" <<'PY'
import hashlib, sys
path = sys.argv[1]
size = 600 * 1024 * 1024
with open(path, "wb") as f:
    f.truncate(size)
h = hashlib.md5()
left = size
with open(path, "rb") as f:
    while left:
        chunk = f.read(min(8 << 20, left))
        h.update(chunk)
        left -= len(chunk)
print(h.hexdigest())
PY
)
B21_T0=$SECONDS
$BIN -q --check-integrity=true --checksum=md5="$SPARSE_MD5" "$SPARSE" > "$WORK/b21-sparse.log" 2>&1
B21_CODE=$?
B21_DT=$((SECONDS - B21_T0))
expect_code "B-21: a 600 MiB sparse file hashes and verifies (was refused above 512 MiB)" 0 $B21_CODE
if grep -qi "over 512 MiB" "$WORK/b21-sparse.log"; then
  bad "B-21: the read-whole size refusal is still on the md5 path"
else
  ok "B-21: no size refusal on the md5 path"
fi
say "       600 MiB md5 took ${B21_DT}s"
$BIN -q --check-integrity=true --checksum=md5="$BADMD5" "$SPARSE" >/dev/null 2>&1
expect_code "B-21: the same 600 MiB file with a wrong md5 is 32, not a refusal" 32 $?

# sha-1 and sha-256 keep their own streaming path and exit codes.
$BIN -q --check-integrity=true --checksum=sha-256="$REF256" "$WORK/ref.bin" >/dev/null 2>&1
expect_code "B-21: sha-256 verify-only is unchanged" 0 $?
$BIN -q -d "$WORK/ck8" --checksum=sha-1="0000000000000000000000000000000000000000" "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-21: a wrong sha-1 still exits 32" 32 $?

say "== chunked upload =="
# A port in the Linux ephemeral range can already belong to an outbound connection on a CI
# runner: binding it fails, every upload then dies with "cannot connect", and only that job goes
# red. Ask the kernel for a free one and wait until it answers.
UP_PORT=$(free_port)
python3 tests/upload_server.py --port "$UP_PORT" --header-log "$WORK/uhdr.log" > "$WORK/up.log" 2>&1 &
UPJOB=$!
wait_port "$UP_PORT"
UPURL="http://127.0.0.1:$UP_PORT/upload"
head -c 524288 /dev/urandom > "$WORK/up.bin"
UP_SHA=$(shasum -a 256 "$WORK/up.txt.tmp" 2>/dev/null | cut -d' ' -f1)
UP_SHA=$(python3 -c "import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],'rb').read()).hexdigest())" "$WORK/up.bin")
up_json() { curl -s "http://127.0.0.1:$UP_PORT/status?session=$1"; }
up_field() { up_json "$1" | python3 -c "import json,sys;print(json.load(sys.stdin)['$2'])"; }

$BIN -q --upload="$UPURL" --file="$WORK/up.bin" --chunk-size=128K --upload-session=basic
expect_code "upload in four chunks" 0 $?
if [ "$(up_field basic chunks)" = "4" ] && [ "$(up_field basic complete)" = "True" ]; then
  ok "the server reassembled all four chunks"
else
  bad "server saw $(up_field basic chunks) chunk(s), complete=$(up_field basic complete)"
fi
if [ "$(up_field basic sha256)" = "$UP_SHA" ]; then
  ok "the reassembled file matches the source digest"
else
  bad "the server assembled different bytes"
fi

# headers must reach the upload POSTs too (the server ignores unknown ones)
$BIN -q --upload="$UPURL" --file="$WORK/up.bin" --chunk-size=256K --upload-session=hdrtest \
  --header "X-Up: yes" --user-agent "ua-up/7"
expect_code "upload with custom headers" 0 $?
grep -q "^X-Up: yes$" "$WORK/uhdr.log" && ok "custom header reached the upload POST" || bad "custom header missing on upload"
grep -q "^User-Agent: ua-up/7$" "$WORK/uhdr.log" && ok "upload User-Agent sent" || bad "upload User-Agent missing"
if [ "$(up_field hdrtest complete)" = "True" ]; then
  ok "the header upload completed"
else
  bad "the header upload did not complete"
fi

# B-01: one worker, four chunks, one TCP connection.
$BIN -q --upload="$UPURL" --file="$WORK/up.bin" --chunk-size=128K --upload-session=ka --upload-concurrency=1
expect_code "B-01: four chunks over one worker" 0 $?
UP_CONNS=$(up_field ka connections)
UP_REQS=$(up_field ka requests)
if [ "$UP_REQS" = "4" ] && [ "$UP_CONNS" = "1" ]; then
  ok "B-01: 4 chunk POSTs reused 1 connection"
else
  bad "B-01: $UP_REQS POSTs used $UP_CONNS connection(s)"
fi
if [ "$(up_field ka complete)" = "True" ] && [ "$(up_field ka sha256)" = "$UP_SHA" ]; then
  ok "B-01: the reused-connection upload reassembled byte-exactly"
else
  bad "B-01: the reused-connection upload is wrong"
fi

# Two workers must not share a socket, and must not open one per chunk either.
$BIN -q --upload="$UPURL" --file="$WORK/up.bin" --chunk-size=128K --upload-session=ka2 --upload-concurrency=2
expect_code "B-01: two upload workers" 0 $?
UP2_CONNS=$(up_field ka2 connections)
UP2_REQS=$(up_field ka2 requests)
if [ "$UP2_REQS" = "4" ] && [ "$UP2_CONNS" -le 2 ]; then
  ok "B-01: 4 chunk POSTs over 2 workers reused $UP2_CONNS connection(s)"
else
  bad "B-01: $UP2_REQS POSTs over 2 workers used $UP2_CONNS connection(s)"
fi

# a refused chunk stops immediately and records what did land
$BIN -q --upload="$UPURL?reject_once=2" --file="$WORK/up.bin" --chunk-size=128K --upload-session=resume
expect_code "a refused chunk stops with exit 3" 3 $?
if grep -q "^done=0,1,3" "$WORK/up.bin.baria2-upload" 2>/dev/null; then
  ok "the sidecar records the chunks that landed"
else
  bad "sidecar missing or wrong: $(tail -1 "$WORK/up.bin.baria2-upload" 2>/dev/null)"
fi
BEFORE=$(up_field resume requests)
$BIN -q --upload="$UPURL?reject_once=2" --file="$WORK/up.bin" --chunk-size=128K --upload-session=resume
expect_code "resuming finishes the upload" 0 $?
AFTER=$(up_field resume requests)
if [ "$((AFTER - BEFORE))" = "1" ]; then
  ok "the rerun sent exactly one chunk, the missing one"
else
  bad "the rerun sent $((AFTER - BEFORE)) chunk(s) instead of 1"
fi
if [ ! -f "$WORK/up.bin.baria2-upload" ]; then
  ok "the sidecar is removed once everything is up"
else
  bad "the sidecar survived a completed upload"
fi

# a 500 is transient: it is retried inside the same run
$BIN -q --upload="$UPURL?fail_once=1" --file="$WORK/up.bin" --chunk-size=128K --upload-session=retry
expect_code "a transient 500 is retried in the same run" 0 $?
if [ "$(up_field retry complete)" = "True" ]; then
  ok "the retried upload is complete"
else
  bad "the retry did not complete the upload"
fi

# the server's own digest is the authority: a mismatch fails the run
$BIN -q --upload="$UPURL?corrupt=1" --file="$WORK/up.bin" --chunk-size=128K --upload-session=bad >/dev/null 2>&1
expect_code "a wrong server digest is exit 32" 32 $?

say "== S3 multipart upload (B-11) =="
up_s3_json() { curl -s "http://127.0.0.1:$UP_PORT/status?key=$1"; }
up_s3_field() { up_s3_json "$1" | python3 -c "import json,sys;print(json.load(sys.stdin)['$2'])"; }

$BIN -q --upload="$UPURL/s3obj1" --file="$WORK/up.bin" --chunk-size=128K --upload-style=s3 --upload-concurrency=2
expect_code "s3 multipart in four parts" 0 $?
if [ "$(up_s3_field /upload/s3obj1 parts)" = "4" ] && [ "$(up_s3_field /upload/s3obj1 complete)" = "True" ]; then
  ok "the server completed the multipart upload"
else
  bad "parts=$(up_s3_field /upload/s3obj1 parts) complete=$(up_s3_field /upload/s3obj1 complete)"
fi
if [ "$(up_s3_field /upload/s3obj1 sha256)" = "$UP_SHA" ] && [ "$(up_s3_field /upload/s3obj1 bytes)" = "524288" ]; then
  ok "the four parts reassembled byte-exactly"
else
  bad "the assembled object differs ($(up_s3_field /upload/s3obj1 bytes) bytes)"
fi
if [ "$(up_s3_field /upload/s3obj1 etag_count)" = "4" ]; then
  ok "every part's ETag reached CompleteMultipartUpload"
else
  bad "completion carried $(up_s3_field /upload/s3obj1 etag_count) ETag(s)"
fi
if [ "$(up_s3_field /upload/s3obj1 complete_calls)" = "1" ] && [ "$(up_s3_field /upload/s3obj1 abort_calls)" = "0" ]; then
  ok "complete was called once and nothing was aborted"
else
  bad "complete_calls=$(up_s3_field /upload/s3obj1 complete_calls) abort_calls=$(up_s3_field /upload/s3obj1 abort_calls)"
fi
if [ ! -f "$WORK/up.bin.baria2-upload" ]; then
  ok "s3 mode writes no resume sidecar"
else
  bad "s3 mode left a sidecar behind"
fi

# a refused part is fatal: the upload is aborted, never completed
$BIN -q --upload="$UPURL/s3obj2?reject_part=3" --file="$WORK/up.bin" --chunk-size=128K --upload-style=s3 --upload-concurrency=2
expect_code "a refused part stops with exit 3" 3 $?
if [ "$(up_s3_field /upload/s3obj2 aborted)" = "True" ] && [ "$(up_s3_field /upload/s3obj2 complete_calls)" = "0" ]; then
  ok "a fatal part failure aborted the upload"
else
  bad "aborted=$(up_s3_field /upload/s3obj2 aborted) complete_calls=$(up_s3_field /upload/s3obj2 complete_calls)"
fi

# a 500 on a part is transient: retried inside the same run
$BIN -q --upload="$UPURL/s3obj3?fail_part=2" --file="$WORK/up.bin" --chunk-size=128K --upload-style=s3 --upload-concurrency=1
expect_code "a transient part failure is retried" 0 $?
if [ "$(up_s3_field /upload/s3obj3 complete)" = "True" ] && [ "$(up_s3_field /upload/s3obj3 sha256)" = "$UP_SHA" ]; then
  ok "the retried part upload is byte-exact"
else
  bad "the retried part upload is wrong"
fi

# usage errors
$BIN -q --upload="$UPURL/s3obj4" --file="$WORK/up.bin" --upload-style=carrier-pigeon >/dev/null 2>&1
expect_code "an unknown --upload-style" 2 $?
$BIN -q --upload="$UPURL" --file="$WORK/up.bin" --chunk-size=abc >/dev/null 2>&1
expect_code "a malformed --chunk-size" 2 $?
$BIN -q --upload="$UPURL" --file="$WORK/does-not-exist.bin" --chunk-size=1K >/dev/null 2>&1
expect_code "a missing source file" 9 $?

kill "$UPJOB" 2>/dev/null; wait "$UPJOB" 2>/dev/null

say "== upload from stdin (B-12) =="
# A dedicated receiver on a free port with its own --dir, so this section cannot collide with
# the fixed-port upload server above or with a parallel suite.
SHPORT=$(free_port)
python3 tests/upload_server.py --port "$SHPORT" --header-log "$WORK/shd.log" > "$WORK/shup.log" 2>&1 &
SHJOB=$!
for _ in $(seq 1 30); do grep -q "upload server" "$WORK/shup.log" 2>/dev/null && break; sleep 0.2; done
SHURL="http://127.0.0.1:$SHPORT/upload"
sh_json() { curl -s "http://127.0.0.1:$SHPORT/status?session=$1"; }
sh_field() { sh_json "$1" | python3 -c "import json,sys;print(json.load(sys.stdin)['$2'])"; }
sh_s3_field() { curl -s "http://127.0.0.1:$SHPORT/status?key=$1" | python3 -c "import json,sys;print(json.load(sys.stdin)['$2'])"; }

head -c 300 /dev/urandom > "$WORK/stdin.src"
SH_SHA=$(shasum -a 256 "$WORK/stdin.src" | cut -d' ' -f1)
mkdir -p "$WORK/stdin1"
# One worker, so the X-Chunk-SHA256 headers arrive in chunk order for the digest assertion below.
head -c 300 /dev/urandom | tee "$WORK/stdin.src" | \
  $BIN -q --upload="$SHURL" --file=- --chunk-size=64 --upload-session=stdin1 \
    --upload-concurrency=1 -d "$WORK/stdin1"
expect_code "stdin upload in five chunks" 0 $?
SH_SHA=$(shasum -a 256 "$WORK/stdin.src" | cut -d' ' -f1)
if [ "$(sh_field stdin1 complete)" = "True" ] && [ "$(sh_field stdin1 sha256)" = "$SH_SHA" ]; then
  ok "the server reassembled a pipe byte-exactly"
else
  bad "stdin reassembly differs: $(sh_json stdin1)"
fi
if [ ! -f "$WORK/stdin1/baria2-stdin.bin" ]; then
  ok "the stdin spool is removed once uploaded"
else
  bad "the stdin spool survived a completed upload"
fi
# B-12: each chunk's digest must describe the on-disk bytes that request carried.
python3 - "$WORK/stdin.src" "$WORK/shd.log" <<'PY'
import hashlib, sys
data = open(sys.argv[1], 'rb').read()
want = [hashlib.sha256(data[i:i + 64]).hexdigest() for i in range(0, len(data), 64)]
got = [line.split(':', 1)[1].strip() for line in open(sys.argv[2])
       if line.lower().startswith('x-chunk-sha256')]
sys.exit(0 if got == want else 1)
PY
if [ $? = 0 ]; then
  ok "every chunk carried the SHA-256 of its on-disk bytes"
else
  bad "X-Chunk-SHA256 headers do not match the source chunks"
fi

# Two workers over a multi-chunk pipe: same bytes, same contract.
mkdir -p "$WORK/stdin2"
cat "$WORK/stdin.src" | \
  $BIN -q --upload="$SHURL" --file=- --chunk-size=64 --upload-session=stdin2 \
    --upload-concurrency=2 -d "$WORK/stdin2"
expect_code "stdin upload over two workers" 0 $?
if [ "$(sh_field stdin2 chunks)" = "5" ] && [ "$(sh_field stdin2 sha256)" = "$SH_SHA" ]; then
  ok "the two-worker stdin upload reassembled byte-exactly"
else
  bad "two-worker stdin upload is wrong: $(sh_json stdin2)"
fi

# The multipart framing owns exactly one CRLF at each end of a part: a body that itself ends in
# 0x0a or 0x0d must survive the parser byte-for-byte (the fixture used to strip() it).
for SH_TAIL in 0a 0d; do
  python3 - "$WORK/stdin.tail$SH_TAIL" "$SH_TAIL" <<'PY'
import sys
open(sys.argv[1], 'wb').write(bytes((i * 7 + 3) % 251 + 1 for i in range(299)) + bytes([int(sys.argv[2], 16)]))
PY
  mkdir -p "$WORK/stdin_tail$SH_TAIL"
  "$BIN" -q --upload="$SHURL" --file="$WORK/stdin.tail$SH_TAIL" --chunk-size=64 \
    --upload-session="tail$SH_TAIL" -d "$WORK/stdin_tail$SH_TAIL" > /dev/null 2>&1
  SH_TAIL_RC=$?
  SH_TAIL_SHA=$(shasum -a 256 "$WORK/stdin.tail$SH_TAIL" | cut -d' ' -f1)
  if [ "$SH_TAIL_RC" = 0 ] && [ "$(sh_field tail$SH_TAIL sha256)" = "$SH_TAIL_SHA" ]; then
    ok "a body ending in 0x$SH_TAIL survives the multipart framing"
  else
    bad "a body ending in 0x$SH_TAIL was altered (exit $SH_TAIL_RC, $(sh_json tail$SH_TAIL))"
  fi
done

# An empty pipe is a usage error, before any network I/O.
mkdir -p "$WORK/stdin3"
printf '' | \
  $BIN -q --upload="$SHURL" --file=- --chunk-size=64 --upload-session=stdinempty -d "$WORK/stdin3"
expect_code "empty stdin" 2 $?
if [ -z "$(ls -A "$WORK/stdin3")" ]; then
  ok "empty stdin left no spool behind"
else
  bad "empty stdin left: $(ls -A "$WORK/stdin3")"
fi
if [ "$(sh_field stdinempty requests)" = "0" ]; then
  ok "empty stdin sent nothing"
else
  bad "empty stdin reached the server"
fi

# The S3 path reads the same spool, so a pipe works there too.
mkdir -p "$WORK/stdin4"
head -c 300 /dev/urandom | tee "$WORK/stdin4.src" | \
  $BIN -q --upload="$SHURL/s3stdin" --file=- --chunk-size=64 --upload-style=s3 \
    --upload-concurrency=2 -d "$WORK/stdin4"
expect_code "stdin upload with --upload-style=s3" 0 $?
SH4_SHA=$(shasum -a 256 "$WORK/stdin4.src" | cut -d' ' -f1)
if [ "$(sh_s3_field /upload/s3stdin complete)" = "True" ] && \
   [ "$(sh_s3_field /upload/s3stdin sha256)" = "$SH4_SHA" ] && \
   [ "$(sh_s3_field /upload/s3stdin parts)" = "5" ]; then
  ok "the S3 multipart upload from stdin reassembled byte-exactly"
else
  bad "stdin S3 upload is wrong: $(sh_s3_field /upload/s3stdin complete)/$(sh_s3_field /upload/s3stdin bytes)"
fi
if [ ! -f "$WORK/stdin4/baria2-stdin.bin" ]; then
  ok "the S3 stdin spool is removed once completed"
else
  bad "the S3 stdin spool survived a completed upload"
fi
kill "$SHJOB" 2>/dev/null; wait "$SHJOB" 2>/dev/null

say "== socks5 proxy =="
# Free ports, so two suites on different PORTs do not fight over the proxy sockets.
PROXYPORT=$(free_port)
AUTHPORT=$(free_port)
python3 tests/proxy.py --port "$PROXYPORT" > "$WORK/proxy.log" 2>&1 &
PROXYJOB=$!
for _ in $(seq 1 20); do grep -q "listening" "$WORK/proxy.log" 2>/dev/null && break; sleep 0.2; done

$BIN -q -d "$WORK/socks1" --socks="127.0.0.1:$PROXYPORT" "http://localhost:$PORT/file.bin"
expect_code "http download through a SOCKS5 proxy" 0 $?
cmp_hash "proxied download matches the server" "$WORK/socks1/file.bin"

# the hostname has to travel inside the SOCKS request: that is the whole point of ATYP=domain
if grep -q "CONNECT atyp=3(domain) host=localhost" "$WORK/proxy.log"; then
  ok "the proxy resolved the hostname itself (ATYP=domain)"
else
  bad "the hostname was not sent as a domain (DNS would leak)"
fi

# an IP literal must go as ATYP=ipv4, not as a fake domain
$BIN -q -d "$WORK/socks2" --socks="127.0.0.1:$PROXYPORT" "http://127.0.0.1:$PORT/file.bin"
if grep -q "CONNECT atyp=1(ipv4) host=127.0.0.1" "$WORK/proxy.log"; then
  ok "an IP literal is sent as ATYP=ipv4"
else
  bad "IP literals are not encoded as ipv4"
fi

# a dead proxy must fail loudly instead of falling back to a direct connection
$BIN -q -d "$WORK/socks3" --socks=127.0.0.1:1 "$BASE/file.bin" >/dev/null 2>&1
expect_code "an unreachable proxy fails instead of going direct" 6 $?
if [ ! -f "$WORK/socks3/file.bin" ]; then
  ok "nothing was downloaded when the proxy was down"
else
  bad "the download bypassed a dead proxy"
fi

# username/password auth (RFC 1929)
python3 tests/proxy.py --port "$AUTHPORT" --auth user:secret > "$WORK/proxy-auth.log" 2>&1 &
AUTHJOB=$!
for _ in $(seq 1 20); do grep -q "listening" "$WORK/proxy-auth.log" 2>/dev/null && break; sleep 0.2; done
$BIN -q -d "$WORK/socks4" --socks="127.0.0.1:$AUTHPORT" --socks-user=user --socks-password=secret "http://localhost:$PORT/file.bin"
expect_code "SOCKS5 with username/password" 0 $?
$BIN -q -d "$WORK/socks5" --socks="127.0.0.1:$AUTHPORT" --socks-user=user --socks-password=wrong "http://localhost:$PORT/file.bin" >/dev/null 2>&1
expect_code "a wrong password is refused" 6 $?
kill "$AUTHJOB" 2>/dev/null; wait "$AUTHJOB" 2>/dev/null
kill "$PROXYJOB" 2>/dev/null; wait "$PROXYJOB" 2>/dev/null

say "== proxy selection and bypass (B-34) =="
# aria2's names: --http-proxy/--https-proxy per scheme, --all-proxy for the rest, --proxy-bypass
# for hosts that must not be tunneled and --no-proxy to ignore the lot. The proxy logs every
# CONNECT it accepts, so "the proxy saw nothing" is observable, not inferred.
# The TLS server is restarted here: the TLS section shut its own down.
TLSB34=""
if [ -n "$TLSPY" ]; then
  "$TLSPY" tests/server.py --port "$TLSPORT" --size "$BODY_SIZE" --tls-cert "$TLS/srv.pem" --tls-key "$TLS/srv.key" >"$WORK/tls-server-b34.log" 2>&1 &
  TLSB34=$!
  for _ in $(seq 1 60); do
    curl -sS --cacert "$TLS/ca.pem" -o /dev/null "https://localhost:$TLSPORT/missing" 2>/dev/null && break
    sleep 0.1
  done
fi
python3 tests/proxy.py --port "$PROXYPORT" > "$WORK/proxy-b34.log" 2>&1 &
B34JOB=$!
for _ in $(seq 1 20); do grep -q "listening" "$WORK/proxy-b34.log" 2>/dev/null && break; sleep 0.2; done
b34_connects() { grep -c "CONNECT" "$WORK/proxy-b34.log" 2>/dev/null || true; }

$BIN -q -d "$WORK/b34-http" --http-proxy="127.0.0.1:$PROXYPORT" "http://localhost:$PORT/file.bin"
expect_code "B-34: an http URL uses --http-proxy" 0 $?
cmp_hash "B-34: --http-proxy download is byte-exact" "$WORK/b34-http/file.bin"
grep -q "CONNECT atyp=3(domain) host=localhost port=$PORT" "$WORK/proxy-b34.log" \
  && ok "B-34: the http request arrived at the proxy" \
  || bad "B-34: --http-proxy was not used for an http URL"

# an https URL uses --https-proxy (and completes TLS through the tunnel)
if [ -n "$TLSPY" ]; then
  before=$(b34_connects)
  $BIN -q -d "$WORK/b34-https" --ca-certificate="$TLS/ca.pem" --https-proxy="127.0.0.1:$PROXYPORT" "$SBASE/file.bin"
  expect_code "B-34: an https URL uses --https-proxy" 0 $?
  cmp_hash "B-34: --https-proxy download is byte-exact" "$WORK/b34-https/file.bin"
  if [ "$(b34_connects)" -gt "$before" ]; then
    ok "B-34: the https request arrived at the proxy"
  else
    bad "B-34: --https-proxy was not used for an https URL"
  fi

  # a scheme-specific proxy wins over --all-proxy, even when it is the dead one
  $BIN -q -d "$WORK/b34-prec-https" --ca-certificate="$TLS/ca.pem" \
    --https-proxy=127.0.0.1:1 --all-proxy="127.0.0.1:$PROXYPORT" "$SBASE/file.bin" >/dev/null 2>&1
  expect_code "B-34: --https-proxy wins over --all-proxy" 6 $?
else
  say "  skip https proxy: no TLS 1.3-capable python (see the TLS section)"
fi

# --all-proxy covers both schemes when nothing more specific is set
before=$(b34_connects)
$BIN -q -d "$WORK/b34-all-http" --all-proxy="127.0.0.1:$PROXYPORT" "http://127.0.0.1:$PORT/file.bin"
expect_code "B-34: --all-proxy covers http" 0 $?
cmp_hash "B-34: --all-proxy http download is byte-exact" "$WORK/b34-all-http/file.bin"
after_http=$(b34_connects)
if [ "$after_http" -gt "$before" ]; then
  ok "B-34: the http request went through --all-proxy"
else
  bad "B-34: --all-proxy was not used for http"
fi
if [ -n "$TLSPY" ]; then
  $BIN -q -d "$WORK/b34-all-https" --ca-certificate="$TLS/ca.pem" --all-proxy="127.0.0.1:$PROXYPORT" "$SBASE/file.bin"
  expect_code "B-34: --all-proxy covers https" 0 $?
  cmp_hash "B-34: --all-proxy https download is byte-exact" "$WORK/b34-all-https/file.bin"
  if [ "$(b34_connects)" -gt "$after_http" ]; then
    ok "B-34: the https request went through --all-proxy"
  else
    bad "B-34: --all-proxy was not used for https"
  fi
fi

$BIN -q -d "$WORK/b34-prec-http" --http-proxy=127.0.0.1:1 --all-proxy="127.0.0.1:$PROXYPORT" "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-34: --http-proxy wins over --all-proxy" 6 $?

# a bypassed host must not touch the proxy at all, while its neighbour still does
before=$(b34_connects)
$BIN -q -d "$WORK/b34-bypass" --all-proxy="127.0.0.1:$PROXYPORT" --proxy-bypass="localhost" "http://localhost:$PORT/file.bin"
expect_code "B-34: a bypassed host connects directly" 0 $?
cmp_hash "B-34: the bypassed download is byte-exact" "$WORK/b34-bypass/file.bin"
if [ "$(b34_connects)" -eq "$before" ]; then
  ok "B-34: the proxy saw no request for the bypassed host"
else
  bad "B-34: the bypassed host was still tunneled"
fi
$BIN -q -d "$WORK/b34-bypass2" --all-proxy="127.0.0.1:$PROXYPORT" --proxy-bypass="localhost" "http://127.0.0.1:$PORT/file.bin"
expect_code "B-34: another host still uses the proxy" 0 $?
cmp_hash "B-34: the proxied download is byte-exact" "$WORK/b34-bypass2/file.bin"
if [ "$(b34_connects)" -gt "$before" ]; then
  ok "B-34: the non-bypassed host did reach the proxy"
else
  bad "B-34: the proxy saw nothing for the host that should have been tunneled"
fi

# the same decision by CIDR, and with a list mixing all three forms
before=$(b34_connects)
$BIN -q -d "$WORK/b34-cidr" --all-proxy="127.0.0.1:$PROXYPORT" --proxy-bypass="10.0.0.0/8, 127.0.0.0/8" "http://127.0.0.1:$PORT/file.bin"
expect_code "B-34: a CIDR bypass connects directly" 0 $?
cmp_hash "B-34: the CIDR-bypassed download is byte-exact" "$WORK/b34-cidr/file.bin"
if [ "$(b34_connects)" -eq "$before" ]; then
  ok "B-34: the proxy saw nothing for a CIDR-bypassed address"
else
  bad "B-34: a CIDR-bypassed address was tunneled"
fi

# --no-proxy ignores a configured proxy: a dead one proves nothing was dialled through it
$BIN -q -d "$WORK/b34-noproxy" --socks=127.0.0.1:1 --all-proxy=127.0.0.1:1 --no-proxy "$BASE/file.bin"
expect_code "B-34: --no-proxy ignores a dead proxy and downloads directly" 0 $?
cmp_hash "B-34: the --no-proxy download is byte-exact" "$WORK/b34-noproxy/file.bin"
before=$(b34_connects)
$BIN -q -d "$WORK/b34-noproxy2" --all-proxy="127.0.0.1:$PROXYPORT" --no-proxy "$BASE/file.bin"
expect_code "B-34: --no-proxy also ignores a live proxy" 0 $?
if [ "$(b34_connects)" -eq "$before" ]; then
  ok "B-34: --no-proxy kept the live proxy out of the loop"
else
  bad "B-34: --no-proxy still tunneled the request"
fi

# .onion only exists behind the proxy: a bypass entry naming one is ignored, and --no-proxy
# refuses instead of failing at DNS
before=$(b34_connects)
$BIN -q -d "$WORK/b34-onion" --all-proxy="127.0.0.1:$PROXYPORT" --proxy-bypass=".onion,abcdef.onion" "http://abcdef.onion/file.bin" >/dev/null 2>&1
expect_code "B-34: an .onion host is refused when the proxy cannot reach it" 6 $?
if grep -q "CONNECT atyp=3(domain) host=abcdef.onion" "$WORK/proxy-b34.log"; then
  ok "B-34: the .onion name was sent to the proxy despite the bypass entry"
else
  bad "B-34: the .onion bypass entry won and the request went direct"
fi
$BIN -q -d "$WORK/b34-onion2" --no-proxy "http://abcdef.onion/file.bin" >/dev/null 2>&1
expect_code "B-34: --no-proxy refuses an .onion target" 2 $?

# a torrent over any configured proxy is refused: DHT/UDP/peers would bypass it
$BIN -q -d "$WORK/b34-torrent" --all-proxy=127.0.0.1:1 "magnet:?xt=urn:btih:1111111111111111111111111111111111111111&dn=t" >/dev/null 2>&1
expect_code "B-34: a torrent over --all-proxy is refused" 2 $?

# invalid values are usage errors (exit 2), not failures halfway through a transfer
$BIN -q --all-proxy=not-a-proxy "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-34: a malformed --all-proxy" 2 $?
$BIN -q --http-proxy=127.0.0.1:70000 "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-34: a bad port in --http-proxy" 2 $?
$BIN -q --https-proxy=http://127.0.0.1:3128 "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-34: an HTTP proxy scheme (SOCKS5 only here)" 2 $?
$BIN -q --proxy-bypass= "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-34: an empty bypass list" 2 $?
$BIN -q --proxy-bypass=10.0.0.0/40 "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-34: a bad CIDR in the bypass list" 2 $?

# the same knobs from ~/.baria2.toml, validated the same way
mkdir -p "$WORK/b34-home"
printf 'http-proxy = "127.0.0.1:1"\n' > "$WORK/b34-home/.baria2.toml"
HOME="$WORK/b34-home" $BIN -q -d "$WORK/b34-cfg" "http://127.0.0.1:$PORT/file.bin" >/dev/null 2>&1
expect_code "B-34: config http-proxy is applied (dead exit 6)" 6 $?
printf 'proxy-bypass = "10.0.0.0/40"\n' > "$WORK/b34-home/.baria2.toml"
HOME="$WORK/b34-home" $BIN -q "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-34: config proxy-bypass is validated" 2 $?
printf 'all-proxy = "127.0.0.1:1"\nproxy-bypass = "localhost"\n' > "$WORK/b34-home/.baria2.toml"
HOME="$WORK/b34-home" $BIN -q -d "$WORK/b34-cfg2" "http://localhost:$PORT/file.bin"
expect_code "B-34: config all-proxy plus bypass downloads directly" 0 $?
cmp_hash "B-34: the config-driven direct download is byte-exact" "$WORK/b34-cfg2/file.bin"

kill "$B34JOB" 2>/dev/null; wait "$B34JOB" 2>/dev/null
if [ -n "$TLSB34" ]; then kill "$TLSB34" 2>/dev/null; wait "$TLSB34" 2>/dev/null; fi

say "== rate limits =="
# Only assert the lower bound: if the limit is not applied the download finishes too fast,
# which is exactly the failure this test is for. Upper bounds would be flaky on CI.
timed() { python3 -c 'import subprocess,sys,time
t=time.time(); r=subprocess.run(sys.argv[1:], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
print("%d %.2f" % (r.returncode, time.time()-t))' "$@"; }

read rc secs <<< "$(timed "$BIN" -q -d "$WORK/rl1" --max-overall-download-limit=2M "$BASE/file.bin")"
expect_code "overall download limit accepted" 0 "$rc"
if awk -v s="$secs" 'BEGIN{exit !(s >= 1.5)}'; then
  ok "overall limit slowed the download (${secs}s for $((BODY_SIZE/1048576)) MiB at 2M)"
else
  bad "download finished in ${secs}s — limit not applied"
fi

read rc secs <<< "$(timed "$BIN" -q -d "$WORK/rl2" --max-download-limit=1M "$BASE/file.bin")"
if awk -v s="$secs" 'BEGIN{exit !(s >= 3.0)}'; then
  ok "per-download limit slowed the download (${secs}s at 1M)"
else
  bad "per-download limit not applied (${secs}s)"
fi

read rc secs <<< "$(timed "$BIN" -q -d "$WORK/rl3" --max-download-limit=8M "$BASE/file.bin")"
expect_code "a generous limit does not block" 0 "$rc"

$BIN -q --max-download-limit=abc "$BASE/file.bin" >/dev/null 2>&1
expect_code "malformed download rate" 2 $?
$BIN -q --max-overall-upload-limit=1Z "$BASE/file.bin" >/dev/null 2>&1
expect_code "malformed upload rate" 2 $?

# per-entry limits: one entry throttled, the other free, in the same batch
printf '%s\n  dir=%s\n  max-download-limit=2M\n%s\n  dir=%s\n  out=free.bin\n' \
  "$BASE/file.bin" "$WORK/rle1" "$BASE/file.bin" "$WORK/rle2" > "$WORK/rl-entry.txt"
read rc secs <<< "$(timed "$BIN" -q -i "$WORK/rl-entry.txt")"
expect_code "batch with a per-entry limit" 0 "$rc"
if awk -v s="$secs" 'BEGIN{exit !(s >= 1.5)}'; then
  ok "the throttled entry held the batch back (${secs}s)"
else
  bad "per-entry limit not applied (${secs}s)"
fi
cmp_hash "the unthrottled entry is byte-exact" "$WORK/rle2/free.bin"

# an entry may override the run-wide cap for itself only
printf '%s\n  dir=%s\n  max-overall-download-limit=2M\n' \
  "$BASE/file.bin" "$WORK/rle3" > "$WORK/rl-override.txt"
read rc secs <<< "$(timed "$BIN" -q -i "$WORK/rl-override.txt" --max-overall-download-limit=8M)"
if awk -v s="$secs" 'BEGIN{exit !(s >= 1.5)}'; then
  ok "entry limit overrode the 8M global cap (${secs}s)"
else
  bad "entry limit did not override the global (${secs}s)"
fi

printf '%s\n  max-download-limit=fast\n' "$BASE/file.bin" > "$WORK/rl-bad.txt"
$BIN -q -i "$WORK/rl-bad.txt" >/dev/null 2>&1
expect_code "malformed rate in the input file" 2 $?

say "== config file (B-08) =="
cfg_run() { # out home [args...]  (out = "-" lets the config choose the directory)
  local before t0 t1
  before=$(wc -l < "$WORK/hdr.log")
  t0=$(date +%s%N)
  if [ "$1" = "-" ]; then
    HOME="$2" timeout 60 "$BIN" -q -o f.bin "${@:3}" 2>"$WORK/cfg-err"
  else
    HOME="$2" timeout 60 "$BIN" -q -d "$1" -o f.bin "${@:3}" 2>"$WORK/cfg-err"
  fi
  CFG_RC=$?
  t1=$(date +%s%N)
  CFG_SECS=$(( (t1 - t0) / 1000000 ))
  CFG_RANGES=$(tail -n +$((before + 1)) "$WORK/hdr.log" | grep -c '^Range: bytes=')
}
mkdir -p "$WORK/cfg1/home" "$WORK/cfg1/out" "$WORK/cfg2/home" "$WORK/cfg2/out" "$WORK/cfg3/home" "$WORK/cfg3/out" "$WORK/cli1" "$WORK/empty-home" "$WORK/nocfg"
cat > "$WORK/cfg1/home/.baria2.toml" <<EOF
# leading comment: ignored
dir = "$WORK/cfg1/out"
split = 4
max-connection-per-server = 4
max-download-limit = 2M
user-agent = "cfg-agent/1"

# trailing comment: ignored
EOF
cfg_run "-" "$WORK/cfg1/home" "$BASE/file.bin"
expect_code "config: exit 0" 0 "$CFG_RC"
cmp_hash "config: dir/split/connections content" "$WORK/cfg1/out/f.bin"
# `-s` is the plan's floor now (B-03 adds work units on top), so assert the split happened
# at least that many ways instead of counting an exact number of range requests.
if [ "$CFG_RANGES" -ge 4 ]; then ok "config: 4-way split planned ($CFG_RANGES range requests)"; else bad "config: only $CFG_RANGES range request(s)"; fi
if [ "$CFG_SECS" -ge 1200 ]; then ok "config: rate limit 2M applied (${CFG_SECS}ms)"; else bad "config: rate limit not applied (${CFG_SECS}ms)"; fi
grep -q "^User-Agent: cfg-agent/1$" "$WORK/hdr.log" && ok "config: user-agent sent" || bad "config: user-agent missing"

cat > "$WORK/cfg2/home/.baria2.toml" <<EOF
dir = "$WORK/cfg2/out"
split = 8
max-connection-per-server = 8
max-download-limit = 2M
user-agent = "cfg-agent/2"
EOF
cfg_run "$WORK/cli1" "$WORK/cfg2/home" "$BASE/file.bin" --split 2 --max-connection-per-server 2 --user-agent "cli-agent/2" --max-download-limit 8M
expect_code "CLI: exit 0" 0 "$CFG_RC"
cmp_hash "CLI: content with overrides" "$WORK/cli1/f.bin"
if [ -f "$WORK/cfg2/out/f.bin" ]; then bad "CLI: -d did not override config dir"; else ok "CLI: -d overrides config dir"; fi
if [ "$CFG_RANGES" -ge 2 ]; then ok "CLI: 2-way split planned ($CFG_RANGES range requests)"; else bad "CLI: only $CFG_RANGES range request(s)"; fi
if [ "$CFG_SECS" -lt 1200 ]; then ok "CLI: 8M overrode config 2M (${CFG_SECS}ms)"; else bad "CLI: rate override did not apply (${CFG_SECS}ms)"; fi
grep -q "^User-Agent: cli-agent/2$" "$WORK/hdr.log" && ok "CLI: user-agent overrides config" || bad "CLI: user-agent did not override"

cat > "$WORK/cfg3/home/.baria2.toml" <<EOF
dir = "$WORK/cfg3/out"
split = 2  # inline comment
max_connection_per_server = 4
max_download_limit = 8M
user-agent = "cfg-agent/3"
EOF
mkdir -p "$WORK/cfg3/out"
cfg_run "-" "$WORK/cfg3/home" "$BASE/file.bin"
expect_code "config: underscore keys exit 0" 0 "$CFG_RC"
cmp_hash "config: underscore keys content" "$WORK/cfg3/out/f.bin"
if [ "$CFG_RANGES" -ge 2 ]; then ok "config: underscore split 2 planned ($CFG_RANGES range requests)"; else bad "config: only $CFG_RANGES range request(s)"; fi
if [ "$CFG_SECS" -lt 1200 ]; then ok "config: underscore rate 8M applied (${CFG_SECS}ms)"; else bad "config: underscore rate not applied (${CFG_SECS}ms)"; fi

mkdir -p "$WORK/bad1/home" "$WORK/bad2/home" "$WORK/bad3/home" "$WORK/bad4/home" "$WORK/bad5/home"
printf 'split = 0\n' > "$WORK/bad1/home/.baria2.toml"
printf 'this is not toml\n' > "$WORK/bad2/home/.baria2.toml"
printf 'unknown-key = 1\n' > "$WORK/bad3/home/.baria2.toml"
printf 'max_download_limit = abc\n' > "$WORK/bad4/home/.baria2.toml"
printf 'max-connection-per-server = 0\n' > "$WORK/bad5/home/.baria2.toml"
cfg_run "$WORK/bad1/out" "$WORK/bad1/home" "$BASE/file.bin"
expect_code "config: zero split rejected" 2 "$CFG_RC"
cfg_run "$WORK/bad2/out" "$WORK/bad2/home" "$BASE/file.bin"
expect_code "config: malformed file rejected" 2 "$CFG_RC"
cfg_run "$WORK/bad3/out" "$WORK/bad3/home" "$BASE/file.bin"
expect_code "config: unknown key rejected" 2 "$CFG_RC"
cfg_run "$WORK/bad4/out" "$WORK/bad4/home" "$BASE/file.bin"
expect_code "config: bad rate rejected" 2 "$CFG_RC"
cfg_run "$WORK/bad5/out" "$WORK/bad5/home" "$BASE/file.bin"
expect_code "config: zero connections rejected" 2 "$CFG_RC"

cfg_run "$WORK/nocfg" "$WORK/empty-home" "$BASE/file.bin"
expect_code "config: missing file falls back to defaults" 0 "$CFG_RC"
cmp_hash "config: missing file content" "$WORK/nocfg/f.bin"

mkdir -p "$WORK/socks-home"
printf 'socks = "127.0.0.1:1"\n' > "$WORK/socks-home/.baria2.toml"
cfg_run "$WORK/socks-out" "$WORK/socks-home" "$BASE/file.bin"
expect_code "config: socks applied (dead proxy exit 6)" 6 "$CFG_RC"

HOME="$WORK/bad2/home" timeout 20 "$BIN" --help >/dev/null 2>&1
expect_code "config: --help works with a broken config" 0 $?

say "== post-download hook (--exec, B-09) =="
mkdir -p "$WORK/b09/out1" "$WORK/b09/out2" "$WORK/b09/out3" "$WORK/b09/out4" "$WORK/b09/out5" "$WORK/b09/cfgout" "$WORK/b09/hook dir" "$WORK/b09/home"
HOOK_LAST="$WORK/b09/hook dir/last.sh"
cat > "$HOOK_LAST" <<EOF
#!/bin/sh
for last in "\$@"; do :; done
printf '%s\\n' "\$last" > "$WORK/b09/marker1"
EOF
chmod +x "$HOOK_LAST"

# A quoted command token may contain spaces; the finished path arrives as the last argument.
"$BIN" -q -d "$WORK/b09/out1" -o f.bin --exec "\"$HOOK_LAST\"" "$BASE/file.bin"
expect_code "B-09: download with --exec exits 0" 0 $?
if [ -f "$WORK/b09/marker1" ] && [ "$(wc -l < "$WORK/b09/marker1")" -eq 1 ] \
   && [ "$(cat "$WORK/b09/marker1")" = "$WORK/b09/out1/f.bin" ]; then
  ok "B-09: hook ran once with the finished path appended"
else
  bad "B-09: hook marker missing or wrong ($(cat "$WORK/b09/marker1" 2>/dev/null))"
fi

cat > "$WORK/b09/bad.sh" <<'EOF'
#!/bin/sh
echo "hook exploded" >&2
exit 3
EOF
chmod +x "$WORK/b09/bad.sh"
"$BIN" -q -d "$WORK/b09/out2" -o f.bin --exec "$WORK/b09/bad.sh" "$BASE/file.bin" 2>"$WORK/b09/bad-err"
expect_code "B-09: a failing hook leaves the download at exit 0" 0 $?
grep -q "warning: --exec" "$WORK/b09/bad-err" && ok "B-09: a failing hook prints a warning" || bad "B-09: no warning for a failing hook"

cat > "$WORK/b09/fail.sh" <<EOF
#!/bin/sh
printf 'ran\\n' > "$WORK/b09/marker3"
EOF
chmod +x "$WORK/b09/fail.sh"
rm -f "$WORK/b09/marker3"
"$BIN" -q -d "$WORK/b09/out3" --exec "$WORK/b09/fail.sh" "$BASE/missing" >/dev/null 2>&1
expect_code "B-09: a failed download still exits 3" 3 $?
if [ -f "$WORK/b09/marker3" ]; then bad "B-09: the hook ran after a failed download"; else ok "B-09: no hook after a failed download"; fi

"$BIN" -q -d "$WORK/b09/out4" --exec= "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-09: --exec with an empty value exits 2" 2 $?

cat > "$WORK/b09/ordered.sh" <<EOF
#!/bin/sh
printf '%s:%s\\n' "\$1" "\$2" >> "$WORK/b09/order"
EOF
chmod +x "$WORK/b09/ordered.sh"
rm -f "$WORK/b09/order"
"$BIN" -q -d "$WORK/b09/out5" -o f.bin \
  --exec "\"$WORK/b09/ordered.sh\" A" --exec "\"$WORK/b09/ordered.sh\" B" \
  "$BASE/file.bin"
expect_code "B-09: two --exec flags exit 0" 0 $?
if [ "$(sed -n 1p "$WORK/b09/order" 2>/dev/null)" = "A:$WORK/b09/out5/f.bin" ] \
   && [ "$(sed -n 2p "$WORK/b09/order" 2>/dev/null)" = "B:$WORK/b09/out5/f.bin" ] \
   && [ "$(wc -l < "$WORK/b09/order" 2>/dev/null)" -eq 2 ]; then
  ok "B-09: both hooks ran once, in flag order"
else
  bad "B-09: hooks did not run in order ($(cat "$WORK/b09/order" 2>/dev/null | tr '\\n' ' '))"
fi

cat > "$WORK/b09/cfg.sh" <<EOF
#!/bin/sh
for last in "\$@"; do :; done
printf '%s\\n' "\$last" > "$WORK/b09/marker6"
EOF
chmod +x "$WORK/b09/cfg.sh"
printf 'exec = "%s"\n' "$WORK/b09/cfg.sh" > "$WORK/b09/home/.baria2.toml"
HOME="$WORK/b09/home" "$BIN" -q -d "$WORK/b09/cfgout" -o f.bin "$BASE/file.bin"
expect_code "B-09: exec config key exits 0" 0 $?
if [ "$(cat "$WORK/b09/marker6" 2>/dev/null)" = "$WORK/b09/cfgout/f.bin" ]; then
  ok "B-09: the exec config key ran the hook with the path"
else
  bad "B-09: the exec config key did not run the hook"
fi

say "== HTTP authentication (B-22) =="
mkdir -p "$WORK/auth-basic" "$WORK/auth-digest" "$WORK/auth-digest256" "$WORK/auth-stale" "$WORK/netrc-home" "$WORK/auth-bad"
printf 'machine 127.0.0.1\nlogin alice\npassword s3cr3t\n' > "$WORK/netrc-home/.netrc"

"$BIN" -q -d "$WORK/auth-basic" --http-user alice --http-passwd s3cr3t "$BASE/basic/file.bin"
expect_code "auth: Basic with credentials exits 0" 0 $?
cmp_hash "auth: Basic content" "$WORK/auth-basic/file.bin"

"$BIN" -q -d "$WORK/auth-digest" --http-user alice --http-passwd s3cr3t "$BASE/digest/file.bin"
expect_code "auth: Digest MD5 with credentials exits 0" 0 $?
cmp_hash "auth: Digest MD5 content" "$WORK/auth-digest/file.bin"

"$BIN" -q -d "$WORK/auth-digest256" --http-user alice --http-passwd s3cr3t "$BASE/digest256/file.bin"
expect_code "auth: Digest SHA-256 with credentials exits 0" 0 $?
cmp_hash "auth: Digest SHA-256 content" "$WORK/auth-digest256/file.bin"

"$BIN" -q -d "$WORK/auth-stale" --http-user alice --http-passwd s3cr3t "$BASE/digest-stale/file.bin"
expect_code "auth: Digest stale nonce retries and exits 0" 0 $?
cmp_hash "auth: Digest stale content" "$WORK/auth-stale/file.bin"

HOME="$WORK/netrc-home" "$BIN" -q -d "$WORK/auth-digest" "$BASE/digest-netrc/file.bin"
expect_code "auth: .netrc credentials exit 0" 0 $?
cmp_hash "auth: .netrc content" "$WORK/auth-digest/file.bin"

HOME="$WORK/netrc-home" "$BIN" -q -d "$WORK/auth-bad" --no-netrc "$BASE/digest-netrc/file.bin" >/dev/null 2>&1
expect_code "auth: --no-netrc refuses .netrc" 3 $?

"$BIN" -q -d "$WORK/auth-bad" --http-user alice --http-passwd wrong "$BASE/basic/file.bin" >/dev/null 2>&1
expect_code "auth: wrong password exits 3" 3 $?

say "== SOCKS and BitTorrent (B-15) =="
mkdir -p "$WORK/b15" "$WORK/b15b"
"$BIN" -q --socks 127.0.0.1:1 "magnet:?xt=urn:btih:1111111111111111111111111111111111111111&dn=test" -d "$WORK/b15" > "$WORK/b15/out.txt" 2>&1
expect_code "B-15: magnet over SOCKS refuses" 2 $?
grep -q "cannot carry BitTorrent" "$WORK/b15/out.txt" && ok "B-15: refusal message" || bad "B-15: refusal message missing"
"$BIN" -q --socks 127.0.0.1:1 "$BASE/file.bin" -d "$WORK/b15b" >/dev/null 2>&1
expect_code "B-15: HTTP over SOCKS still uses the proxy (dead exit 6)" 6 $?

say "== Stall detection (B-04) =="
mkdir -p "$WORK/auth-stall2"
start_s=$(date +%s)
"$BIN" -q -d "$WORK/auth-stall2" "$BASE/slow-stall/file.bin"
code=$?
elapsed_s=$(( $(date +%s) - start_s ))
expect_code "B-04: stalled first range is dropped and retried" 0 $code
if [ "$elapsed_s" -lt 25 ]; then
  ok "B-04: stall dropped at 15s (took ${elapsed_s}s)"
else
  bad "B-04: stall took ${elapsed_s}s (expected < 25s)"
fi
cmp_hash "B-04: content after stall retry" "$WORK/auth-stall2/file.bin"

say "== Retry backoff (B-05) =="
# The delay ladder lives in a pure function (`src/backoff.blood`), so its bounds are checked
# directly instead of by timing a live download: the window doubles and caps at 2 s, and every
# jittered delay stays inside [window / 2, window] with draws that actually differ. Timing a
# retry would only prove that a sleep happened, not that sixteen workers spread out.
BLOOD_BIN=${BLOOD:-$HOME/.blood/bin/blood}
if [ -x "$BLOOD_BIN" ]; then
  for b05_case in "window doubles from the base and caps" "delay stays inside half the window and the window" "jitter spreads the draws over the window"; do
    if "$BLOOD_BIN" test "baria2.backoff.${b05_case}" --engine native > "$WORK/b05.log" 2>&1; then
      ok "B-05: ${b05_case}"
    else
      bad "B-05: ${b05_case}"
      tail -n 4 "$WORK/b05.log" | sed 's/^/       /'
    fi
  done
else
  say "  skip B-05 backoff unit tests: no blood toolchain at $BLOOD_BIN"
fi

say "== retry and timeout knobs (B-23) =="
# Every knob is checked against a server behaviour that only it can fix: countable dropped
# bodies (/retry/<k>/...), an answer that never comes (/silent/...), a trickle, and a blackholed
# connect. The two pure decisions live in unit tests, like B-05's delay ladder.
if [ -x "$BLOOD_BIN" ]; then
  for b23_case in "baria2.backoff.retry wait sits on top of the jittered window" "baria2.worker.lowest speed only trips on a full window below the limit"; do
    if "$BLOOD_BIN" test "$b23_case" --engine native > "$WORK/b23-unit.log" 2>&1; then
      ok "B-23: ${b23_case#baria2.*.}"
    else
      bad "B-23: ${b23_case#baria2.*.}"
      tail -n 4 "$WORK/b23-unit.log" | sed 's/^/       /'
    fi
  done
else
  say "  skip B-23 unit tests: no blood toolchain at $BLOOD_BIN"
fi

# --max-tries: the server drops the body of the first two GETs, so three attempts must finish it.
stats_reset /retry/2/file.bin
$BIN -q --max-tries=3 -d "$WORK/b23a" -o f.bin "$BASE/retry/2/file.bin"
expect_code "B-23: --max-tries=3 rides out two dropped bodies" 0 $?
cmp_hash "B-23: content after the retries is byte-exact" "$WORK/b23a/f.bin"
R2=$(stats_field /retry/2/file.bin requests)
if [ "$R2" -eq 4 ]; then
  ok "B-23: 1 probe HEAD + 3 attempts = $R2 requests"
else
  bad "B-23: --max-tries=3 made $R2 requests (wanted 4)"
fi

# The same server, two attempts: the download has to give up instead of retrying forever.
stats_reset /retry/9/file.bin
$BIN -q --max-tries=2 -d "$WORK/b23b" -o f.bin "$BASE/retry/9/file.bin" >/dev/null 2>&1
expect_code "B-23: --max-tries=2 gives up on a path that never recovers (7)" 7 $?
R9=$(stats_field /retry/9/file.bin requests)
if [ "$R9" -eq 3 ]; then
  ok "B-23: exactly 2 attempts ($R9 requests with the probe)"
else
  bad "B-23: --max-tries=2 made $R9 requests (wanted 3)"
fi

# The segment path shares the same budget: /retryr/... is Range-capable, so this is
# download_segment's own attempt loop, not the single-connection one.
stats_reset /retryr/9/file.bin
$BIN -q -x 1 -s 1 --max-tries=1 -d "$WORK/b23j" -o f.bin "$BASE/retryr/9/file.bin" >/dev/null 2>&1
expect_code "B-23: a segment gets one attempt with --max-tries=1 (7)" 7 $?
RR=$(stats_field /retryr/9/file.bin requests)
if [ "$RR" -eq 2 ]; then
  ok "B-23: the segment path made 1 attempt ($RR requests with the probe)"
else
  bad "B-23: the segment path made $RR requests (wanted 2)"
fi
stats_reset /retryr/2/file.bin
$BIN -q -x 1 -s 1 --max-tries=3 -d "$WORK/b23k" -o f.bin "$BASE/retryr/2/file.bin"
expect_code "B-23: --max-tries=3 recovers a segment" 0 $?
cmp_hash "B-23: segmented content after the retries" "$WORK/b23k/f.bin"

# --retry-wait: the same single dropped body, once with a 1 s floor and once without. The
# jittered ladder alone is under a second, so the difference can only be the flag.
t0=$(date +%s%N)
$BIN -q --max-tries=2 --retry-wait=1 -d "$WORK/b23c" -o f.bin "$BASE/retry/1/wait.bin"
B23_RC=$?
t1=$(date +%s%N)
B23_WAITED=$(( (t1 - t0) / 1000000 ))
expect_code "B-23: --retry-wait=1 retry succeeds" 0 "$B23_RC"
cmp_hash "B-23: content after --retry-wait" "$WORK/b23c/f.bin"
if [ "$B23_WAITED" -ge 950 ]; then
  ok "B-23: --retry-wait=1 waited ${B23_WAITED}ms before the retry"
else
  bad "B-23: --retry-wait=1 waited only ${B23_WAITED}ms"
fi
t0=$(date +%s%N)
$BIN -q --max-tries=2 --retry-wait=0 -d "$WORK/b23d" -o f.bin "$BASE/retry/1/nowait.bin"
B23_RC=$?
t1=$(date +%s%N)
B23_NOWAIT=$(( (t1 - t0) / 1000000 ))
expect_code "B-23: --retry-wait=0 retry succeeds" 0 "$B23_RC"
if [ "$B23_NOWAIT" -lt 900 ]; then
  ok "B-23: --retry-wait=0 retried after ${B23_NOWAIT}ms (jitter only)"
else
  bad "B-23: --retry-wait=0 took ${B23_NOWAIT}ms, so something else waited"
fi

# --timeout: /silent/ accepts and never answers. With one attempt the run can only end at the
# read deadline, so the elapsed time is the flag; 3 s must take about three times as long as 1 s.
t0=$(date +%s%N)
$BIN -q --timeout=1 --max-tries=1 -d "$WORK/b23e" -o f.bin "$BASE/silent/a.bin" >/dev/null 2>&1
B23_RC=$?
t1=$(date +%s%N)
B23_1S=$(( (t1 - t0) / 1000000 ))
expect_code "B-23: --timeout=1 abandons a silent server (7)" 7 "$B23_RC"
if [ "$B23_1S" -ge 900 ] && [ "$B23_1S" -lt 5000 ]; then
  ok "B-23: --timeout=1 gave up after ${B23_1S}ms"
else
  bad "B-23: --timeout=1 took ${B23_1S}ms"
fi
t0=$(date +%s%N)
$BIN -q --timeout=3 --max-tries=1 -d "$WORK/b23f" -o f.bin "$BASE/silent/b.bin" >/dev/null 2>&1
B23_RC=$?
t1=$(date +%s%N)
B23_3S=$(( (t1 - t0) / 1000000 ))
expect_code "B-23: --timeout=3 abandons a silent server (7)" 7 "$B23_RC"
if [ "$B23_3S" -ge 2800 ] && [ "$B23_3S" -lt 9000 ]; then
  ok "B-23: --timeout=3 gave up after ${B23_3S}ms (the knob, not a constant)"
else
  bad "B-23: --timeout=3 took ${B23_3S}ms against ${B23_1S}ms for --timeout=1"
fi

# The config file carries the same keys: a 1 s timeout there must end the silent download too.
mkdir -p "$WORK/b23home" "$WORK/b23g"
printf 'timeout = 1\nmax-tries = 1\n' > "$WORK/b23home/.baria2.toml"
t0=$(date +%s%N)
HOME="$WORK/b23home" $BIN -q -d "$WORK/b23g" -o f.bin "$BASE/silent/c.bin" >/dev/null 2>&1
B23_RC=$?
t1=$(date +%s%N)
B23_CFG=$(( (t1 - t0) / 1000000 ))
expect_code "B-23: config 'timeout'/'max-tries' reach the transport (7)" 7 "$B23_RC"
if [ "$B23_CFG" -lt 5000 ]; then
  ok "B-23: config timeout=1 gave up after ${B23_CFG}ms"
else
  bad "B-23: config timeout=1 took ${B23_CFG}ms"
fi

# --lowest-speed-limit: /trickle.bin sends ~10 KiB/s, far under a 100 KiB/s floor.
t0=$(date +%s%N)
$BIN --lowest-speed-limit=100K --max-tries=1 -d "$WORK/b23h" -o f.bin "$BASE/trickle.bin" >/dev/null 2>"$WORK/b23-trickle.err"
B23_RC=$?
t1=$(date +%s%N)
B23_SLOW=$(( (t1 - t0) / 1000000 ))
expect_code "B-23: --lowest-speed-limit aborts a trickling transfer (7)" 7 "$B23_RC"
if grep -q -- "--lowest-speed-limit=102400" "$WORK/b23-trickle.err"; then
  ok "B-23: the abort names --lowest-speed-limit and the limit"
else
  bad "B-23: the slow-transfer abort said: $(head -n 2 "$WORK/b23-trickle.err" | tr '\n' ' ')"
fi
if [ "$B23_SLOW" -lt 6000 ]; then
  ok "B-23: the trickle was abandoned after ${B23_SLOW}ms"
else
  bad "B-23: the trickle held on for ${B23_SLOW}ms"
fi

# --connect-timeout: an address that neither answers nor refuses. The probe picks one, because
# a sandbox may refuse everything, in which case there is nothing to bound and the case is skipped.
B23_BH=$(python3 -c '
import select, socket
for host in ("10.255.255.1", "192.0.2.1", "198.51.100.1", "203.0.113.1"):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setblocking(False)
    try:
        s.connect_ex((host, 80))
        ready, _, _ = select.select([], [s], [], 1.0)
        pending = (not ready) and s.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR) == 0
    except OSError:
        pending = False
    s.close()
    if pending:
        print(host)
        break
')
if [ -n "$B23_BH" ]; then
  t0=$(date +%s%N)
  $BIN -q --connect-timeout=1 --max-tries=1 -d "$WORK/b23i" -o f.bin "http://$B23_BH/x.bin" >/dev/null 2>&1
  B23_RC=$?
  t1=$(date +%s%N)
  B23_CONN=$(( (t1 - t0) / 1000000 ))
  expect_code "B-23: --connect-timeout=1 bounds a blackholed connect (6)" 6 "$B23_RC"
  if [ "$B23_CONN" -ge 900 ] && [ "$B23_CONN" -lt 8000 ]; then
    ok "B-23: the connect to $B23_BH gave up after ${B23_CONN}ms"
  else
    bad "B-23: the connect to $B23_BH took ${B23_CONN}ms"
  fi
else
  say "  skip --connect-timeout: no blackholed address answered the probe"
fi

# Values that cannot mean anything are a usage error, not a silent clamp.
for b23_bad in "--max-tries=0" "--max-tries=abc" "--retry-wait=-1" "--timeout=x" \
               "--connect-timeout=soon" "--lowest-speed-limit=fast"; do
  $BIN -q "$b23_bad" "$BASE/file.bin" >/dev/null 2>&1
  expect_code "B-23: ${b23_bad} is a usage error" 2 $?
done

say "== BitTorrent =="
# Local seeder + HTTP tracker: deterministic swarm, no internet needed.
TOR=$WORK/tor; mkdir -p "$TOR"
wait_port() { # A seeder may print "seed:" before the OS has finished binding; wait for accept.
  python3 - "$1" <<'PY' >/dev/null 2>&1
import socket, sys, time
port = int(sys.argv[1])
for _ in range(100):
    try:
        socket.create_connection(("127.0.0.1", port), 0.2).close()
        sys.exit(0)
    except OSError:
        time.sleep(0.1)
sys.exit(1)
PY
}
start_seed() { # payload torrent extra...
  local payload="$1" torrent="$2"
  shift 2
  local tp="" pp=""
  local i=0
  while [ $i -lt $# ]; do
    case "${@:$((i+1)):1}" in
      --tracker-port) tp="${@:$((i+2)):1}" ;;
      --peer-port) pp="${@:$((i+2)):1}" ;;
    esac
    i=$((i+1))
  done
  python3 tests/torrent_seed.py --payload "$payload" --torrent "$torrent" "$@" >"$WORK/seed.log" 2>&1 &
  SEED_PID=$!
  for _ in $(seq 1 50); do grep -q "seed:" "$WORK/seed.log" 2>/dev/null && break; sleep 0.1; done
  [ -n "$tp" ] && wait_port "$tp"
  [ -n "$pp" ] && wait_port "$pp"
}
stop_seed() { kill "$SEED_PID" 2>/dev/null; wait "$SEED_PID" 2>/dev/null; }

SF_TP=$(free_port); SF_PP=$(free_port)
start_seed "$TOR/src.bin" "$TOR/single.torrent" --size 524288 --piece 32768 --tracker-port "$SF_TP" --peer-port "$SF_PP"
BTSRC=$(shasum -a 256 "$TOR/src.bin" | cut -d' ' -f1)
$BIN -q -d "$TOR/out1" "$TOR/single.torrent"
expect_code "single-file torrent" 0 $?
if [ "$(shasum -a 256 "$TOR/out1/src.bin" 2>/dev/null | cut -d' ' -f1)" = "$BTSRC" ]; then
  ok "downloaded bytes match the seeder"
else
  bad "downloaded bytes differ"
fi
# B-09: a torrent payload runs the hook for its file, with the path appended.
cat > "$TOR/tor-hook.sh" <<EOF
#!/bin/sh
for last in "\$@"; do :; done
printf '%s\\n' "\$last" > "$TOR/tor-marker"
EOF
chmod +x "$TOR/tor-hook.sh"
rm -f "$TOR/tor-marker"
$BIN -q -d "$TOR/out1hook" --exec "$TOR/tor-hook.sh" "$TOR/single.torrent"
expect_code "B-09: torrent with --exec exits 0" 0 $?
if [ "$(cat "$TOR/tor-marker" 2>/dev/null)" = "$TOR/out1hook/src.bin" ]; then
  ok "B-09: torrent hook got the payload path"
else
  bad "B-09: torrent hook marker missing or wrong"
fi
# B-29: selecting the only file is a no-op; there is no second file to ask for.
$BIN -q -d "$TOR/out1sel" --select-file=1 "$TOR/single.torrent"
expect_code "B-29: --select-file=1 on a single-file torrent" 0 $?
if [ "$(shasum -a 256 "$TOR/out1sel/src.bin" 2>/dev/null | cut -d' ' -f1)" = "$BTSRC" ]; then
  ok "B-29: single-file torrent stays byte-exact"
else
  bad "B-29: single-file selection changed the bytes"
fi
$BIN -q -d "$TOR/out1sel" --select-file=2 "$TOR/single.torrent" >/dev/null 2>&1
expect_code "B-29: an index past the last file is a usage error" 2 $?

say "== B-36: follow a URL that is a torrent =="
# The seeder's tracker also serves its own .torrent, so the body a downloader follows is
# byte-exact against the file the fixture published (and against the info hash it announces).
# /x.torrent names the file in the URL, /served/link relies on the Content-Type alone and
# /bare/link sends no Content-Type at all, leaving the body's d8:announce as the only hint.
B36=$(mktemp -d "$WORK/b36.XXXXXX")
B36URL="http://127.0.0.1:$SF_TP"
B36IH=$(sed -n 's/.*infohash=\([0-9a-f]*\).*/\1/p' "$WORK/seed.log" | head -1)
b36_hash() { shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1; }

$BIN -q -d "$B36/follow" --no-default-trackers --no-dht-announce "$B36URL/x.torrent"
expect_code "B-36: a .torrent URL downloads its payload" 0 $?
if [ "$(b36_hash "$B36/follow/src.bin")" = "$BTSRC" ]; then
  ok "B-36: the followed payload is byte-exact"
else
  bad "B-36: the followed payload differs"
fi
if ls "$B36/follow"/*.torrent >/dev/null 2>&1; then
  bad "B-36: the .torrent was left as the target"
else
  ok "B-36: no .torrent left after following"
fi

$BIN -q -d "$B36/ctype" --no-default-trackers --no-dht-announce "$B36URL/served/link"
expect_code "B-36: Content-Type application/x-bittorrent is followed" 0 $?
if [ "$(b36_hash "$B36/ctype/src.bin")" = "$BTSRC" ]; then
  ok "B-36: the Content-Type response followed to the payload"
else
  bad "B-36: the Content-Type response did not follow"
fi
if [ -e "$B36/ctype/link" ]; then bad "B-36: the Content-Type metainfo file was kept"; else ok "B-36: the Content-Type metainfo file was removed"; fi

$BIN -q -d "$B36/bare" --no-default-trackers --no-dht-announce "$B36URL/bare/link"
expect_code "B-36: a d8:announce body with no Content-Type is followed" 0 $?
if [ "$(b36_hash "$B36/bare/src.bin")" = "$BTSRC" ]; then
  ok "B-36: the sniffed body followed to the payload"
else
  bad "B-36: the sniffed body did not follow"
fi

$BIN -q -d "$B36/off" --follow-torrent=false "$B36URL/x.torrent"
expect_code "B-36: --follow-torrent=false exits 0" 0 $?
if cmp -s "$B36/off/x.torrent" "$TOR/single.torrent"; then
  ok "B-36: --follow-torrent=false saved the .torrent byte-exact"
else
  bad "B-36: --follow-torrent=false wrote something other than the .torrent"
fi
# Independent of the copy: the saved file really is bencode with the announced info hash.
B36SAVED=$(python3 -c 'import hashlib, sys
d = open(sys.argv[1], "rb").read()
i = d.index(b"4:info") + 6
print(hashlib.sha1(d[i:-1]).hexdigest())' "$B36/off/x.torrent" 2>/dev/null)
if [ -n "$B36IH" ] && [ "$B36SAVED" = "$B36IH" ]; then
  ok "B-36: the saved .torrent has the seeder's info hash ($B36SAVED)"
else
  bad "B-36: the saved .torrent is not valid bencode (${B36SAVED:-unparseable} vs ${B36IH:-unknown})"
fi
if [ -e "$B36/off/src.bin" ]; then
  bad "B-36: --follow-torrent=false downloaded the payload anyway"
else
  ok "B-36: --follow-torrent=false did not download the payload"
fi

# The key is reachable from ~/.baria2.toml, and a value that is not a boolean is a usage error.
mkdir -p "$B36/home"
printf 'follow-torrent = false\n' > "$B36/home/.baria2.toml"
HOME="$B36/home" $BIN -q -d "$B36/cfg" "$B36URL/x.torrent"
expect_code "B-36: config follow-torrent = false exits 0" 0 $?
if [ -f "$B36/cfg/x.torrent" ] && [ ! -e "$B36/cfg/src.bin" ]; then
  ok "B-36: config follow-torrent = false kept the .torrent"
else
  bad "B-36: config follow-torrent = false did not keep the .torrent"
fi
printf 'follow-torrent = maybe\n' > "$B36/home/.baria2.toml"
HOME="$B36/home" $BIN -q "$B36URL/x.torrent" >/dev/null 2>&1
expect_code "B-36: config follow-torrent = maybe is rejected" 2 $?

# A URL that is not a torrent is downloaded exactly as before, and the values that cannot mean
# anything are a usage error instead of a silent default.
$BIN -q -d "$B36/plain" -o f.bin "$BASE/file.bin"
expect_code "B-36: a normal binary download is unchanged" 0 $?
cmp_hash "B-36: the normal binary download is byte-exact" "$B36/plain/f.bin"
$BIN -q --follow-metalink=false -d "$B36/ml" -o f.bin "$BASE/file.bin"
expect_code "B-36: --follow-metalink=false is accepted (nothing to follow)" 0 $?
cmp_hash "B-36: --follow-metalink=false left the download unchanged" "$B36/ml/f.bin"
for b36_bad in "--follow-torrent=maybe" "--follow-torrent=" "--follow-metalink=true"; do
  $BIN -q "$b36_bad" "$BASE/file.bin" >/dev/null 2>&1
  expect_code "B-36: ${b36_bad} is a usage error" 2 $?
done

# B-09: the hook belongs to the payload, never to the metainfo file that delivered it.
printf '#!/bin/sh\nfor last in "$@"; do :; done\nprintf "%%s\\n" "$last" > %s/marker\n' "$B36" > "$B36/hook.sh"
chmod +x "$B36/hook.sh"
rm -f "$B36/marker"
$BIN -q -d "$B36/hook" --no-default-trackers --no-dht-announce --exec "$B36/hook.sh" "$B36URL/served/link"
expect_code "B-36: a followed torrent with --exec exits 0" 0 $?
if [ "$(cat "$B36/marker" 2>/dev/null)" = "$B36/hook/src.bin" ]; then
  ok "B-36: the hook got the payload path, not the .torrent"
else
  bad "B-36: the hook marker is missing or names the .torrent"
fi
stop_seed

say "== B-16: BitTorrent through a SOCKS5 proxy (--allow-torrent-over-socks) =="
# The default stays B-15's refusal; the opt-in tunnels every TCP peer connection through the
# proxy and makes the run TCP-only (no DHT, no udp:// tracker). The proxy's CONNECT log and the
# seeder's DHT query log are the observable side of each promise.
B16=$WORK/b16; mkdir -p "$B16"
B16_TP=$(free_port); B16_PP=$(free_port); B16_DP=$(free_port)
B16_PX=$(free_port); B16_LP=$(free_port); B16_LP2=$(free_port); B16_LP3=$(free_port)
B16_LP4=$(free_port); B16_LP5=$(free_port)
start_seed "$B16/src.bin" "$B16/t.torrent" --size 262144 --piece 32768 \
  --tracker-port "$B16_TP" --peer-port "$B16_PP" --dht-port "$B16_DP"
B16_HASH=$(shasum -a 256 "$B16/src.bin" | cut -d' ' -f1)
B16_IH=$(sed -n 's/.*infohash=\([0-9a-f]*\).*/\1/p' "$WORK/seed.log" | head -1)
b16_hash() { shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1; }
b16_dht_queries() { grep -c "dht query" "$WORK/seed.log" 2>/dev/null || true; }
python3 tests/proxy.py --port "$B16_PX" > "$B16/proxy.log" 2>&1 &
B16_PROXY=$!
for _ in $(seq 1 20); do grep -q "listening" "$B16/proxy.log" 2>/dev/null && break; sleep 0.2; done
b16_connects() { grep -c "CONNECT" "$B16/proxy.log" 2>/dev/null || true; }

# 1. the opt-in: payload byte-exact, tracker and peer both arrived at the proxy, warning shown
B16_Q0=$(b16_dht_queries)
$BIN -q -d "$B16/tunnel" --socks="127.0.0.1:$B16_PX" --allow-torrent-over-socks=true \
  --no-default-trackers --listen-port "$B16_LP" --dht-bootstrap="127.0.0.1:$B16_DP" \
  "$B16/t.torrent" >"$B16/tunnel.log" 2>&1
expect_code "B-16: a torrent over --socks with the opt-in downloads" 0 $?
if [ "$(b16_hash "$B16/tunnel/src.bin")" = "$B16_HASH" ]; then
  ok "B-16: the tunneled torrent is byte-exact"
else
  bad "B-16: the tunneled torrent differs"
fi
grep -q "CONNECT atyp=1(ipv4) host=127.0.0.1 port=$B16_PP" "$B16/proxy.log" \
  && ok "B-16: the peer connection went through the proxy" \
  || bad "B-16: the peer connection bypassed the proxy"
grep -q "CONNECT atyp=1(ipv4) host=127.0.0.1 port=$B16_TP" "$B16/proxy.log" \
  && ok "B-16: the HTTP tracker went through the proxy" \
  || bad "B-16: the HTTP tracker bypassed the proxy"
grep -q "no UDP over SOCKS" "$B16/tunnel.log" \
  && ok "B-16: the no-UDP warning is on stderr" \
  || bad "B-16: the no-UDP warning is missing"
if [ "$(b16_dht_queries)" -eq "$B16_Q0" ]; then
  ok "B-16: a tunneled torrent never announces to the DHT"
else
  bad "B-16: a tunneled torrent queried the DHT"
fi

# 2. the default: still refused with exit 2, and nothing reaches the proxy
B16_BEFORE=$(b16_connects)
$BIN -q -d "$B16/refuse" --socks="127.0.0.1:$B16_PX" "$B16/t.torrent" >"$B16/refuse.log" 2>&1
expect_code "B-16: without the opt-in a torrent over a proxy is still refused" 2 $?
grep -q "a proxy cannot carry BitTorrent (DHT/udp/peers bypass it); refusing this torrent" "$B16/refuse.log" \
  && ok "B-16: the refusal keeps B-15's message" \
  || bad "B-16: the refusal message changed"
$BIN -q -d "$B16/refuse2" --socks="127.0.0.1:$B16_PX" --allow-torrent-over-socks=false "$B16/t.torrent" >/dev/null 2>&1
expect_code "B-16: an explicit =false keeps the refusal" 2 $?
if [ "$(b16_connects)" -eq "$B16_BEFORE" ]; then
  ok "B-16: a refused torrent never reaches the proxy"
else
  bad "B-16: a refused torrent still talked to the proxy"
fi

# 3. a DHT-only magnet under the tunnel: no lookup at all, so exit 7 without a DHT query
B16_Q1=$(b16_dht_queries)
$BIN -q -d "$B16/dhtm" --socks="127.0.0.1:$B16_PX" --allow-torrent-over-socks=true \
  --no-default-trackers --listen-port "$B16_LP2" --dht-bootstrap="127.0.0.1:$B16_DP" \
  "magnet:?xt=urn:btih:${B16_IH}&dn=src.bin" >/dev/null 2>&1
expect_code "B-16: a DHT-only magnet is not resolved over the tunnel" 7 $?
if [ "$(b16_dht_queries)" -eq "$B16_Q1" ]; then
  ok "B-16: a tunneled magnet never walks the DHT"
else
  bad "B-16: a tunneled magnet queried the DHT"
fi

# 4. a udp:// tracker cannot follow the torrent through a TCP proxy: the run has no peers
B16_UT=$(free_port); B16_UTP=$(free_port); B16_UPP=$(free_port)
start_seed "$B16/u.bin" "$B16/u.torrent" --size 131072 --piece 32768 \
  --tracker-port "$B16_UTP" --peer-port "$B16_UPP" --udp-tracker-port "$B16_UT" --announce-udp
$BIN -q -d "$B16/udp" --socks="127.0.0.1:$B16_PX" --allow-torrent-over-socks=true \
  --no-default-trackers --listen-port "$B16_LP3" "$B16/u.torrent" >"$B16/udp.log" 2>&1
expect_code "B-16: a udp:// tracker is disabled for a tunneled torrent" 7 $?
if [ ! -e "$B16/udp/u.bin" ]; then
  ok "B-16: the udp:// tracker served nothing (it was not announced)"
else
  bad "B-16: the udp:// tracker still reached the peer"
fi

# 5. the config key is honoured and validated like the flag
mkdir -p "$B16/home"
printf 'socks = "127.0.0.1:%s"\nallow-torrent-over-socks = true\n' "$B16_PX" > "$B16/home/.baria2.toml"
HOME="$B16/home" $BIN -q -d "$B16/cfg" --no-default-trackers --listen-port "$B16_LP4" "$B16/t.torrent"
expect_code "B-16: config allow-torrent-over-socks = true downloads" 0 $?
if [ "$(b16_hash "$B16/cfg/src.bin")" = "$B16_HASH" ]; then
  ok "B-16: the config-driven tunneled torrent is byte-exact"
else
  bad "B-16: the config-driven tunneled torrent differs"
fi
printf 'allow-torrent-over-socks = maybe\n' > "$B16/home/.baria2.toml"
HOME="$B16/home" $BIN -q "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-16: config allow-torrent-over-socks = maybe is rejected" 2 $?

# 6. a direct torrent is unchanged by the flag: no proxy configured means no tunnel
B16_BEFORE=$(b16_connects)
$BIN -q -d "$B16/direct" --allow-torrent-over-socks=true --no-default-trackers \
  --listen-port "$B16_LP5" "$B16/t.torrent"
expect_code "B-16: a direct torrent with the flag set still downloads" 0 $?
if [ "$(b16_hash "$B16/direct/src.bin")" = "$B16_HASH" ]; then
  ok "B-16: the direct torrent is byte-exact"
else
  bad "B-16: the direct torrent differs"
fi
if [ "$(b16_connects)" -eq "$B16_BEFORE" ]; then
  ok "B-16: the direct torrent did not touch the proxy"
else
  bad "B-16: the direct torrent reached the proxy"
fi

# 7. values that cannot mean anything are usage errors
for b16_bad in "--allow-torrent-over-socks=maybe" "--allow-torrent-over-socks="; do
  $BIN -q "$b16_bad" "$BASE/file.bin" >/dev/null 2>&1
  expect_code "B-16: ${b16_bad} is a usage error" 2 $?
done

kill "$B16_PROXY" 2>/dev/null; wait "$B16_PROXY" 2>/dev/null
stop_seed

MF_TP=$(free_port); MF_PP=$(free_port)
start_seed "$TOR/m.bin" "$TOR/multi.torrent" --size 524288 --piece 16384 --multi --tracker-port "$MF_TP" --peer-port "$MF_PP"
MB=$(shasum -a 256 "$TOR/m.bin" | cut -d' ' -f1)
$BIN -q -d "$TOR/out2" "$TOR/multi.torrent"
expect_code "three-file torrent" 0 $?
if [ -f "$TOR/out2/m.bin/part1.bin" ] && [ -f "$TOR/out2/m.bin/sub/part2.bin" ] && [ -f "$TOR/out2/m.bin/part3.bin" ]; then
  cat "$TOR/out2/m.bin/part1.bin" "$TOR/out2/m.bin/sub/part2.bin" "$TOR/out2/m.bin/part3.bin" > "$TOR/joined.bin"
  if [ "$(shasum -a 256 "$TOR/joined.bin" | cut -d' ' -f1)" = "$MB" ]; then
    ok "files split across piece boundaries reassemble exactly"
  else
    bad "multi-file content differs"
  fi
else
  bad "multi-file layout is wrong"
fi

# B-29: --select-file picks files out of the same fixture. Only the selected file is
# written, its own pieces are the only ones fetched, and progress counts those pieces.
MSIZE=524288; MP1=$((MSIZE / 3)); MP2=$((2 * MSIZE / 3))     # the fixture's three cuts
python3 -c 'import sys; d=open(sys.argv[1],"rb").read(); open(sys.argv[2],"wb").write(d[int(sys.argv[3]):int(sys.argv[4])])' "$TOR/m.bin" "$TOR/p1.expected" 0 "$MP1"
python3 -c 'import sys; d=open(sys.argv[1],"rb").read(); open(sys.argv[2],"wb").write(d[int(sys.argv[3]):int(sys.argv[4])])' "$TOR/m.bin" "$TOR/p2.expected" "$MP1" "$MP2"
python3 -c 'import sys; d=open(sys.argv[1],"rb").read(); open(sys.argv[2],"wb").write(d[int(sys.argv[3]):int(sys.argv[4])])' "$TOR/m.bin" "$TOR/p3.expected" "$MP2" "$MSIZE"
sel_hash() { shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1; }
SEL_FIRST=$((MP1 / 16384)); SEL_LAST=$(((MP2 - 1) / 16384)); SEL_PIECES=$((SEL_LAST - SEL_FIRST + 1))

$BIN -d "$TOR/sel2" --listen-port 49319 --no-dht-announce --select-file=2 "$TOR/multi.torrent" >"$TOR/sel2.log" 2>&1
expect_code "B-29: --select-file=2 downloads" 0 $?
if [ -f "$TOR/sel2/m.bin/sub/part2.bin" ] && [ ! -e "$TOR/sel2/m.bin/part1.bin" ] && [ ! -e "$TOR/sel2/m.bin/part3.bin" ]; then
  ok "B-29: only the selected file is written"
else
  bad "B-29: selection wrote the wrong file set"
fi
if [ -f "$TOR/sel2/m.bin/sub/part2.bin" ] && [ "$(sel_hash "$TOR/sel2/m.bin/sub/part2.bin")" = "$(sel_hash "$TOR/p2.expected")" ]; then
  ok "B-29: selected file is byte-exact"
else
  bad "B-29: selected file bytes differ"
fi
if grep -q "done, ${SEL_PIECES} pieces verified" "$TOR/sel2.log"; then
  ok "B-29: only the selected file's pieces are fetched (${SEL_PIECES} of 32)"
else
  bad "B-29: piece accounting ignored the selection"
  grep -a "done," "$TOR/sel2.log" | tail -1 | sed 's/^/       /'
fi

# `all` and no flag are the same run: every file, reassembled, byte-exact.
$BIN -q -d "$TOR/selall" --select-file=all "$TOR/multi.torrent"
expect_code "B-29: --select-file=all downloads" 0 $?
if [ -f "$TOR/selall/m.bin/part1.bin" ] && [ -f "$TOR/selall/m.bin/sub/part2.bin" ] && [ -f "$TOR/selall/m.bin/part3.bin" ]; then
  cat "$TOR/selall/m.bin/part1.bin" "$TOR/selall/m.bin/sub/part2.bin" "$TOR/selall/m.bin/part3.bin" > "$TOR/selall.joined"
  if [ "$(sel_hash "$TOR/selall.joined")" = "$MB" ]; then
    ok "B-29: --select-file=all matches the default download"
  else
    bad "B-29: --select-file=all content differs"
  fi
else
  bad "B-29: --select-file=all skipped a file"
fi

# A comma list and a range select the same file sets without a range parser bug.
$BIN -q -d "$TOR/sel13" --select-file=1,3 "$TOR/multi.torrent"
expect_code "B-29: --select-file=1,3 downloads" 0 $?
if [ -f "$TOR/sel13/m.bin/part1.bin" ] && [ -f "$TOR/sel13/m.bin/part3.bin" ] && [ ! -e "$TOR/sel13/m.bin/sub/part2.bin" ] \
   && [ "$(sel_hash "$TOR/sel13/m.bin/part1.bin")" = "$(sel_hash "$TOR/p1.expected")" ] \
   && [ "$(sel_hash "$TOR/sel13/m.bin/part3.bin")" = "$(sel_hash "$TOR/p3.expected")" ]; then
  ok "B-29: comma list fetches exactly files 1 and 3"
else
  bad "B-29: comma list wrong"
fi
$BIN -q -d "$TOR/sel23" --select-file=2-3 "$TOR/multi.torrent"
expect_code "B-29: --select-file=2-3 downloads" 0 $?
if [ -f "$TOR/sel23/m.bin/sub/part2.bin" ] && [ -f "$TOR/sel23/m.bin/part3.bin" ] && [ ! -e "$TOR/sel23/m.bin/part1.bin" ] \
   && [ "$(sel_hash "$TOR/sel23/m.bin/sub/part2.bin")" = "$(sel_hash "$TOR/p2.expected")" ] \
   && [ "$(sel_hash "$TOR/sel23/m.bin/part3.bin")" = "$(sel_hash "$TOR/p3.expected")" ]; then
  ok "B-29: range selects exactly files 2 and 3"
else
  bad "B-29: range wrong"
fi

# Malformed and out-of-range indexes are usage errors, never a silent default.
for sel_bad in 0 9 abc 3-1; do
  $BIN -q -d "$TOR/selbad" --select-file="$sel_bad" "$TOR/multi.torrent" >/dev/null 2>&1
  expect_code "B-29: --select-file=$sel_bad is a usage error" 2 $?
done

# A magnet resolves the same metainfo, so the selection must survive that path too.
MULTI_HASH=$(grep -o 'btih:[0-9a-f]*' "$WORK/seed.log" | head -1 | cut -d: -f2)
$BIN -q -d "$TOR/selmag" --select-file=3 "magnet:?xt=urn:btih:${MULTI_HASH}&dn=m.bin&tr=http://127.0.0.1:${MF_TP}/announce"
expect_code "B-29: magnet + --select-file=3" 0 $?
if [ -f "$TOR/selmag/m.bin/part3.bin" ] && [ ! -e "$TOR/selmag/m.bin/part1.bin" ] && [ ! -e "$TOR/selmag/m.bin/sub/part2.bin" ] \
   && [ "$(sel_hash "$TOR/selmag/m.bin/part3.bin")" = "$(sel_hash "$TOR/p3.expected")" ]; then
  ok "B-29: magnet honours the file selection"
else
  bad "B-29: magnet selection wrong"
fi
stop_seed

start_seed "$TOR/bad.bin" "$TOR/bad.torrent" --size 262144 --piece 32768 --corrupt 2 --tracker-port 49320 --peer-port 49321
$BIN -q -d "$TOR/out3" "$TOR/bad.torrent" >/dev/null 2>&1
expect_code "corrupted piece is rejected (incomplete)" 7 $?
stop_seed

say "== udp tracker (BEP 15) =="
start_seed "$TOR/udp.bin" "$TOR/udp.torrent" --size 262144 --piece 32768 --tracker-port 49380 --peer-port 49381 --udp-tracker-port 49382 --announce-udp
UDP_SRC=$(shasum -a 256 "$TOR/udp.bin" | cut -d' ' -f1)

$BIN -q -d "$TOR/udpout" "$TOR/udp.torrent"
expect_code "torrent announced to a udp:// tracker" 0 $?
if [ "$(shasum -a 256 "$TOR/udpout/udp.bin" 2>/dev/null | cut -d' ' -f1)" = "$UDP_SRC" ]; then
  ok "udp-tracker download matches the seeder"
else
  bad "udp-tracker download differs"
fi

UDP_HASH=$(grep -o 'btih:[0-9a-f]*' "$WORK/seed.log" | head -1 | cut -d: -f2)
$BIN -q -d "$TOR/udpmag" "magnet:?xt=urn:btih:${UDP_HASH}&dn=udp.bin&tr=udp://127.0.0.1:49382"
expect_code "magnet through a udp:// tracker" 0 $?
if [ "$(shasum -a 256 "$TOR/udpmag/udp.bin" 2>/dev/null | cut -d' ' -f1)" = "$UDP_SRC" ]; then
  ok "udp-tracker magnet resolves and downloads"
else
  bad "udp-tracker magnet differs"
fi

# a tracker entry that cannot be parsed must not abort the list
printf 'udp://%s/file.bin\n  dir=%s\n  out=x.bin\n' "127.0.0.1:$PORT" "$TOR/badu" > "$TOR/badudp.txt"
$BIN -q -i "$TOR/badudp.txt" >/dev/null 2>&1
expect_code "plain http URL under udp:// is rejected cleanly" 3 $?
stop_seed

say "== magnet + DHT =="
# The seeder also speaks ut_metadata (BEP 9/10) and answers DHT get_peers (BEP 5),
# so both discovery paths can be exercised without touching the internet.
start_seed "$TOR/mag.bin" "$TOR/mag.torrent" --size 524288 --piece 32768 --tracker-port 49330 --peer-port 49331 --dht-port 49332
MAG_HASH=$(grep -o 'btih:[0-9a-f]*' "$WORK/seed.log" | head -1 | cut -d: -f2)
MAG_SRC=$(shasum -a 256 "$TOR/mag.bin" | cut -d' ' -f1)

$BIN -q -d "$TOR/out4" "magnet:?xt=urn:btih:${MAG_HASH}&dn=mag.bin&tr=http://127.0.0.1:49330/announce"
expect_code "magnet via tracker + ut_metadata" 0 $?
if [ "$(shasum -a 256 "$TOR/out4/mag.bin" 2>/dev/null | cut -d' ' -f1)" = "$MAG_SRC" ]; then
  ok "magnet download matches the seeder"
else
  bad "magnet download differs"
fi

$BIN -q -d "$TOR/out5" --no-default-trackers --dht-bootstrap 127.0.0.1:49332 "magnet:?xt=urn:btih:${MAG_HASH}&dn=mag.bin"
expect_code "magnet via DHT only (no tracker)" 0 $?
if [ "$(shasum -a 256 "$TOR/out5/mag.bin" 2>/dev/null | cut -d' ' -f1)" = "$MAG_SRC" ]; then
  ok "DHT-only download matches the seeder"
else
  bad "DHT-only download differs"
fi
stop_seed

$BIN -q -d "$TOR/out6" "magnet:?xt=urn:btih:zzzz&dn=x" >/dev/null 2>&1
expect_code "invalid magnet hash" 3 $?

say "== magnet metadata only (B-28) =="
# The seeder also serves the info dictionary over ut_metadata, so a magnet can stop right
# after the metadata: what triage ("what is in this swarm?") and a warm cache need. The
# ports sit apart from the fixtures above so the section never races them.
start_seed "$TOR/md.bin" "$TOR/md.torrent" --size 524288 --piece 16384 --multi --tracker-port 49640 --peer-port 49641
MD_HASH=$(grep -o 'btih:[0-9a-f]*' "$WORK/seed.log" | head -1 | cut -d: -f2)
MD_SRC=$(shasum -a 256 "$TOR/md.bin" | cut -d' ' -f1)
MD_MAG="magnet:?xt=urn:btih:${MD_HASH}&dn=md.bin&tr=http://127.0.0.1:49640/announce"

$BIN -q -d "$TOR/mdonly" --bt-metadata-only=true "$MD_MAG"
expect_code "B-28: --bt-metadata-only exits 0" 0 $?
if [ -f "$TOR/mdonly/${MD_HASH}.torrent" ]; then
  ok "B-28: the metainfo is written as <infohash>.torrent"
else
  bad "B-28: ${MD_HASH}.torrent was not written"
fi
# The file has to be a real .torrent — parse it, hash the info dictionary it carries and
# compare the file list with the fixture — and the directory must hold nothing else, so
# no payload piece was requested or created.
if python3 - "$TOR/mdonly" "$MD_HASH" <<'PY'
import hashlib, os, sys

folder, want_hash = sys.argv[1], sys.argv[2]
path = os.path.join(folder, want_hash + ".torrent")
names = sorted(os.listdir(folder))
if names != [want_hash + ".torrent"]:
    sys.exit("metadata-only directory holds %r" % (names,))

raw = open(path, "rb").read()

def decode(b, at):
    start = at
    tag = b[at:at+1]
    if tag == b"i":
        end = b.index(b"e", at)
        return int(b[at + 1:end]), end + 1, start
    if tag == b"l":
        at += 1
        out = []
        while b[at:at+1] != b"e":
            value, at, _ = decode(b, at)
            out.append(value)
        return out, at + 1, start
    if tag == b"d":
        at += 1
        out = {}
        while b[at:at+1] != b"e":
            key, at, _ = decode(b, at)
            value, at, _ = decode(b, at)
            out[key] = value
        return out, at + 1, start
    colon = b.index(b":", at)
    size = int(b[at:colon])
    return b[colon + 1:colon + 1 + size], colon + 1 + size, start

doc, end, _ = decode(raw, 0)
if end != len(raw):
    sys.exit("trailing bytes after the .torrent")
if sorted(doc) != [b"announce", b"announce-list", b"info"]:
    sys.exit("unexpected root keys: %r" % (sorted(doc),))
# The info dictionary must be embedded byte-for-byte: its hash is the magnet's infohash.
# Take the span from a real parse of the root dict, not a byte search that a tracker URL
# could satisfy by accident.
at = 1
span = None
while raw[at:at+1] != b"e":
    key, at, _ = decode(raw, at)
    vstart = at
    _, at, _ = decode(raw, at)
    if key == b"info":
        span = (vstart, at)
if span is None:
    sys.exit("no 'info' entry in the root dictionary")
start, info_end = span
info, _, _ = decode(raw, start)
if hashlib.sha1(raw[start:info_end]).hexdigest() != want_hash:
    sys.exit("info hash is %s, wanted %s" % (
        hashlib.sha1(raw[start:info_end]).hexdigest(), want_hash))
if not isinstance(info, dict):
    sys.exit("'info' is not a dictionary")
if info.get(b"name") != b"md.bin":
    sys.exit("name is %r" % (info.get(b"name"),))
if info.get(b"piece length") != 16384 or len(info.get(b"pieces", b"")) // 20 != 32:
    sys.exit("piece layout changed")
files = [(b"/".join(f[b"path"]).decode(), f[b"length"]) for f in info[b"files"]]
if files != [("part1.bin", 174762), ("sub/part2.bin", 174763), ("part3.bin", 174763)]:
    sys.exit("file list is %r" % (files,))
announce = doc[b"announce"]
if announce != b"http://127.0.0.1:49640/announce":
    sys.exit("announce is %r" % (announce,))
if [announce] not in doc[b"announce-list"] and announce not in doc[b"announce-list"]:
    sys.exit("announce is missing from announce-list")
PY
then
  ok "B-28: the saved metainfo parses, hashes and lists the fixture's files"
else
  bad "B-28: the saved metainfo is not a valid .torrent"
fi

# And it has to be usable: a normal run on the saved file downloads byte-exact.
$BIN -q -d "$TOR/mdfrom" --listen-port 49642 --no-dht-announce "$TOR/mdonly/${MD_HASH}.torrent"
expect_code "B-28: the saved .torrent downloads" 0 $?
if [ -f "$TOR/mdfrom/md.bin/part1.bin" ] && [ -f "$TOR/mdfrom/md.bin/sub/part2.bin" ] && [ -f "$TOR/mdfrom/md.bin/part3.bin" ]; then
  cat "$TOR/mdfrom/md.bin/part1.bin" "$TOR/mdfrom/md.bin/sub/part2.bin" "$TOR/mdfrom/md.bin/part3.bin" > "$TOR/md.joined"
  if [ "$(shasum -a 256 "$TOR/md.joined" | cut -d' ' -f1)" = "$MD_SRC" ]; then
    ok "B-28: the payload from the saved .torrent is byte-exact"
  else
    bad "B-28: the payload from the saved .torrent differs"
  fi
else
  bad "B-28: the saved .torrent produced the wrong file set"
fi

# --bt-save-metadata without metadata-only keeps downloading and caches the metainfo.
$BIN -q -d "$TOR/mdsave" --listen-port 49643 --no-dht-announce --bt-save-metadata=true "$MD_MAG"
expect_code "B-28: --bt-save-metadata downloads the payload" 0 $?
if [ -f "$TOR/mdsave/md.bin/part1.bin" ] && [ -f "$TOR/mdsave/md.bin/sub/part2.bin" ] && [ -f "$TOR/mdsave/md.bin/part3.bin" ]; then
  cat "$TOR/mdsave/md.bin/part1.bin" "$TOR/mdsave/md.bin/sub/part2.bin" "$TOR/mdsave/md.bin/part3.bin" > "$TOR/mdsave.joined"
  if [ "$(shasum -a 256 "$TOR/mdsave.joined" | cut -d' ' -f1)" = "$MD_SRC" ]; then
    ok "B-28: --bt-save-metadata leaves the payload download untouched"
  else
    bad "B-28: --bt-save-metadata changed the payload bytes"
  fi
else
  bad "B-28: --bt-save-metadata did not download the payload"
fi
if [ -f "$TOR/mdsave/${MD_HASH}.torrent" ]; then
  ok "B-28: --bt-save-metadata also cached the metainfo"
else
  bad "B-28: --bt-save-metadata wrote no .torrent"
fi

# A plain magnet is exactly what it was: payload only, no metainfo dropped on disk.
$BIN -q -d "$TOR/mdplain" --listen-port 49644 --no-dht-announce "$MD_MAG"
expect_code "B-28: a plain magnet still downloads" 0 $?
if [ -f "$TOR/mdplain/md.bin/part1.bin" ] && [ -f "$TOR/mdplain/md.bin/sub/part2.bin" ] && [ -f "$TOR/mdplain/md.bin/part3.bin" ]; then
  cat "$TOR/mdplain/md.bin/part1.bin" "$TOR/mdplain/md.bin/sub/part2.bin" "$TOR/mdplain/md.bin/part3.bin" > "$TOR/mdplain.joined"
  if [ "$(shasum -a 256 "$TOR/mdplain.joined" | cut -d' ' -f1)" = "$MD_SRC" ]; then
    ok "B-28: the plain magnet payload is byte-exact"
  else
    bad "B-28: the plain magnet payload differs"
  fi
else
  bad "B-28: the plain magnet no longer downloads"
fi
if [ ! -e "$TOR/mdplain/${MD_HASH}.torrent" ]; then
  ok "B-28: a plain magnet writes no .torrent"
else
  bad "B-28: a plain magnet wrote a .torrent unasked"
fi

# --out names the metainfo file; metadata-only still writes nothing else.
$BIN -q -d "$TOR/mdout" --bt-metadata-only=true --out=pick.torrent "$MD_MAG"
expect_code "B-28: --bt-metadata-only with --out" 0 $?
if [ -f "$TOR/mdout/pick.torrent" ] && [ "$(ls -A "$TOR/mdout" | wc -l | tr -d ' ')" = "1" ]; then
  ok "B-28: --out names the metainfo and nothing else is written"
else
  bad "B-28: --out wrote the wrong file set"
fi

# aria2's boolean flags demand true/false: a typo is a usage error before any network I/O.
for bad_b28 in "--bt-metadata-only=yes" "--bt-metadata-only=2" "--bt-save-metadata=maybe"; do
  $BIN -q -d "$TOR/mdbad" "$bad_b28" "$MD_MAG" >/dev/null 2>&1
  expect_code "B-28: ${bad_b28} is a usage error" 2 $?
done
stop_seed

say "== magnet metadata cache (B-28 load) =="
# --bt-load-saved-metadata makes a cached <infohash>.torrent the metainfo, so a later magnet
# skips the ut_metadata walk (and the tracker/DHT round trip that only feeds it). The magnets
# below name a dead tracker and a closed DHT port: with the flag the saved file's announce list
# is the only way to reach the peer, without it there is nothing to download from at all.
LC_TP=$(free_port); LC_PP=$(free_port); LC_DEAD=$(free_port); LC_LP=$(free_port)
start_seed "$TOR/lc.bin" "$TOR/lc.torrent" --size 524288 --piece 16384 --tracker-port "$LC_TP" --peer-port "$LC_PP"
LC_HASH=$(grep -o 'btih:[0-9a-f]*' "$WORK/seed.log" | head -1 | cut -d: -f2)
LC_SRC=$(shasum -a 256 "$TOR/lc.bin" | cut -d' ' -f1)
LC_TR="magnet:?xt=urn:btih:${LC_HASH}&dn=lc.bin&tr=http://127.0.0.1:${LC_TP}/announce"
LC_COLD="magnet:?xt=urn:btih:${LC_HASH}&dn=lc.bin&tr=http://127.0.0.1:${LC_DEAD}/announce"

# The cache is exactly the file --bt-metadata-only writes; the load path consumes it.
$BIN -q -d "$TOR/lccache" --bt-metadata-only=true "$LC_TR"
expect_code "B-28c: --bt-metadata-only seeds the cache" 0 $?
if [ -f "$TOR/lccache/${LC_HASH}.torrent" ]; then
  ok "B-28c: the cache holds <infohash>.torrent"
else
  bad "B-28c: no cached metainfo to load"
fi

# Loaded from --dir: the metadata walk never runs, and the payload still arrives byte-exact.
mkdir -p "$TOR/lcload"
cp "$TOR/lccache/${LC_HASH}.torrent" "$TOR/lcload/"
$BIN -d "$TOR/lcload" --bt-load-saved-metadata=true --no-default-trackers --no-dht-announce \
  --dht-bootstrap "127.0.0.1:${LC_DEAD}" --listen-port "$LC_LP" "$LC_COLD" >"$WORK/lcload.log" 2>&1
expect_code "B-28c: a cached .torrent starts a magnet whose tracker and DHT are dead" 0 $?
if grep -q "metadata loaded from" "$WORK/lcload.log"; then
  ok "B-28c: the run reports the cached metainfo"
else
  bad "B-28c: the cached metainfo was not used"
fi
if [ -f "$TOR/lcload/lc.bin" ] && [ "$(shasum -a 256 "$TOR/lcload/lc.bin" | cut -d' ' -f1)" = "$LC_SRC" ]; then
  ok "B-28c: the payload from the cached metainfo is byte-exact"
else
  bad "B-28c: the payload from the cached metainfo differs"
fi

# Flag off, same cache on disk: today's behaviour, no peer and no metadata, exit 7.
$BIN -q -d "$TOR/lcnoflag" --no-default-trackers --no-dht-announce \
  --dht-bootstrap "127.0.0.1:${LC_DEAD}" --listen-port "$LC_LP" "$LC_COLD" >/dev/null 2>&1
expect_code "B-28c: without the flag a tracker-less magnet still fails on discovery" 7 $?

# An explicit =false is the same as leaving it out.
$BIN -q -d "$TOR/lcfalse" --bt-load-saved-metadata=false --no-default-trackers --no-dht-announce \
  --listen-port "$LC_LP" "$LC_TR"
expect_code "B-28c: --bt-load-saved-metadata=false keeps the network path" 0 $?
if [ -f "$TOR/lcfalse/lc.bin" ] && [ "$(shasum -a 256 "$TOR/lcfalse/lc.bin" | cut -d' ' -f1)" = "$LC_SRC" ]; then
  ok "B-28c: the flag off downloads through ut_metadata as before"
else
  bad "B-28c: the flag off changed the download"
fi
if [ ! -e "$TOR/lcfalse/${LC_HASH}.torrent" ]; then
  ok "B-28c: loading never writes a .torrent of its own"
else
  bad "B-28c: the load path wrote a .torrent"
fi

# The second place searched: ~/.cache/baria2/<infohash>.torrent.
mkdir -p "$TOR/lchome/.cache/baria2"
cp "$TOR/lccache/${LC_HASH}.torrent" "$TOR/lchome/.cache/baria2/"
HOME="$TOR/lchome" $BIN -d "$TOR/lchomeout" --bt-load-saved-metadata=true --no-default-trackers \
  --no-dht-announce --dht-bootstrap "127.0.0.1:${LC_DEAD}" --listen-port "$LC_LP" "$LC_COLD" \
  >"$WORK/lchome.log" 2>&1
expect_code "B-28c: the home cache directory is searched too" 0 $?
if grep -q "lchome/.cache/baria2" "$WORK/lchome.log"; then
  ok "B-28c: the metainfo came from ~/.cache/baria2"
else
  bad "B-28c: the home cache was not used"
fi
if [ -f "$TOR/lchomeout/lc.bin" ] && [ "$(shasum -a 256 "$TOR/lchomeout/lc.bin" | cut -d' ' -f1)" = "$LC_SRC" ]; then
  ok "B-28c: the payload from the home cache is byte-exact"
else
  bad "B-28c: the payload from the home cache differs"
fi

# A damaged cache is a miss, not a failure: the network path runs to completion.
mkdir -p "$TOR/lcbad"
printf 'd4:infoi1e' > "$TOR/lcbad/${LC_HASH}.torrent"
$BIN -d "$TOR/lcbad" --bt-load-saved-metadata=true --no-default-trackers --no-dht-announce \
  --listen-port "$LC_LP" "$LC_TR" >"$WORK/lcbad.log" 2>&1
expect_code "B-28c: a corrupted cached .torrent falls back to the network" 0 $?
if grep -q "metadata loaded from" "$WORK/lcbad.log"; then
  bad "B-28c: a corrupted cache was accepted"
else
  ok "B-28c: a corrupted cache is treated as absent"
fi
if [ -f "$TOR/lcbad/lc.bin" ] && [ "$(shasum -a 256 "$TOR/lcbad/lc.bin" | cut -d' ' -f1)" = "$LC_SRC" ]; then
  ok "B-28c: the fallback download is byte-exact"
else
  bad "B-28c: the fallback download differs"
fi

# A valid .torrent for a different infohash is a miss too: the hash decides, not the name.
mkdir -p "$TOR/lcmis"
cp "$TOR/single.torrent" "$TOR/lcmis/${LC_HASH}.torrent"
$BIN -d "$TOR/lcmis" --bt-load-saved-metadata=true --no-default-trackers --no-dht-announce \
  --listen-port "$LC_LP" "$LC_TR" >"$WORK/lcmis.log" 2>&1
expect_code "B-28c: a cached .torrent with another infohash falls back" 0 $?
if [ -f "$TOR/lcmis/lc.bin" ] && [ "$(shasum -a 256 "$TOR/lcmis/lc.bin" | cut -d' ' -f1)" = "$LC_SRC" ]; then
  ok "B-28c: a mismatched cache is ignored and the right torrent arrives"
else
  bad "B-28c: a mismatched cache was used"
fi

# The config file sets it the way ~/.baria2.toml sets every other boolean.
mkdir -p "$TOR/lccfg/.cache/baria2"
cp "$TOR/lccache/${LC_HASH}.torrent" "$TOR/lccfg/.cache/baria2/"
printf 'bt-load-saved-metadata = true\n' > "$TOR/lccfg/.baria2.toml"
HOME="$TOR/lccfg" $BIN -d "$TOR/lccfgout" --no-default-trackers --no-dht-announce \
  --dht-bootstrap "127.0.0.1:${LC_DEAD}" --listen-port "$LC_LP" "$LC_COLD" >"$WORK/lccfg.log" 2>&1
expect_code "B-28c: bt-load-saved-metadata in the config file is honored" 0 $?
if grep -q "metadata loaded from" "$WORK/lccfg.log"; then
  ok "B-28c: the config key enables the cached metainfo"
else
  bad "B-28c: the config key was ignored"
fi

# aria2-style boolean: a typo, a missing value or a bad config value is a usage error.
for bad_lc in "--bt-load-saved-metadata=yes" "--bt-load-saved-metadata=1"; do
  $BIN -q -d "$TOR/lcbadflag" "$bad_lc" "$LC_TR" >/dev/null 2>&1
  expect_code "B-28c: ${bad_lc} is a usage error" 2 $?
done
$BIN -q "$LC_TR" --bt-load-saved-metadata >/dev/null 2>&1
expect_code "B-28c: --bt-load-saved-metadata without a value is a usage error" 2 $?
printf 'bt-load-saved-metadata = maybe\n' > "$TOR/lccfg/.baria2.toml"
HOME="$TOR/lccfg" $BIN -q -d "$TOR/lccfgout" "$LC_TR" >/dev/null 2>&1
expect_code "B-28c: a bad config value is a usage error" 2 $?
stop_seed

say "== seeding =="
start_seed "$TOR/sw.bin" "$TOR/sw.torrent" --size 393216 --piece 32768 --tracker-port "$(free_port)" --peer-port "$(free_port)"
SW_SRC=$(shasum -a 256 "$TOR/sw.bin" | cut -d' ' -f1)

# Download with an open seed window, then pull the payload back out of baria2 itself.
$BIN -q -d "$TOR/seedout" --seed-time 1 --listen-port 49370 "$TOR/sw.torrent" &
SEEDJOB=$!
for _ in $(seq 1 150); do [ -f "$TOR/seedout/sw.bin" ] && break; sleep 0.2; done
sleep 1
BACK=$(python3 tests/torrent_leech.py --torrent "$TOR/sw.torrent" --port 49370 --out "$TOR/leech1.bin" 2>/dev/null)
if [ "$BACK" = "$SW_SRC" ]; then ok "baria2 serves pieces to another peer"; else bad "seeding returned wrong bytes"; fi
kill "$SEEDJOB" 2>/dev/null; wait "$SEEDJOB" 2>/dev/null

# A torrent already on disk must seed without downloading anything.
mkdir -p "$TOR/seedonly"
cp "$TOR/sw.bin" "$TOR/seedonly/sw.bin"
$BIN -q -d "$TOR/seedonly" --seed-time 1 --listen-port 49371 "$TOR/sw.torrent" &
SEEDJOB=$!
sleep 3
BACK2=$(python3 tests/torrent_leech.py --torrent "$TOR/sw.torrent" --port 49371 --out "$TOR/leech2.bin" 2>/dev/null)
if [ "$BACK2" = "$SW_SRC" ]; then ok "seeds a torrent already complete on disk"; else bad "already-complete seeding failed"; fi
kill "$SEEDJOB" 2>/dev/null; wait "$SEEDJOB" 2>/dev/null

# a limited torrent download must take longer than an unlimited one
read rc secs <<< "$(timed "$BIN" -q -d "$TOR/swl" --max-overall-download-limit=128K "$TOR/sw.torrent")"
expect_code "torrent download with an overall limit" 0 "$rc"
if awk -v s="$secs" 'BEGIN{exit !(s >= 1.0)}'; then
  ok "torrent download respected the limit (${secs}s)"
else
  bad "torrent limit not applied (${secs}s)"
fi
if [ "$(shasum -a 256 "$TOR/swl/sw.bin" 2>/dev/null | cut -d' ' -f1)" = "$SW_SRC" ]; then
  ok "limited torrent download is byte-exact"
else
  bad "limited torrent download differs"
fi

# and the same on the upload side, measured through the independent leecher
$BIN -q -d "$TOR/seedonly" --seed-time 1 --listen-port 49372 --max-overall-upload-limit=128K "$TOR/sw.torrent" &
SEEDJOB=$!
sleep 2
read rc secs <<< "$(timed python3 tests/torrent_leech.py --torrent "$TOR/sw.torrent" --port 49372 --out "$TOR/leech3.bin")"
expect_code "seeded upload with a limit" 0 "$rc"
if awk -v s="$secs" 'BEGIN{exit !(s >= 1.0)}'; then
  ok "upload respected the limit (${secs}s for the leecher)"
else
  bad "upload limit not applied (${secs}s)"
fi
kill "$SEEDJOB" 2>/dev/null; wait "$SEEDJOB" 2>/dev/null
stop_seed

say "== seeding policy (B-30) =="
# A small --seed-ratio must end the seeding window by itself, long before --seed-time. The
# upload is paced so the leecher is still pulling when the ratio is reached; it reports how
# many payload bytes actually arrived before baria2 hung up.
B30_TP=$(free_port); B30_PP=$(free_port)
start_seed "$TOR/rat.bin" "$TOR/rat.torrent" --size 393216 --piece 32768 --tracker-port "$B30_TP" --peer-port "$B30_PP"
B30_SRC=$(shasum -a 256 "$TOR/rat.bin" | cut -d' ' -f1)
mkdir -p "$TOR/ratseed" && cp "$TOR/rat.bin" "$TOR/ratseed/rat.bin"
B30_LP=$(free_port)
SECONDS=0
timeout 25 $BIN -q -d "$TOR/ratseed" --listen-port "$B30_LP" --seed-time 30 --seed-ratio=0.1 \
  --max-upload-limit=16K --no-dht-announce --no-default-trackers "$TOR/rat.torrent" &
SEEDJOB=$!
sleep 1
B30_RECV=$(timeout 40 python3 tests/torrent_leech.py --torrent "$TOR/rat.torrent" --port "$B30_LP" \
  --out "$TOR/ratleech.bin" --limit-bytes 524288 2>/dev/null)
wait "$SEEDJOB"; B30_RC=$?
SEEDJOB=""
B30_SECS=$SECONDS
expect_code "B-30: --seed-ratio ends the seeding window" 0 "$B30_RC"
if [ "$B30_SECS" -lt 20 ]; then
  ok "B-30: the ratio stopped seeding well before --seed-time (${B30_SECS}s, --seed-time 30 min)"
else
  bad "B-30: the ratio did not stop seeding (${B30_SECS}s)"
fi
# 393216 * 0.1 = 39321.6: the stop must come after that much went out, and before the whole
# payload (a leecher that got everything cannot show the ratio was the cause).
B30_GOT=$(printf '%s' "$B30_RECV" | sed -n 's/^received=\([0-9]*\)$/\1/p')
if [ -n "$B30_GOT" ] && [ "$B30_GOT" -ge 39322 ] && [ "$B30_GOT" -lt 393216 ]; then
  ok "B-30: the leecher got ${B30_GOT} of 393216 bytes before the ratio stopped the seeder"
else
  bad "B-30: leecher reported '${B30_RECV}' (wanted a partial count >= 39322)"
fi

# --seed-ratio=0 means "no ratio limit": the window lasts until --seed-time, even after the
# payload has been given back in full.
B30_LP2=$(free_port)
timeout 30 $BIN -q -d "$TOR/ratseed" --listen-port "$B30_LP2" --seed-ratio=0 --seed-time 1 \
  --no-dht-announce --no-default-trackers "$TOR/rat.torrent" &
SEEDJOB=$!
sleep 1
B30_FULL=$(timeout 40 python3 tests/torrent_leech.py --torrent "$TOR/rat.torrent" --port "$B30_LP2" \
  --out "$TOR/ratfull.bin" 2>/dev/null)
sleep 2
if kill -0 "$SEEDJOB" 2>/dev/null; then
  ok "B-30: --seed-ratio=0 keeps seeding until --seed-time"
else
  bad "B-30: --seed-ratio=0 stopped at the ratio"
fi
if [ "$B30_FULL" = "$B30_SRC" ]; then
  ok "B-30: the ratio=0 seeder served the whole payload"
else
  bad "B-30: the ratio=0 seeder returned wrong bytes"
fi
kill "$SEEDJOB" 2>/dev/null; wait "$SEEDJOB" 2>/dev/null
SEEDJOB=""
stop_seed

# --bt-stop-timeout: a real download, then no leecher. Once complete, one second of silence
# ends the run — no --seed-time involved.
B30_TP2=$(free_port); B30_PP2=$(free_port)
start_seed "$TOR/st.bin" "$TOR/st.torrent" --size 262144 --piece 32768 --tracker-port "$B30_TP2" --peer-port "$B30_PP2"
B30_ST_SRC=$(shasum -a 256 "$TOR/st.bin" | cut -d' ' -f1)
B30_LP3=$(free_port)
read B30_RC3 B30_SECS3 <<< "$(timed "$BIN" -q -d "$TOR/stdl" --listen-port "$B30_LP3" --bt-stop-timeout=1 --no-dht-announce --no-default-trackers "$TOR/st.torrent")"
expect_code "B-30: --bt-stop-timeout run completes" 0 "$B30_RC3"
if awk -v s="$B30_SECS3" 'BEGIN{exit !(s >= 1.0 && s <= 3.5)}'; then
  ok "B-30: --bt-stop-timeout=1 ended ${B30_SECS3}s after the start (download + 1s idle)"
else
  bad "B-30: --bt-stop-timeout=1 took ${B30_SECS3}s"
fi
if [ "$(shasum -a 256 "$TOR/stdl/st.bin" 2>/dev/null | cut -d' ' -f1)" = "$B30_ST_SRC" ]; then
  ok "B-30: the stop-timeout run downloaded byte-exact"
else
  bad "B-30: the stop-timeout run's payload differs"
fi

# Both keys are accepted in ~/.baria2.toml and still apply.
mkdir -p "$TOR/b30home" "$TOR/b30cfg" && cp "$TOR/st.bin" "$TOR/b30cfg/st.bin"
printf 'seed-ratio = 0\nbt-stop-timeout = 1\n' > "$TOR/b30home/.baria2.toml"
B30_LP4=$(free_port)
read B30_RC4 B30_SECS4 <<< "$(HOME="$TOR/b30home" timed "$BIN" -q -d "$TOR/b30cfg" --listen-port "$B30_LP4" --no-dht-announce --no-default-trackers "$TOR/st.torrent")"
expect_code "B-30: config keys seed-ratio/bt-stop-timeout are accepted" 0 "$B30_RC4"
if awk -v s="$B30_SECS4" 'BEGIN{exit !(s <= 3.5)}'; then
  ok "B-30: the config stall timeout ended the run (${B30_SECS4}s)"
else
  bad "B-30: the config stall timeout was ignored (${B30_SECS4}s)"
fi
stop_seed

# Malformed values are usage errors, before any network I/O.
for b30_bad in "--seed-ratio=abc" "--seed-ratio=-1" "--seed-ratio=1.2.3" "--seed-ratio=1,5" "--bt-stop-timeout=soon" "--bt-stop-timeout=-2"; do
  $BIN -q "$b30_bad" "$TOR/st.torrent" >/dev/null 2>&1
  expect_code "B-30: ${b30_bad} is a usage error" 2 $?
done
if $BIN --help 2>&1 | grep -q -- "--seed-ratio" && $BIN --help 2>&1 | grep -q -- "--bt-stop-timeout"; then
  ok "B-30: both seeding policy flags are in --help"
else
  bad "B-30: --help does not document the seeding policy"
fi

say "== streaming priority pieces (B-31) =="
# The first (and last) pieces must be asked for before the middle. The seeder logs every
# requested piece index in arrival order, so the assertion is a bounded window over the
# request order — no timing involved. One peer means the request order is the claim order.
# Every case gets its own seeder, ports and request log, so the windows cannot bleed.
B31_DIR="$TOR/b31"; mkdir -p "$B31_DIR"
b31_order() { # request-log -> "i j k ..." distinct indexes in request order
  python3 - "$1" <<'PY'
import sys
seen = []
for line in open(sys.argv[1]).read().split():
    i = int(line)
    if i not in seen:
        seen.append(i)
print(" ".join(str(i) for i in seen))
PY
}
b31_seed() { # tag size piece extra...
  local tag="$1" size="$2" piece="$3"
  shift 3
  local tp pp
  tp=$(free_port); pp=$(free_port)
  start_seed "$B31_DIR/src-$tag.bin" "$B31_DIR/$tag.torrent" --size "$size" --piece "$piece" \
    --tracker-port "$tp" --peer-port "$pp" --request-log "$B31_DIR/req-$tag.log" "$@"
}
b31_hash() { shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1; }

# --bt-prioritize-piece=head=64K: with 16 KiB pieces the first 64 KiB are pieces 0-3, so
# they must all be requested before any middle piece. 32 pieces keep the window bounded.
b31_seed head 524288 16384
B31_SRC=$(b31_hash "$B31_DIR/src-head.bin")
$BIN -q -d "$B31_DIR/out-head" --listen-port "$(free_port)" --no-dht-announce \
  --bt-prioritize-piece=head=64K "$B31_DIR/head.torrent"
expect_code "B-31: --bt-prioritize-piece=head=64K downloads" 0 $?
if [ "$(b31_hash "$B31_DIR/out-head/src-head.bin")" = "$B31_SRC" ]; then
  ok "B-31: the prioritised download is byte-exact"
else
  bad "B-31: the prioritised download differs"
fi
if python3 - "$B31_DIR/req-head.log" <<'PY'
import sys
seen = []
for line in open(sys.argv[1]).read().split():
    i = int(line)
    if i not in seen:
        seen.append(i)
# 64 KiB / 16 KiB = four head pieces, requested first and in order.
if seen[:4] != [0, 1, 2, 3]:
    sys.exit("the head window is %r" % (seen[:4],))
if 16 in seen[:4]:
    sys.exit("a middle piece arrived inside the head window")
PY
then
  ok "B-31: the head pieces are requested before the middle ($(b31_order "$B31_DIR/req-head.log" | cut -c1-24)...)"
else
  bad "B-31: the head pieces were not requested first ($(b31_order "$B31_DIR/req-head.log"))"
fi

# The flag's bare form means 1M: with a 512 KiB payload that covers every piece, which is
# capped rather than clamped away into an error.
$BIN -q -d "$B31_DIR/out-bare" --listen-port "$(free_port)" --no-dht-announce \
  --bt-prioritize-piece=head "$B31_DIR/head.torrent"
expect_code "B-31: a bare head means 1M and still downloads" 0 $?
if [ "$(b31_hash "$B31_DIR/out-bare/src-head.bin")" = "$B31_SRC" ]; then
  ok "B-31: a priority range larger than the payload is capped, not an error"
else
  bad "B-31: the bare-head download differs"
fi
stop_seed

# Both ends: the head pieces, then the tail's, then the middle. That order can only come
# from two priority passes, so it also proves the head list runs ahead of everything.
b31_seed headtail 524288 16384
$BIN -q -d "$B31_DIR/out-headtail" --listen-port "$(free_port)" --no-dht-announce \
  --bt-prioritize-piece=head=64K,tail=32K "$B31_DIR/headtail.torrent"
expect_code "B-31: --bt-prioritize-piece=head=64K,tail=32K downloads" 0 $?
if [ "$(b31_hash "$B31_DIR/out-headtail/src-headtail.bin")" = "$(b31_hash "$B31_DIR/src-headtail.bin")" ]; then
  ok "B-31: head+tail download is byte-exact"
else
  bad "B-31: head+tail download differs"
fi
if python3 - "$B31_DIR/req-headtail.log" <<'PY'
import sys
seen = []
for line in open(sys.argv[1]).read().split():
    i = int(line)
    if i not in seen:
        seen.append(i)
if seen[:6] != [0, 1, 2, 3, 30, 31]:
    sys.exit("window is %r" % (seen[:8],))
rest = seen[6:]
if rest != list(range(4, 30)):
    sys.exit("the rest is %r" % (rest,))
PY
then
  ok "B-31: head pieces, then tail pieces, then the middle"
else
  bad "B-31: head+tail order is $(b31_order "$B31_DIR/req-headtail.log")"
fi
stop_seed

# tail alone: the last 64 KiB (pieces 28-31) arrive first.
b31_seed tail 524288 16384
$BIN -q -d "$B31_DIR/out-tail" --listen-port "$(free_port)" --no-dht-announce \
  --bt-prioritize-piece=tail=64K "$B31_DIR/tail.torrent"
expect_code "B-31: --bt-prioritize-piece=tail=64K downloads" 0 $?
if [ "$(b31_hash "$B31_DIR/out-tail/src-tail.bin")" = "$(b31_hash "$B31_DIR/src-tail.bin")" ]; then
  ok "B-31: the tail download is byte-exact"
else
  bad "B-31: the tail download differs"
fi
if python3 - "$B31_DIR/req-tail.log" <<'PY'
import sys
seen = []
for line in open(sys.argv[1]).read().split():
    i = int(line)
    if i not in seen:
        seen.append(i)
if seen[:4] != [28, 29, 30, 31]:
    sys.exit("the tail window is %r" % (seen[:4],))
PY
then
  ok "B-31: the tail pieces are requested before the middle"
else
  bad "B-31: the tail order is $(b31_order "$B31_DIR/req-tail.log")"
fi
stop_seed

# Head pieces already verified on disk are never requested again: the priority list is
# filtered by the shared state, not by a private copy of what the run wants.
b31_seed resume 524288 16384
mkdir -p "$B31_DIR/out-resume"
head -c 65536 "$B31_DIR/src-resume.bin" > "$B31_DIR/out-resume/src-resume.bin"
$BIN -q -d "$B31_DIR/out-resume" --listen-port "$(free_port)" --no-dht-announce \
  --bt-prioritize-piece=head=64K "$B31_DIR/resume.torrent"
expect_code "B-31: a resume with the head already on disk completes" 0 $?
if [ "$(b31_hash "$B31_DIR/out-resume/src-resume.bin")" = "$(b31_hash "$B31_DIR/src-resume.bin")" ]; then
  ok "B-31: the resumed payload is byte-exact"
else
  bad "B-31: the resumed payload differs"
fi
if python3 - "$B31_DIR/req-resume.log" <<'PY'
import sys
seen = []
for line in open(sys.argv[1]).read().split():
    i = int(line)
    if i not in seen:
        seen.append(i)
if any(i < 4 for i in seen):
    sys.exit("finished pieces were requested again: %r" % (seen[:8],))
if seen != list(range(4, 32)):
    sys.exit("the resume requested %r" % (seen,))
PY
then
  ok "B-31: verified head pieces are not requested again"
else
  bad "B-31: the priority list ignored the pieces already on disk"
fi
stop_seed

# Without the flag nothing changes: every piece, in the ring order, byte-exact.
b31_seed plain 524288 16384
$BIN -q -d "$B31_DIR/out-plain" --listen-port "$(free_port)" --no-dht-announce "$B31_DIR/plain.torrent"
expect_code "B-31: no flag still downloads" 0 $?
if [ "$(b31_hash "$B31_DIR/out-plain/src-plain.bin")" = "$(b31_hash "$B31_DIR/src-plain.bin")" ]; then
  ok "B-31: the default run is byte-exact"
else
  bad "B-31: the default run differs"
fi
if [ "$(b31_order "$B31_DIR/req-plain.log")" = "0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31" ]; then
  ok "B-31: without the flag the request order is unchanged"
else
  bad "B-31: the default order changed ($(b31_order "$B31_DIR/req-plain.log"))"
fi
stop_seed

# --stream-piece-selector=head: the tail range still wins first, and after it the lowest
# free piece is claimed rather than the ring's cursor. aria2's other selectors are refused.
b31_seed inorder 524288 16384
$BIN -q -d "$B31_DIR/out-inorder" --listen-port "$(free_port)" --no-dht-announce \
  --stream-piece-selector=head --bt-prioritize-piece=tail=32K "$B31_DIR/inorder.torrent"
expect_code "B-31: --stream-piece-selector=head downloads" 0 $?
if [ "$(b31_hash "$B31_DIR/out-inorder/src-inorder.bin")" = "$(b31_hash "$B31_DIR/src-inorder.bin")" ]; then
  ok "B-31: the head selector download is byte-exact"
else
  bad "B-31: the head selector download differs"
fi
if python3 - "$B31_DIR/req-inorder.log" <<'PY'
import sys
seen = []
for line in open(sys.argv[1]).read().split():
    i = int(line)
    if i not in seen:
        seen.append(i)
if seen[:2] != [30, 31]:
    sys.exit("the tail window is %r" % (seen[:4],))
if seen[2:] != list(range(0, 30)):
    sys.exit("the rest is %r" % (seen[2:],))
PY
then
  ok "B-31: after the tail the lowest free piece is claimed first"
else
  bad "B-31: head selector order is $(b31_order "$B31_DIR/req-inorder.log")"
fi
stop_seed

# B-29 cooperation: with --select-file=2 the head pieces 0-1 are SKIP, so a head range that
# names them is passed over instead of requesting unselected bytes, and completion still
# counts only the selected file's 12 pieces.
b31_seed skip 524288 16384 --multi
$BIN -d "$B31_DIR/out-skip" --listen-port "$(free_port)" --no-dht-announce \
  --select-file=2 --bt-prioritize-piece=head=32K "$B31_DIR/skip.torrent" >"$B31_DIR/skip.log" 2>&1
expect_code "B-31: head priority with --select-file=2 downloads" 0 $?
if [ -f "$B31_DIR/out-skip/src-skip.bin/sub/part2.bin" ] && [ ! -e "$B31_DIR/out-skip/src-skip.bin/part1.bin" ]; then
  ok "B-31: the selection still writes only the selected file"
else
  bad "B-31: the selection wrote the wrong file set"
fi
if grep -q "done, 12 pieces verified" "$B31_DIR/skip.log"; then
  ok "B-31: completion still counts the 12 selected pieces"
else
  bad "B-31: piece accounting ignored the selection"
fi
if python3 - "$B31_DIR/req-skip.log" <<'PY'
import sys
seen = []
for line in open(sys.argv[1]).read().split():
    i = int(line)
    if i not in seen:
        seen.append(i)
if any(i < 10 for i in seen):
    sys.exit("an unselected piece was requested: %r" % (seen[:8],))
if seen[:2] != [10, 11]:
    sys.exit("the first wanted pieces are %r" % (seen[:4],))
PY
then
  ok "B-31: SKIPped head pieces are never requested"
else
  bad "B-31: the head range requested unselected pieces ($(b31_order "$B31_DIR/req-skip.log"))"
fi
stop_seed

# The same two settings in ~/.baria2.toml, and both still apply.
b31_seed cfg 524288 16384
mkdir -p "$B31_DIR/home"
printf 'bt-prioritize-piece = "head=64K, tail=32K"\nstream-piece-selector = head\n' > "$B31_DIR/home/.baria2.toml"
HOME="$B31_DIR/home" $BIN -q -d "$B31_DIR/out-cfg" --listen-port "$(free_port)" --no-dht-announce \
  "$B31_DIR/cfg.torrent" >"$B31_DIR/cfg.log" 2>&1
expect_code "B-31: the config keys are accepted" 0 $?
if [ "$(b31_hash "$B31_DIR/out-cfg/src-cfg.bin")" = "$(b31_hash "$B31_DIR/src-cfg.bin")" ]; then
  ok "B-31: the config keys download byte-exact"
else
  bad "B-31: the config-driven download differs"
fi
if python3 - "$B31_DIR/req-cfg.log" <<'PY'
import sys
seen = []
for line in open(sys.argv[1]).read().split():
    i = int(line)
    if i not in seen:
        seen.append(i)
if seen[:6] != [0, 1, 2, 3, 30, 31]:
    sys.exit("window is %r" % (seen[:8],))
PY
then
  ok "B-31: the config keys set the request order"
else
  bad "B-31: the config keys were ignored"
fi
stop_seed
printf 'stream-piece-selector = random\n' > "$B31_DIR/home/.baria2.toml"
HOME="$B31_DIR/home" $BIN -q -d "$B31_DIR/out-cfgbad" "$B31_DIR/cfg.torrent" >/dev/null 2>&1
expect_code "B-31: a bad config selector is a usage error" 2 $?

# Malformed values are usage errors before any network I/O, like every other aria2 flag.
for b31_bad in "--bt-prioritize-piece=head=" "--bt-prioritize-piece=head=0" \
               "--bt-prioritize-piece=middle=64K" "--bt-prioritize-piece=head=abc" \
               "--bt-prioritize-piece=head=64K,head=1M" "--bt-prioritize-piece=" \
               "--stream-piece-selector=random" "--stream-piece-selector=inorder" \
               "--stream-piece-selector="; do
  $BIN -q -d "$B31_DIR/out-bad" "$b31_bad" "$B31_DIR/cfg.torrent" >/dev/null 2>&1
  expect_code "B-31: ${b31_bad} is a usage error" 2 $?
done

if $BIN --help 2>&1 | grep -q -- "--bt-prioritize-piece" \
   && $BIN --help 2>&1 | grep -q -- "--stream-piece-selector"; then
  ok "B-31: both streaming flags are in --help"
else
  bad "B-31: --help does not document the streaming flags"
fi

# The scheduler branches that no wall-clock test pins down: the priority list wins over the
# cursor ring, DONE/SKIP entries are passed over, and `head` ignores the cursor.
if [ -x "$BLOOD_BIN" ]; then
  for b31_case in "baria2.priority.the prioritize-piece grammar means 1M when a keyword carries no size" \
                   "baria2.priority.a priority range that names nothing is rejected" \
                   "baria2.priority.only default and head are selectors this build implements" \
                   "baria2.priority.the plan puts the head pieces, then the tail pieces, then the rest" \
                   "baria2.priority.the selector only flips the fallback order" \
                   "baria2.torrent_engine.the priority list is claimed before the cursor ring" \
                   "baria2.torrent_engine.a done or skipped priority piece is passed over" \
                   "baria2.torrent_engine.head selector ignores the cursor and walks from the lowest free piece"; do
    if "$BLOOD_BIN" test "$b31_case" --engine native > "$WORK/b31-unit.log" 2>&1; then
      ok "B-31: ${b31_case#baria2.*.}"
    else
      bad "B-31: ${b31_case#baria2.*.}"
      tail -n 4 "$WORK/b31-unit.log" | sed 's/^/       /'
    fi
  done
else
  say "  skip B-31 unit tests: no blood toolchain at $BLOOD_BIN"
fi

say "== peer exchange (B-13) =="
# Peer A holds no piece at all but speaks ut_pex: its extended handshake declares the
# extension and its first pex message names peer B, which does hold the payload. A downloader
# that honours BEP 11 reaches B and finishes byte-exact; one that does not stays stuck at A.
# The fixture logs every extended message either peer receives, so what crossed the wire is
# asserted instead of guessed.
B13_DIR="$TOR/b13"; mkdir -p "$B13_DIR/home"
pex_start() { # announce log
  local mode="$1" log="$2"
  local tp pa pb
  tp=$(free_port); pa=$(free_port); pb=$(free_port)
  python3 tests/torrent_pex.py --payload "$B13_DIR/src.bin" --torrent "$B13_DIR/t.torrent" \
    --size 262144 --piece 16384 --tracker-port "$tp" --pex-port "$pa" --data-port "$pb" \
    --announce "$mode" --log "$log" >"$B13_DIR/srv.log" 2>&1 &
  SEED_PID=$!
  for _ in $(seq 1 50); do grep -q "pex:" "$B13_DIR/srv.log" 2>/dev/null && break; sleep 0.1; done
  wait_port "$tp"; wait_port "$pa"; wait_port "$pb"
}
b13_hash() { shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1; }

pex_start pex "$B13_DIR/pex.log"
B13_SRC=$(b13_hash "$B13_DIR/src.bin")
$BIN -q -d "$B13_DIR/out-pex" --listen-port "$(free_port)" --no-default-trackers \
  --no-dht-announce "$B13_DIR/t.torrent"
expect_code "B-13: a ut_pex torrent downloads" 0 $?
if [ "$(b13_hash "$B13_DIR/out-pex/src.bin")" = "$B13_SRC" ]; then
  ok "B-13: the peer named over ut_pex served the payload byte-exact"
else
  bad "B-13: the pex download differs (the named peer was not used)"
fi
if grep -q "^B pex added=" "$B13_DIR/pex.log"; then
  ok "B-13: baria2 sent the connected peer a ut_pex message"
else
  bad "B-13: baria2 never sent a ut_pex message ($(tr '\n' ';' < "$B13_DIR/pex.log"))"
fi
if grep -q "^A ext-handshake" "$B13_DIR/pex.log"; then
  ok "B-13: baria2 declared ut_pex in its extended handshake"
else
  bad "B-13: no extended handshake reached the ut_pex peer"
fi
stop_seed

# The tracker points straight at the payload peer here, so the download succeeds without any
# peer exchange at all — and the log proves whether an extended message was sent.
pex_start data "$B13_DIR/on.log"
$BIN -q -d "$B13_DIR/out-on" --listen-port "$(free_port)" --no-default-trackers \
  --no-dht-announce "$B13_DIR/t.torrent"
expect_code "B-13: the same torrent without pex discovery downloads" 0 $?
if [ "$(b13_hash "$B13_DIR/out-on/src.bin")" = "$B13_SRC" ]; then
  ok "B-13: the plain download is byte-exact"
else
  bad "B-13: the plain download differs"
fi
if grep -q "^B ext-handshake" "$B13_DIR/on.log"; then
  ok "B-13: ut_pex is on by default"
else
  bad "B-13: no extended handshake was sent by default"
fi
stop_seed

pex_start data "$B13_DIR/off.log"
$BIN -q -d "$B13_DIR/out-off" --listen-port "$(free_port)" --no-default-trackers \
  --no-dht-announce --no-ut-pex "$B13_DIR/t.torrent"
expect_code "B-13: --no-ut-pex still downloads" 0 $?
if [ "$(b13_hash "$B13_DIR/out-off/src.bin")" = "$B13_SRC" ]; then
  ok "B-13: --no-ut-pex download is byte-exact"
else
  bad "B-13: --no-ut-pex download differs"
fi
if [ -s "$B13_DIR/off.log" ]; then
  bad "B-13: --no-ut-pex still sent an extended message ($(tr '\n' ';' < "$B13_DIR/off.log"))"
else
  ok "B-13: --no-ut-pex sends no extended message"
fi
stop_seed

pex_start data "$B13_DIR/cfg.log"
printf 'ut-pex = false\n' > "$B13_DIR/home/.baria2.toml"
HOME="$B13_DIR/home" $BIN -q -d "$B13_DIR/out-cfg" --listen-port "$(free_port)" \
  --no-default-trackers --no-dht-announce "$B13_DIR/t.torrent"
expect_code "B-13: config ut-pex = false still downloads" 0 $?
if [ "$(b13_hash "$B13_DIR/out-cfg/src.bin")" = "$B13_SRC" ]; then
  ok "B-13: the config-key download is byte-exact"
else
  bad "B-13: the config-key download differs"
fi
if [ -s "$B13_DIR/cfg.log" ]; then
  bad "B-13: config ut-pex = false still sent an extended message"
else
  ok "B-13: config ut-pex = false silences the exchange"
fi
stop_seed
printf 'ut-pex = maybe\n' > "$B13_DIR/home/.baria2.toml"
HOME="$B13_DIR/home" $BIN -q -d "$B13_DIR/out-cfgbad" "$B13_DIR/t.torrent" >/dev/null 2>&1
expect_code "B-13: a bad ut-pex value is a usage error" 2 $?

if $BIN --help 2>&1 | grep -q -- "--no-ut-pex"; then
  ok "B-13: --no-ut-pex is in --help"
else
  bad "B-13: --help does not document --no-ut-pex"
fi

# The wire format and the scheduler branches no wall-clock test pins down.
if [ -x "$BLOOD_BIN" ]; then
  for b13_case in "baria2.pex.ut_pex encodes the BEP 11 fixture byte for byte" \
                   "baria2.pex.ut_pex decodes the BEP 11 fixture" \
                   "baria2.pex.a ut_pex message without dropped still decodes" \
                   "baria2.pex.a ut_pex message with a flag count that disagrees is refused" \
                   "baria2.pex.a non-pex or truncated ut_pex body is refused" \
                   "baria2.pex.the added list is bounded, so one message cannot flood the roster" \
                   "baria2.pex.the extended handshake names ut_pex with the message id we chose" \
                   "baria2.pex.ip text and value round trip" \
                   "baria2.torrent_engine.rarest-first takes the piece the fewest peers advertise" \
                   "baria2.torrent_engine.a tie in the rarest-first scan falls back to the cursor ring" \
                   "baria2.torrent_engine.rarest-first only claims pieces this peer actually has" \
                   "baria2.torrent_engine.the B-31 priority list still wins over rarest-first" \
                   "baria2.torrent_engine.endgame claims a piece another peer already has in flight" \
                   "baria2.torrent_engine.endgame leaves a finished piece alone and never revives a skip" \
                   "baria2.torrent_engine.a BEP 10 handshake names the peer's ut_pex id"; do
    if "$BLOOD_BIN" test "$b13_case" --engine native > "$WORK/b13-unit.log" 2>&1; then
      ok "B-13: ${b13_case#baria2.*.}"
    else
      bad "B-13: ${b13_case#baria2.*.}"
      tail -n 4 "$WORK/b13-unit.log" | sed 's/^/       /'
    fi
  done
else
  say "  skip B-13 unit tests: no blood toolchain at $BLOOD_BIN"
fi

say "== dht announce + node table =="
start_seed "$TOR/ap.bin" "$TOR/ap.torrent" --size 262144 --piece 32768 --tracker-port 49390 --peer-port 49391 --dht-port 49392
AP_HASH=$(grep -o 'btih:[0-9a-f]*' "$WORK/seed.log" | head -1 | cut -d: -f2)
mkdir -p "$TOR/apseed" && cp "$TOR/ap.bin" "$TOR/apseed/ap.bin"
rm -f "$HOME/.cache/baria2/dht-nodes.txt"

$BIN -q -d "$TOR/apseed" --seed-time 0 --listen-port 49393 --dht-bootstrap 127.0.0.1:49392 --no-default-trackers "$TOR/ap.torrent"
expect_code "seed-only run with a DHT announce" 0 $?
if grep -q "announce_peer accepted: ${AP_HASH} port=49393" "$WORK/seed.log"; then
  ok "the DHT node accepted our announce_peer"
else
  bad "announce_peer never reached the node"
fi
TABLE="$HOME/.cache/baria2/dht-nodes.txt"
if [ -s "$TABLE" ] && grep -qE '^[0-9a-f]{40} 127\.0\.0\.1:49392$' "$TABLE"; then
  ok "node table persisted (id + address)"
else
  bad "node table missing or malformed"
fi

# the next run must start from the saved table instead of bootstrapping blind
OUT=$($BIN -d "$TOR/apseed" --seed-time 0 --listen-port 49394 --dht-bootstrap 127.0.0.1:49392 --no-default-trackers "$TOR/ap.torrent" 2>&1)
if printf '%s' "$OUT" | grep -q "DHT node(s) from the saved table"; then
  ok "second run loaded the saved table"
else
  bad "saved table was not reused"
fi

# and the flag turns the announcement off
: > "$WORK/seed.log"
$BIN -q -d "$TOR/apseed" --seed-time 0 --listen-port 49395 --dht-bootstrap 127.0.0.1:49392 --no-default-trackers --no-dht-announce "$TOR/ap.torrent"
expect_code "--no-dht-announce run" 0 $?
if grep -q "announce_peer accepted" "$WORK/seed.log"; then
  bad "--no-dht-announce still announced"
else
  ok "--no-dht-announce suppressed the announce"
fi
stop_seed

say "== dht server =="
start_seed "$TOR/srv.bin" "$TOR/srv.torrent" --size 131072 --piece 32768 --tracker-port 49400 --peer-port 49401
mkdir -p "$TOR/srvseed" && cp "$TOR/srv.bin" "$TOR/srvseed/srv.bin"
$BIN -q -d "$TOR/srvseed" --seed-time 60 --listen-port 49402 --dht-listen-port 49403 --dht-bootstrap 127.0.0.1:1 --no-default-trackers "$TOR/srv.torrent" &
DHTJOB=$!
# wait until the node actually answers, instead of guessing with sleeps
python3 - <<'PY' || true
import socket, time, sys
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.settimeout(0.3)
tx = b"zz"
q = b"d1:ad2:id20:" + b"\x44" * 20 + b"e1:q4:ping1:t2:" + tx + b"1:y1:qe"
for _ in range(60):
    sock.sendto(q, ("127.0.0.1", 49403))
    try:
        sock.recvfrom(2048)
        sys.exit(0)
    except socket.timeout:
        time.sleep(0.25)
sys.exit(1)
PY
if python3 tests/dht_client.py 127.0.0.1 49403 > "$WORK/dht_client.log" 2>&1; then
  ok "the DHT node answers ping/find_node/get_peers/announce_peer"
else
  bad "DHT protocol test failed"
  sed -n '1,12p' "$WORK/dht_client.log" | sed 's/^/       /'
fi
if grep -q "the announced peer comes back in values" "$WORK/dht_client.log"; then
  ok "an announced peer is served back to the next lookup"
fi
kill "$DHTJOB" 2>/dev/null; wait "$DHTJOB" 2>/dev/null
stop_seed

say "== iterative DHT lookup (B-14) =="
# A chain of 40 nodes where each link knows only the next one and every link is closer to the
# info hash than the last. Only the last link holds the peer, so a lookup that stops after a
# fixed number of queries (the old walk stopped at 24) never reaches it.
start_seed "$TOR/chain.bin" "$TOR/chain.torrent" --size 262144 --piece 32768 --tracker-port 49500 --peer-port 49501
CH_HASH=$(grep -o 'btih:[0-9a-f]*' "$WORK/seed.log" | head -1 | cut -d: -f2)
CH_SRC=$(shasum -a 256 "$TOR/chain.bin" | cut -d' ' -f1)
rm -f "$HOME/.cache/baria2/dht-nodes.txt"
python3 tests/dht_chain.py --base-port 49510 --depth 40 --info-hash "$CH_HASH" \
  --peer-port 49501 --log "$WORK/chain.log" --ready "$WORK/chain.ready" >"$WORK/chain.out" 2>&1 &
CHAINJOB=$!
for _ in $(seq 1 50); do [ -f "$WORK/chain.ready" ] && break; sleep 0.1; done

$BIN -q -d "$TOR/chainout" --listen-port 49561 --seed-time 0 \
  --no-default-trackers --dht-bootstrap 127.0.0.1:49510 \
  "magnet:?xt=urn:btih:${CH_HASH}&dn=chain.bin"
expect_code "magnet through a 40-hop DHT chain" 0 $?
if [ "$(shasum -a 256 "$TOR/chainout/chain.bin" 2>/dev/null | cut -d' ' -f1)" = "$CH_SRC" ]; then
  ok "B-14: the iterative lookup reached the peer 40 hops away"
else
  bad "B-14: chain download differs"
fi
# The peer is only reachable through the last link, so a query to it proves the lookup kept
# descending while each round found something closer instead of stopping at a query budget.
if grep -q '^node 39 ' "$WORK/chain.log" 2>/dev/null; then
  ok "B-14: the deepest link answered, past the 24-query bound it replaces"
else
  bad "B-14: the lookup never reached the end of the chain"
fi
kill "$CHAINJOB" 2>/dev/null; wait "$CHAINJOB" 2>/dev/null
CHAINJOB=""
stop_seed
rm -f "$HOME/.cache/baria2/dht-nodes.txt"

say "== community tracker list =="
# A magnet with no tr= can only be resolved through the merged list, so a hit here
# proves the list was parsed and used for the announce.
start_seed "$TOR/tl.bin" "$TOR/tl.torrent" --size 262144 --piece 32768 --tracker-port 49340 --peer-port 49341
TL_HASH=$(grep -o 'btih:[0-9a-f]*' "$WORK/seed.log" | head -1 | cut -d: -f2)
TL_SRC=$(shasum -a 256 "$TOR/tl.bin" | cut -d' ' -f1)

# list in aria2 form: bt-tracker=..., with a udp:// entry that must be skipped
printf 'bt-tracker=udp://127.0.0.1:1/announce,http://127.0.0.1:49340/announce\n' > "$TOR/list.txt"
$BIN -q -d "$TOR/out7" --tracker-list "$TOR/list.txt" "magnet:?xt=urn:btih:${TL_HASH}&dn=tl.bin"
expect_code "magnet resolved only via --tracker-list" 0 $?
if [ "$(shasum -a 256 "$TOR/out7/tl.bin" 2>/dev/null | cut -d' ' -f1)" = "$TL_SRC" ]; then
  ok "tracker-list download matches the seeder"
else
  bad "tracker-list download differs"
fi

# with the list disabled and no tracker in the magnet, discovery must fail cleanly
$BIN -q -d "$TOR/out8" --no-default-trackers --dht-bootstrap 127.0.0.1:9 "magnet:?xt=urn:btih:${TL_HASH}&dn=tl.bin" >/dev/null 2>&1
expect_code "--no-default-trackers leaves nothing to announce to" 7 $?
stop_seed

say "== exit codes =="
$BIN -q -d "$WORK/j" "$BASE/missing" >/dev/null 2>&1; expect_code "404 -> 3" 3 $?
$BIN --nope=1 "$BASE/file.bin" >/dev/null 2>&1; expect_code "bad flag -> 2" 2 $?
$BIN >/dev/null 2>&1; expect_code "no URL -> 2" 2 $?
$BIN -s abc "$BASE/file.bin" >/dev/null 2>&1; expect_code "bad value -> 2" 2 $?
$BIN -q https://nonexistent.invalid./x >/dev/null 2>&1; expect_code "unresolvable host -> 6" 6 $?

say "== resume (-c) =="
$BIN -q -x 4 -s 4 -d "$WORK/k" -o f.bin "$BASE/file.bin?delay=0.2" &
DL=$!
sleep 1.5
kill -9 "$DL" 2>/dev/null
wait "$DL" 2>/dev/null
if [ -f "$WORK/k/f.bin.baria2" ] && [ -f "$WORK/k/f.bin.part" ]; then
  ok "control file and .part left behind"
  PARTBEFORE=$(stat -c %s "$WORK/k/f.bin.part" 2>/dev/null || stat -f%z "$WORK/k/f.bin.part")
  DONEBEFORE=$(awk '$1=="0"{print $4}' "$WORK/k/f.bin.baria2" 2>/dev/null)
  SEGS=$(awk '$1=="segments"{print $2}' "$WORK/k/f.bin.baria2" 2>/dev/null)
  # B-03: the plan is many small work units, and the control file has to record all of
  # them or a resumed run would write at the wrong offsets.
  if [ "${SEGS:-0}" -gt 4 ]; then
    ok "B-03: control file records $SEGS work units for -s 4"
  else
    bad "B-03: control file records ${SEGS:-0} work unit(s) for -s 4"
  fi
  stats_reset /file.bin
  $BIN -q -c -x 4 -s 4 -d "$WORK/k" -o f.bin "$BASE/file.bin?delay=0.2"
  expect_code "resumed download" 0 $?
  cmp_hash "resumed content matches curl" "$WORK/k/f.bin"
  REFETCH=$(stats_field /file.bin bytes)
  if [ "$REFETCH" -lt "$BODY_SIZE" ]; then
    ok "B-03: resume fetched only the missing $REFETCH bytes"
  else
    bad "B-03: resume fetched $REFETCH bytes (a full re-download)"
  fi
  if [ ! -f "$WORK/k/f.bin.baria2" ]; then ok "control file removed after success"; else bad "control file still present"; fi
  say "     (.part was $PARTBEFORE bytes, segment 0 had $DONEBEFORE bytes when killed)"
else
  bad "no resume state produced by interruption"
fi

say "== per-chunk digests in the resume sidecar (B-10) =="
# 1 MiB chunks over the 5 MiB body. `-x 2 -s 2` plans eight 640 KiB units, so a chunk spans one
# and a half units: repairing a chunk has to keep the bytes before it and ask again for the rest.
b10_ranges_from() { # hdr.log line count
  tail -n "+$(($1 + 1))" "$WORK/hdr.log" 2>/dev/null | grep '^Range: bytes=' | sed 's/^Range: bytes=//' | cut -d- -f1 | sort -n | head -1
}
b10_first_missing() { # control file -> lowest start+done among the unfinished units
  awk '$1 ~ /^[0-9]+$/ { if ($4 < $3 - $2 + 1) { v = $2 + $4; if (best == "" || v < best) best = v } } END { print best + 0 }' "$1" 2>/dev/null
}
b10_interrupt() { # dir -> kills a run once the sidecar holds a digest for chunk 1
  rm -rf "$1"; mkdir -p "$1"
  "$BIN" -q -x 2 -s 2 -d "$1" -o f.bin "$BASE/file.bin?delay=0.05" >/dev/null 2>&1 &
  local pid=$!
  local i=0
  while [ "$i" -lt 150 ]; do
    if awk '$1=="chunk" && $2==1 {found=1} END{exit !found}' "$1/f.bin.baria2" 2>/dev/null; then break; fi
    sleep 0.1
    i=$((i + 1))
  done
  kill -9 "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
}

B10="$WORK/b10"
b10_interrupt "$B10"
if [ -f "$B10/f.bin.baria2" ] && [ -f "$B10/f.bin.part" ]; then
  B10_N=$(awk '$1=="chunk"{n++} END{print n+0}' "$B10/f.bin.baria2")
  B10_BAD=$(awk '$1=="chunk" && ($2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ || $4 !~ /^[0-9]+$/ || $5 !~ /^[0-9a-f]{64}$/){n++} END{print n+0}' "$B10/f.bin.baria2")
  if [ "${B10_N:-0}" -ge 2 ] && [ "${B10_BAD:-1}" -eq 0 ]; then
    ok "B-10: the sidecar records $B10_N per-chunk SHA-256 digests next to the segments"
  else
    bad "B-10: the sidecar has ${B10_N:-0} digest line(s), ${B10_BAD:-?} malformed"
  fi
  B10_HEX=$(awk '$1=="chunk" && $2==0 {print $5}' "$B10/f.bin.baria2")
  B10_CALC=$(dd if="$B10/f.bin.part" bs=1048576 count=1 2>/dev/null | shasum -a 256 | cut -d' ' -f1)
  if [ -n "$B10_HEX" ] && [ "$B10_HEX" = "$B10_CALC" ]; then
    ok "B-10: the chunk 0 digest is the SHA-256 of the bytes on disk"
  else
    bad "B-10: chunk 0 digest ${B10_HEX:-missing} does not match $B10_CALC"
  fi

  # Corrupt a chunk the sidecar has already sealed: the resume must notice, re-fetch from that
  # chunk's first byte and keep the verified prefix (chunk 0) instead of starting over.
  printf 'NOT-THE-REAL-PAYLOAD' | dd of="$B10/f.bin.part" bs=1 seek=1048576 conv=notrunc 2>/dev/null
  stats_reset /file.bin
  B10_MARK=$(wc -l < "$WORK/hdr.log")
  $BIN -q -c -x 2 -s 2 -d "$B10" -o f.bin "$BASE/file.bin?delay=0.05"
  expect_code "B-10: resume after corrupting a completed chunk" 0 $?
  cmp_hash "B-10: the repaired file is byte-exact" "$B10/f.bin"
  B10_MIN=$(b10_ranges_from "$B10_MARK")
  B10_FETCH=$(stats_field /file.bin bytes)
  if [ "${B10_MIN:-0}" = "1048576" ]; then
    ok "B-10: the resume re-fetched from the corrupt chunk at byte 1048576"
  else
    bad "B-10: the resume started at byte ${B10_MIN:-nothing}, wanted the corrupt chunk at 1048576"
  fi
  if [ "${B10_FETCH:-0}" -lt "$BODY_SIZE" ]; then
    ok "B-10: the repair kept the intact prefix ($B10_FETCH of $BODY_SIZE bytes fetched)"
  else
    bad "B-10: the repair fetched $B10_FETCH of $BODY_SIZE bytes (a full re-download)"
  fi

  # A different file at the same path: every recorded chunk mismatches, so nothing on disk can be
  # trusted and the resume has to fetch the whole body again.
  B10F="$WORK/b10foreign"
  b10_interrupt "$B10F"
  python3 - "$B10F/f.bin.part" "$BODY_SIZE" <<'PY'
import sys
path, size = sys.argv[1], int(sys.argv[2])
with open(path, "wb") as f:
    f.write(bytes((i * 7 + 3) % 251 for i in range(size)))
PY
  $BIN -q -c -x 2 -s 2 -d "$B10F" -o f.bin "$BASE/file.bin?delay=0.05"
  expect_code "B-10: resume over a foreign .part" 0 $?
  cmp_hash "B-10: a foreign .part is replaced, not trusted" "$B10F/f.bin"
else
  bad "B-10: no resume state produced by interruption"
fi

# A sidecar from before B-10 has no chunk block: it must still resume, trusting the bytes it
# recorded (today's behaviour) and downloading the rest.
B10O="$WORK/b10old"
b10_interrupt "$B10O"
if [ -f "$B10O/f.bin.baria2" ]; then
  awk 'BEGIN{drop=0} $1=="chunks"{drop=1} !drop{print}' "$B10O/f.bin.baria2" > "$B10O/legacy"
  mv "$B10O/legacy" "$B10O/f.bin.baria2"
  B10O_FIRST=$(b10_first_missing "$B10O/f.bin.baria2")
  stats_reset /file.bin
  $BIN -q -c -x 2 -s 2 -d "$B10O" -o f.bin "$BASE/file.bin?delay=0.05"
  expect_code "B-10: resume from a sidecar without digests" 0 $?
  cmp_hash "B-10: the digest-less resume is byte-exact" "$B10O/f.bin"
  if [ "$(stats_field /file.bin bytes)" -lt "$BODY_SIZE" ]; then
    ok "B-10: a sidecar without digests falls back to trusting the recorded progress"
  else
    bad "B-10: a sidecar without digests re-downloaded everything"
  fi
fi

# Nothing changed on disk: a clean resume must not re-hash-and-re-fetch, and must start exactly at
# the first byte the sidecar does not have.
B10C="$WORK/b10clean"
b10_interrupt "$B10C"
if [ -f "$B10C/f.bin.baria2" ]; then
  B10C_FIRST=$(b10_first_missing "$B10C/f.bin.baria2")
  stats_reset /file.bin
  B10C_MARK=$(wc -l < "$WORK/hdr.log")
  $BIN -q -c -x 2 -s 2 -d "$B10C" -o f.bin "$BASE/file.bin?delay=0.05"
  expect_code "B-10: clean resume" 0 $?
  cmp_hash "B-10: clean resume content matches curl" "$B10C/f.bin"
  B10C_MIN=$(b10_ranges_from "$B10C_MARK")
  B10C_BYTES=$(stats_field /file.bin bytes)
  if [ "${B10C_MIN:-0}" = "$B10C_FIRST" ]; then
    ok "B-10: clean resume started at the first missing byte ($B10C_FIRST), no chunk re-fetched"
  else
    bad "B-10: clean resume started at ${B10C_MIN:-nothing}, wanted $B10C_FIRST"
  fi
  if [ "${B10C_BYTES:-0}" -lt "$BODY_SIZE" ]; then
    ok "B-10: clean resume fetched only $B10C_BYTES of $BODY_SIZE bytes"
  else
    bad "B-10: clean resume fetched $B10C_BYTES of $BODY_SIZE bytes (a full re-download)"
  fi
fi

say "== file policy (B-24) =="
# The same URL mirrored twice into one directory must not destroy the first copy: aria2 keeps
# it and writes name.1.ext, then name.2.ext.
mtime_of() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }
mkdir -p "$WORK/fp1"
$BIN -q -x 1 -s 1 -d "$WORK/fp1" -o f.bin "$BASE/file.bin"
expect_code "B-24: first download" 0 $?
cmp_hash "B-24: first copy is byte-exact" "$WORK/fp1/f.bin"
$BIN -q -x 1 -s 1 -d "$WORK/fp1" -o f.bin "$BASE/file.bin"
expect_code "B-24: second download does not clobber" 0 $?
if [ -f "$WORK/fp1/f.1.bin" ]; then ok "B-24: an existing target becomes f.1.bin"; else bad "B-24: no f.1.bin after the second download"; fi
cmp_hash "B-24: the first copy survived" "$WORK/fp1/f.bin"
cmp_hash "B-24: the renamed copy has the same bytes" "$WORK/fp1/f.1.bin"
$BIN -q -x 1 -s 1 -d "$WORK/fp1" -o f.bin "$BASE/file.bin"
if [ -f "$WORK/fp1/f.2.bin" ]; then ok "B-24: the third download counts up to f.2.bin"; else bad "B-24: no f.2.bin after the third download"; fi

# --allow-overwrite replaces in place, with no rename left behind.
mkdir -p "$WORK/fp2"
$BIN -q -x 1 -s 1 -d "$WORK/fp2" -o f.bin "$BASE/file.bin"
printf 'a local edit that only --allow-overwrite may destroy\n' > "$WORK/fp2/f.bin"
$BIN -q -x 1 -s 1 -d "$WORK/fp2" -o f.bin --allow-overwrite=true "$BASE/file.bin"
expect_code "B-24: --allow-overwrite=true exits 0" 0 $?
cmp_hash "B-24: --allow-overwrite replaced the file in place" "$WORK/fp2/f.bin"
if [ -f "$WORK/fp2/f.1.bin" ]; then bad "B-24: --allow-overwrite still renamed"; else ok "B-24: --allow-overwrite left no renamed copy"; fi
# Both knobs off: refuse (aria2's "file already existed"), never overwrite silently.
$BIN -q -x 1 -s 1 -d "$WORK/fp2" -o f.bin --allow-overwrite=false --auto-file-renaming=false "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-24: overwrite off + renaming off refuses (exit 13)" 13 $?

# --checksum must hash the file the rename produced, not the name the URL implies.
mkdir -p "$WORK/fp3"
$BIN -q -x 1 -s 1 -d "$WORK/fp3" -o f.bin "$BASE/file.bin"
$BIN -q -x 1 -s 1 -d "$WORK/fp3" -o f.bin --checksum=sha-256="$REF256" "$BASE/file.bin"
expect_code "B-24: a renamed copy is verified, not reported missing (exit 0)" 0 $?
cmp_hash "B-24: the verified renamed copy is byte-exact" "$WORK/fp3/f.1.bin"

# --conditional-get: the server answers 304 when the local file is not older, and nothing is
# transferred or touched.
mkdir -p "$WORK/fp4"
$BIN -q -d "$WORK/fp4" -o c.bin "$BASE/conditional.bin"
expect_code "B-24: conditional-get seed download" 0 $?
CG_MTIME=$(mtime_of "$WORK/fp4/c.bin")
CG_HASH=$(shasum -a 256 "$WORK/fp4/c.bin" | cut -d' ' -f1)
stats_reset /conditional.bin
CG_MARK=$(wc -l < "$WORK/hdr.log")
$BIN -q -d "$WORK/fp4" -o c.bin --conditional-get "$BASE/conditional.bin"
expect_code "B-24: a 304 is a success" 0 $?
tail -n +$((CG_MARK + 1)) "$WORK/hdr.log" > "$WORK/fp-ims.log"
if grep -q '^If-Modified-Since: .*GMT$' "$WORK/fp-ims.log"; then
  ok "B-24: If-Modified-Since is sent from the local file"
else
  bad "B-24: no If-Modified-Since on the conditional request"
fi
if [ "$(stats_field /conditional.bin bytes)" = "0" ]; then ok "B-24: a 304 transfers no body"; else bad "B-24: a 304 still transferred $(stats_field /conditional.bin bytes) bytes"; fi
if [ "$(mtime_of "$WORK/fp4/c.bin")" = "$CG_MTIME" ] && [ "$(shasum -a 256 "$WORK/fp4/c.bin" | cut -d' ' -f1)" = "$CG_HASH" ]; then
  ok "B-24: a 304 leaves the file untouched"
else
  bad "B-24: a 304 rewrote the file"
fi
if [ -f "$WORK/fp4/c.1.bin" ]; then bad "B-24: a 304 produced a renamed copy"; else ok "B-24: a 304 produces no second file"; fi
# A stale local copy (older than Last-Modified) is refreshed in place: --conditional-get is
# about keeping the name, not about inventing c.1.bin.
printf 'stale content\n' > "$WORK/fp4/c.bin"
touch -t 202001010000 "$WORK/fp4/c.bin"
$BIN -q -d "$WORK/fp4" -o c.bin --conditional-get "$BASE/conditional.bin"
expect_code "B-24: a stale copy is re-fetched" 0 $?
cmp_hash "B-24: the stale copy was replaced in place" "$WORK/fp4/c.bin"
if [ -f "$WORK/fp4/c.1.bin" ]; then bad "B-24: refreshing a stale copy renamed it"; else ok "B-24: refreshing a stale copy kept the name"; fi

# --remote-time takes the mtime from Last-Modified ("Wed, 01 Jan 2025 00:00:00 GMT").
mkdir -p "$WORK/fp5" "$WORK/fp6"
$BIN -q -d "$WORK/fp5" -o r.bin --remote-time "$BASE/file.bin"
expect_code "B-24: --remote-time exits 0" 0 $?
if [ "$(mtime_of "$WORK/fp5/r.bin")" = "1735689600" ]; then ok "B-24: --remote-time set the mtime to Last-Modified"; else bad "B-24: mtime is $(mtime_of "$WORK/fp5/r.bin"), wanted 1735689600"; fi
$BIN -q -d "$WORK/fp6" -o r.bin "$BASE/file.bin"
if [ "$(mtime_of "$WORK/fp6/r.bin")" != "1735689600" ]; then ok "B-24: without --remote-time the mtime stays local"; else bad "B-24: the mtime was set without --remote-time"; fi

# A UTF-8 Content-Disposition name is written as UTF-8; the default stays ISO-8859-1, which is
# the difference the flag is named after.
mkdir -p "$WORK/fp7" "$WORK/fp8"
$BIN -q -d "$WORK/fp7" --content-disposition-default-utf8 "$BASE/cd/utf8"
expect_code "B-24: Content-Disposition download exits 0" 0 $?
if [ -f "$WORK/fp7/café.bin" ]; then ok "B-24: a UTF-8 Content-Disposition name is written correctly"; else bad "B-24: expected $WORK/fp7/café.bin, found $(ls "$WORK/fp7")"; fi
cmp_hash "B-24: the UTF-8-named file is byte-exact" "$WORK/fp7/café.bin"
$BIN -q -d "$WORK/fp8" "$BASE/cd/utf8"
if [ -f "$WORK/fp8/cafÃ©.bin" ]; then ok "B-24: without the flag the same bytes decode as ISO-8859-1"; else bad "B-24: ISO-8859-1 naming changed ($(ls "$WORK/fp8"))"; fi

# A .part with its control file is resumed, never renamed: resuming into a different file
# would throw the downloaded bytes away.
mkdir -p "$WORK/fp9"
$BIN -q -x 2 -s 2 -d "$WORK/fp9" -o f.bin "$BASE/file.bin?delay=0.2" &
FPPID=$!
sleep 1.2
kill -9 "$FPPID" 2>/dev/null
wait "$FPPID" 2>/dev/null
if [ -f "$WORK/fp9/f.bin.part" ] && [ -f "$WORK/fp9/f.bin.baria2" ]; then
  $BIN -q -c -x 2 -s 2 -d "$WORK/fp9" -o f.bin "$BASE/file.bin?delay=0.2"
  expect_code "B-24: a .part/control pair still resumes" 0 $?
  cmp_hash "B-24: the resumed file is byte-exact" "$WORK/fp9/f.bin"
  if [ -f "$WORK/fp9/f.1.bin" ]; then bad "B-24: resume renamed the target"; else ok "B-24: resume kept the target name"; fi
else
  bad "B-24: no resume state produced by interruption"
fi

# The same policy is reachable from ~/.baria2.toml, and a bad boolean is a usage error.
mkdir -p "$WORK/fpcfg/home" "$WORK/fpcfg/out" "$WORK/fpbad/home" "$WORK/fpbad2/home"
printf 'dir = "%s"\nallow-overwrite = true\n' "$WORK/fpcfg/out" > "$WORK/fpcfg/home/.baria2.toml"
$BIN -q -x 1 -s 1 -d "$WORK/fpcfg/out" -o f.bin "$BASE/file.bin"
printf 'local edit\n' > "$WORK/fpcfg/out/f.bin"
HOME="$WORK/fpcfg/home" $BIN -q -x 1 -s 1 -o f.bin "$BASE/file.bin"
expect_code "B-24: config allow-overwrite = true exits 0" 0 $?
cmp_hash "B-24: config allow-overwrite replaced the file" "$WORK/fpcfg/out/f.bin"
if [ -f "$WORK/fpcfg/out/f.1.bin" ]; then bad "B-24: config allow-overwrite still renamed"; else ok "B-24: config allow-overwrite left no renamed copy"; fi
printf 'conditional-get = maybe\n' > "$WORK/fpbad/home/.baria2.toml"
HOME="$WORK/fpbad/home" $BIN -q "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-24: config conditional-get = maybe is rejected" 2 $?

$BIN --allow-overwrite=yes "$BASE/file.bin" >/dev/null 2>&1; expect_code "B-24: --allow-overwrite=yes is a usage error" 2 $?
$BIN --auto-file-renaming=nope "$BASE/file.bin" >/dev/null 2>&1; expect_code "B-24: --auto-file-renaming=nope is a usage error" 2 $?
$BIN --remote-time=maybe "$BASE/file.bin" >/dev/null 2>&1; expect_code "B-24: --remote-time=maybe is a usage error" 2 $?
$BIN --conditional-get=maybe "$BASE/file.bin" >/dev/null 2>&1; expect_code "B-24: --conditional-get=maybe is a usage error" 2 $?
$BIN --content-disposition-default-utf8=maybe "$BASE/file.bin" >/dev/null 2>&1; expect_code "B-24: --content-disposition-default-utf8=maybe is a usage error" 2 $?

say "== machine-readable output (B-25) =="
# The log is the durable trace a cron job or supervisor reads: the human lines of the run, a
# final JSON record with the real byte counts, and periodic records when the interval is set.
# A record is one line of JSON, so `tail -1` is always parseable.
json_count() { python3 -c 'import sys; print(sum(1 for l in open(sys.argv[1]) if l.startswith("{")))' "$1"; }
json_final_ok() { # log-file body-size
  python3 - "$1" "$2" <<'PY'
import json, sys
lines = [l for l in open(sys.argv[1], encoding="utf-8") if l.startswith("{")]
if not lines:
    sys.exit("no JSON record in the log")
rec = json.loads(lines[-1])
size = int(sys.argv[2])
want = {"status": "complete", "bytes": size, "total": size, "speed": 0, "connections": 0, "percent": 100}
for key, value in want.items():
    if rec.get(key) != value:
        sys.exit(f"{key}={rec.get(key)!r}, wanted {value!r}: {rec}")
if "error" in rec:
    sys.exit(f"a complete record must not carry an error code: {rec}")
PY
}
json_all_parse() { # log-file
  python3 -c 'import json, sys
for line in open(sys.argv[1], encoding="utf-8"):
    if line.startswith("{"):
        json.loads(line)' "$1"
}

mkdir -p "$WORK/b25a"
$BIN -x 1 -s 1 -d "$WORK/b25a" -o f.bin --log="$WORK/b25a/run.log" "$BASE/file.bin"
expect_code "B-25: a logged download exits 0" 0 $?
if [ -s "$WORK/b25a/run.log" ]; then ok "B-25: --log wrote the file"; else bad "B-25: --log wrote nothing"; fi
if json_final_ok "$WORK/b25a/run.log" "$BODY_SIZE"; then
  ok "B-25: the log ends with a complete JSON record of $BODY_SIZE bytes"
else
  bad "B-25: the final record is wrong ($(tail -n 1 "$WORK/b25a/run.log"))"
fi
if [ "$(json_count "$WORK/b25a/run.log")" = "1" ]; then
  ok "B-25: --summary-interval is off by default (final record only)"
else
  bad "B-25: $(json_count "$WORK/b25a/run.log") JSON records with no --summary-interval"
fi
if grep -q "^baria2: saved " "$WORK/b25a/run.log"; then
  ok "B-25: the run's human messages are in the log too"
else
  bad "B-25: the human messages are missing from the log"
fi

# --summary-interval=0 disables the periodic record: the final one is still there.
mkdir -p "$WORK/b25z"
$BIN -q -x 1 -s 1 -d "$WORK/b25z" -o f.bin --log="$WORK/b25z/run.log" --summary-interval=0 "$BASE/file.bin"
expect_code "B-25: --summary-interval=0 exits 0" 0 $?
if [ "$(json_count "$WORK/b25z/run.log")" = "1" ] && json_final_ok "$WORK/b25z/run.log" "$BODY_SIZE"; then
  ok "B-25: --summary-interval=0 emitted no periodic summary"
else
  bad "B-25: --summary-interval=0 wrote $(json_count "$WORK/b25z/run.log") JSON records"
fi

# A slowed download crosses the one-second cadence, so active records must appear.
mkdir -p "$WORK/b25b"
$BIN -q -x 1 -s 1 -d "$WORK/b25b" -o f.bin --log="$WORK/b25b/run.log" --summary-interval=1 "$BASE/file.bin?delay=0.05"
expect_code "B-25: --summary-interval=1 on a slowed download exits 0" 0 $?
ACT=$(python3 -c 'import sys; print(sum(1 for l in open(sys.argv[1]) if "\"status\":\"active\"" in l))' "$WORK/b25b/run.log")
if [ "${ACT:-0}" -ge 1 ]; then
  ok "B-25: --summary-interval=1 emitted $ACT active record(s)"
else
  bad "B-25: --summary-interval=1 emitted no active record"
fi
if json_all_parse "$WORK/b25b/run.log" && json_final_ok "$WORK/b25b/run.log" "$BODY_SIZE"; then
  ok "B-25: every periodic record parses and the run still ends complete"
else
  bad "B-25: a periodic record does not parse ($(tail -n 2 "$WORK/b25b/run.log" | tr '\n' ' '))"
fi

# Values that cannot mean anything are a usage error, and a log that cannot be written is the
# write/disk code (9) before any transfer starts.
$BIN --summary-interval=abc "$BASE/file.bin" >/dev/null 2>&1; expect_code "B-25: --summary-interval=abc is a usage error" 2 $?
$BIN --summary-interval=-1 "$BASE/file.bin" >/dev/null 2>&1; expect_code "B-25: --summary-interval=-1 is a usage error" 2 $?
$BIN --log= "$BASE/file.bin" >/dev/null 2>&1; expect_code "B-25: an empty --log is a usage error" 2 $?
mkdir -p "$WORK/b25c"
$BIN -q -d "$WORK/b25c" -o f.bin --log="$WORK/b25c/missing/dir/run.log" "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-25: --log into a missing directory exits 9" 9 $?
$BIN -q -d "$WORK/b25c" -o f.bin --log="$WORK/b25c" "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-25: --log pointing at a directory exits 9" 9 $?
if [ -f "$WORK/b25c/f.bin" ]; then bad "B-25: a refused --log still transferred"; else ok "B-25: a refused --log starts no transfer"; fi

# The same two settings come from ~/.baria2.toml, like the other knobs.
mkdir -p "$WORK/b25cfg/home" "$WORK/b25cfg/out"
printf 'log = "%s"\nsummary-interval = 0\n' "$WORK/b25cfg/run.log" > "$WORK/b25cfg/home/.baria2.toml"
HOME="$WORK/b25cfg/home" $BIN -q -x 1 -s 1 -d "$WORK/b25cfg/out" -o f.bin "$BASE/file.bin"
expect_code "B-25: config log/summary-interval keys exit 0" 0 $?
if [ -s "$WORK/b25cfg/run.log" ] && json_final_ok "$WORK/b25cfg/run.log" "$BODY_SIZE"; then
  ok "B-25: the config log key wrote a complete record"
else
  bad "B-25: the config log key wrote no usable log"
fi

# The record shape itself is a pure function, so it is checked without a transfer.
if [ -x "$BLOOD_BIN" ]; then
  for b25_case in "a complete record carries the byte counts and no error" "an error record appends the exit code" "percent is floor, capped, and unknown length is zero" "the human summary line mirrors the json numbers" "records append to the log and never rewrite it"; do
    if "$BLOOD_BIN" test "baria2.runlog.${b25_case}" --engine native > "$WORK/b25-unit.log" 2>&1; then
      ok "B-25: ${b25_case}"
    else
      bad "B-25: ${b25_case}"
      tail -n 4 "$WORK/b25-unit.log" | sed 's/^/       /'
    fi
  done
else
  say "  skip B-25 runlog unit tests: no blood toolchain at $BLOOD_BIN"
fi

say "== verify-only mode (B-27) =="
# `--check-integrity` / `--hash-check-only` are the whole job: hash what is already on disk,
# report, and exit. A scheduled sweep must cost no bandwidth, so no request may be made, no
# tracker announced, no peer dialled and no seeder started.
VF="$WORK/b27"; mkdir -p "$VF"
cp "$WORK/a/f.bin" "$VF/file.bin"
req_count() { grep -c '^GET ' "$WORK/hdr.log" 2>/dev/null || true; }

VF_BEFORE=$(req_count)
$BIN --check-integrity=true --checksum=sha-256="$REF" -d "$VF" "$BASE/file.bin" >"$VF/good.log" 2>&1
expect_code "B-27: a good file verifies against --checksum (0)" 0 $?
if grep -q "sha-256 matches ${VF}/file.bin" "$VF/good.log"; then
  ok "B-27: the match names the algorithm and the file"
else
  bad "B-27: the match was not reported ($(cat "$VF/good.log" | tr '\n' ' '))"
fi
if [ "$(req_count)" = "$VF_BEFORE" ]; then
  ok "B-27: verifying a URL target made no HTTP request"
else
  bad "B-27: verify-only fetched the URL ($(( $(req_count) - VF_BEFORE )) request(s))"
fi

# A local path is checked where it is, and a corrupted copy is a mismatch (32), not a removal:
# the sweep runs over the only copy of the bytes.
cp "$WORK/a/f.bin" "$VF/local.bin"
$BIN -q --check-integrity=true --checksum=sha-256="$REF" "$VF/local.bin" >"$VF/local.log" 2>&1
expect_code "B-27: a local path verifies (0)" 0 $?
cp "$WORK/a/f.bin" "$VF/bad.bin"
python3 - "$VF/bad.bin" <<'PY'
import sys
p = sys.argv[1]
d = bytearray(open(p, "rb").read())
d[len(d) // 2] ^= 0xFF
open(p, "wb").write(d)
PY
$BIN -q --check-integrity=true --checksum=sha-256="$REF" "$VF/bad.bin" >"$VF/bad.log" 2>&1
expect_code "B-27: a corrupted file is a checksum mismatch (32)" 32 $?
if grep -q "checksum mismatch on ${VF}/bad.bin" "$VF/bad.log" && [ -f "$VF/bad.bin" ]; then
  ok "B-27: the mismatch names the file and leaves it in place"
else
  bad "B-27: the corrupted file was not reported/kept ($(cat "$VF/bad.log" | tr '\n' ' '))"
fi

# The expected size comes from the resume sidecar when one is there: a truncated file is a
# validation failure (18) before any hashing, and a matching size alone still counts.
cp "$WORK/a/f.bin" "$VF/sized.bin"
printf 'baria2 1\ntotal %s\netag -\nmtime -\nsegments 0\n' "$((BODY_SIZE + 1))" > "$VF/sized.bin.baria2"
$BIN -q --check-integrity=true --checksum=sha-256="$REF" "$VF/sized.bin" >"$VF/size.log" 2>&1
expect_code "B-27: a size that disagrees with the sidecar is exit 18" 18 $?
if grep -q "size mismatch on ${VF}/sized.bin" "$VF/size.log"; then
  ok "B-27: the size mismatch names the file and both sizes"
else
  bad "B-27: size mismatch not reported ($(cat "$VF/size.log" | tr '\n' ' '))"
fi
printf 'baria2 1\ntotal %s\netag -\nmtime -\nsegments 0\n' "$BODY_SIZE" > "$VF/sized.bin.baria2"
$BIN -q --check-integrity=true -d "$VF" "$VF/sized.bin" >"$VF/sizeok.log" 2>&1
expect_code "B-27: a matching sidecar size with no digest verifies (0)" 0 $?

# An unreadable target is the write/disk code, and a path that is not there is not a mismatch.
$BIN -q --check-integrity=true --checksum=sha-256="$REF" "$VF/not-there.bin" >"$VF/none.log" 2>&1
expect_code "B-27: an unreadable path exits 9" 9 $?
if grep -q "cannot read ${VF}/not-there.bin" "$VF/none.log"; then
  ok "B-27: the unreadable path is named"
else
  bad "B-27: the unreadable path was not reported"
fi

# Values that cannot mean anything are usage errors, exactly like the other switches.
$BIN --check-integrity=maybe "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-27: --check-integrity=maybe is a usage error" 2 $?
$BIN --hash-check-only=yes "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-27: --hash-check-only=yes is a usage error" 2 $?
$BIN --check-integrity= "$BASE/file.bin" >/dev/null 2>&1
expect_code "B-27: an empty --check-integrity is a usage error" 2 $?

# The flags off are the old behaviour: the download still happens.
for off_flag in --check-integrity=false --hash-check-only=false; do
  "$BIN" -q -x 1 -s 1 -d "$VF/off" -o f.bin "$off_flag" "$BASE/file.bin"
  expect_code "B-27: ${off_flag} still downloads (0)" 0 $?
  cmp_hash "B-27: ${off_flag} downloaded the right bytes" "$VF/off/f.bin"
done

# A torrent: verify the piece hashes in a completed payload directory, with the tracker port
# watched by a counter so "transfers nothing" is measured rather than assumed.
VF_TP=$(free_port); VF_PP=$(free_port)
start_seed "$VF/pay.bin" "$VF/pay.torrent" --size 262144 --piece 32768 --tracker-port "$VF_TP" --peer-port "$VF_PP"
VF_HASH=$(grep -o 'btih:[0-9a-f]*' "$WORK/seed.log" | head -1 | cut -d: -f2)
stop_seed

net_counter_start() { # port count-file
  python3 - "$1" "$2" <<'PY' &
import socket, sys
port, path = int(sys.argv[1]), sys.argv[2]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port))
s.listen(16)
open(path, "w").write("0\n")
n = 0
while True:
    try:
        c, _ = s.accept()
    except OSError:
        break
    n += 1
    open(path, "w").write("%d\n" % n)
    c.close()
PY
}
net_counter_start "$VF_TP" "$VF/accepted"
VF_COUNTER=$!
for _ in $(seq 1 50); do [ -s "$VF/accepted" ] && break; sleep 0.1; done
# Prove the observer sees connections before trusting a zero.
python3 -c 'import socket,sys; socket.create_connection(("127.0.0.1", int(sys.argv[1])), 1).close()' "$VF_TP"
sleep 0.3
VF_SELF=$(tr -d '\n' < "$VF/accepted")

mkdir -p "$VF/tout"
cp "$VF/pay.bin" "$VF/tout/pay.bin"
$BIN --check-integrity -d "$VF/tout" "$VF/pay.torrent" >"$VF/tgood.log" 2>&1
expect_code "B-27: a good torrent verifies (0)" 0 $?
if grep -q "all 8 pieces verified" "$VF/tgood.log"; then
  ok "B-27: every piece is counted in the report"
else
  bad "B-27: the piece count is missing ($(cat "$VF/tgood.log" | tr '\n' ' '))"
fi

python3 - "$VF/tout/pay.bin" <<'PY'
import sys
p = sys.argv[1]
d = bytearray(open(p, "rb").read())
d[3 * 32768 + 5] ^= 0xFF   # inside piece 3
open(p, "wb").write(d)
PY
$BIN --hash-check-only=true -d "$VF/tout" "$VF/pay.torrent" >"$VF/tbad.log" 2>&1
expect_code "B-27: a torrent with one bad piece is incomplete (7)" 7 $?
if grep -q "1 corrupted piece(s): 3" "$VF/tbad.log"; then
  ok "B-27: the bad piece index is reported"
else
  bad "B-27: the bad piece was not named ($(cat "$VF/tbad.log" | tr '\n' ' '))"
fi
if grep -q "nothing downloaded" "$VF/tbad.log"; then
  ok "B-27: the report says the verify-only run downloaded nothing"
else
  bad "B-27: the report does not state that nothing was downloaded"
fi
if [ ! -e "$VF/tout/pay.bin.part" ] && [ ! -e "$VF/tout/pay.bin.baria2" ]; then
  ok "B-27: torrent verification created no .part or sidecar"
else
  bad "B-27: torrent verification started a download"
fi
VNOW=$(tr -d '\n' < "$VF/accepted")
if [ "$VNOW" = "$VF_SELF" ]; then
  ok "B-27: the tracked port saw no connection during either verify run"
else
  bad "B-27: verify-only contacted the tracker ($VF_SELF -> $VNOW connections)"
fi

# A payload directory that is empty is incomplete (7), not a download.
mkdir -p "$VF/nopay"
$BIN -q --check-integrity=true -d "$VF/nopay" "$VF/pay.torrent" >"$VF/tnone.log" 2>&1
expect_code "B-27: a torrent with no payload on disk is incomplete (7)" 7 $?
if grep -q "no payload for pay.bin" "$VF/tnone.log"; then
  ok "B-27: the empty payload directory is reported"
else
  bad "B-27: no payload was not reported"
fi

# A magnet has no piece hashes; B-28's saved <infohash>.torrent is the offline way in, and
# without it the run refuses instead of fetching metadata.
mkdir -p "$VF/mag"
cp "$VF/pay.bin" "$VF/mag/pay.bin"
cp "$VF/pay.torrent" "$VF/mag/${VF_HASH}.torrent"
$BIN -q --check-integrity=true -d "$VF/mag" "magnet:?xt=urn:btih:${VF_HASH}&dn=pay.bin" >"$VF/tmag.log" 2>&1
expect_code "B-27: a magnet verifies from saved metainfo (0)" 0 $?
mkdir -p "$VF/mag2"
cp "$VF/pay.bin" "$VF/mag2/pay.bin"
$BIN -q --check-integrity=true -d "$VF/mag2" "magnet:?xt=urn:btih:${VF_HASH}&dn=pay.bin" >"$VF/tmag2.log" 2>&1
expect_code "B-27: a magnet with no saved metainfo is refused (3)" 3 $?
if grep -q "verify-only does not use the network" "$VF/tmag2.log"; then
  ok "B-27: the refused magnet says why"
else
  bad "B-27: the refused magnet gave no reason"
fi

# The piece index list is a pure function: bounded, so a wrecked torrent cannot flood a log.
if [ -x "$BLOOD_BIN" ]; then
  if "$BLOOD_BIN" test "baria2.torrent_engine.the bad piece list is comma separated and bounded" --engine native > "$VF/unit.log" 2>&1; then
    ok "B-27: the bad piece list is comma separated and bounded"
  else
    bad "B-27: the bad piece list formats wrongly"
    tail -n 4 "$VF/unit.log" | sed 's/^/       /'
  fi
fi

say "== B-35: JSON-RPC subset =="
# A dedicated server on its own ports so the RPC transfer can be slow enough to observe
# `active` and a nonzero downloadSpeed; ?delay= is per-chunk on /file.bin.
RPC_SRV_PORT=$(free_port)
RPC_PORT=$(free_port)
RPC_URL="http://127.0.0.1:$RPC_PORT/jsonrpc"
RPC_DIR="$WORK/rpc"
python3 tests/server.py --port "$RPC_SRV_PORT" --size 4194304 --chunk-delay 0.15 >"$WORK/rpc-srv.log" 2>&1 &
RPC_SRV=$!
for _ in $(seq 1 60); do
  curl -sS -o /dev/null "http://127.0.0.1:$RPC_SRV_PORT/missing" 2>/dev/null && break
  sleep 0.1
done
curl -sS "http://127.0.0.1:$RPC_SRV_PORT/file.bin" -o "$WORK/rpc-ref.bin"
RPC_REF=$(shasum -a 256 "$WORK/rpc-ref.bin" | cut -d' ' -f1)
RPC_TOKEN="b35-secret"
"$BIN" -q --enable-rpc --rpc-listen-port="$RPC_PORT" --rpc-secret="$RPC_TOKEN" -d "$RPC_DIR" >"$WORK/rpc.log" 2>&1 &
RPC_PID=$!
for _ in $(seq 1 100); do
  curl -s -X POST -H 'Content-Type: application/json' \
    --data '{"jsonrpc":"2.0","id":1,"method":"aria2.getVersion","params":["token:'"$RPC_TOKEN"'"]}' \
    "$RPC_URL" >/dev/null 2>&1 && break
  sleep 0.1
done

rpc_call() { curl -s -X POST -H 'Content-Type: application/json' --data "$1" "$RPC_URL"; }

# A version answer is a JSON-RPC 2.0 object with the token accepted.
RPC_VER=$(rpc_call '{"jsonrpc":"2.0","id":1,"method":"aria2.getVersion","params":["token:'"$RPC_TOKEN"'"]}')
if printf '%s' "$RPC_VER" | python3 -c 'import sys,json; d=json.load(sys.stdin); assert d["jsonrpc"]=="2.0" and d["id"]==1 and d["result"]["version"]' 2>/dev/null; then
  ok "B-35: aria2.getVersion answers JSON-RPC 2.0"
else
  bad "B-35: getVersion did not answer JSON-RPC 2.0 ($RPC_VER)"
fi

# aria2's auth convention: the token is the first positional parameter.
RPC_BAD=$(rpc_call '{"jsonrpc":"2.0","id":2,"method":"aria2.getVersion","params":["token:wrong"]}')
if printf '%s' "$RPC_BAD" | python3 -c 'import sys,json; d=json.load(sys.stdin); assert d["id"]==2 and d["error"]["code"]==1' 2>/dev/null; then
  ok "B-35: a wrong rpc-secret is rejected (JSON-RPC error 1)"
else
  bad "B-35: a wrong rpc-secret was accepted ($RPC_BAD)"
fi
RPC_NONE=$(rpc_call '{"jsonrpc":"2.0","id":3,"method":"aria2.getVersion"}')
if printf '%s' "$RPC_NONE" | python3 -c 'import sys,json; d=json.load(sys.stdin); assert "error" in d and "result" not in d' 2>/dev/null; then
  ok "B-35: a missing token is rejected too"
else
  bad "B-35: a request without a token was accepted ($RPC_NONE)"
fi

# addUri returns a 16-hex gid, exactly the shape aria2 clients expect.
RPC_ADD=$(rpc_call '{"jsonrpc":"2.0","id":4,"method":"aria2.addUri","params":["token:'"$RPC_TOKEN"'",["http://127.0.0.1:'"$RPC_SRV_PORT"'/file.bin?delay=0.15"]]}')
RPC_GID=$(printf '%s' "$RPC_ADD" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("result",""))' 2>/dev/null)
if printf '%s' "$RPC_GID" | grep -Eq '^[0-9a-f]{16}$'; then
  ok "B-35: addUri returns a 16-hex gid ($RPC_GID)"
else
  bad "B-35: addUri did not return a gid ($RPC_ADD)"
fi

# While it runs: tellStatus says active with bytes moving, and getGlobalStat counts it.
RPC_SAW_ACTIVE=0
RPC_SAW_SPEED=0
for _ in $(seq 1 60); do
  RPC_ST=$(rpc_call '{"jsonrpc":"2.0","id":5,"method":"aria2.tellStatus","params":["token:'"$RPC_TOKEN"'","'"$RPC_GID"'"]}')
  RPC_OUT=$(printf '%s' "$RPC_ST" | python3 -c 'import sys,json; r=json.load(sys.stdin)["result"]; print(r["status"], r["completedLength"], r["downloadSpeed"], r["totalLength"], r["connections"])' 2>/dev/null)
  set -- $RPC_OUT
  [ "${1:-}" = "active" ] && RPC_SAW_ACTIVE=1
  [ "${3:-0}" -gt 0 ] 2>/dev/null && RPC_SAW_SPEED=1
  case "${1:-}" in complete|error|removed) break ;; esac
  sleep 0.1
done
if [ "$RPC_SAW_ACTIVE" = 1 ]; then
  ok "B-35: tellStatus reports active while the bytes are moving"
else
  bad "B-35: tellStatus never reported active ($RPC_ST)"
fi
if [ "$RPC_SAW_SPEED" = 1 ]; then
  ok "B-35: tellStatus reports a nonzero downloadSpeed"
else
  bad "B-35: tellStatus reported no download speed ($RPC_ST)"
fi

# getGlobalStat during a transfer. Start a second one so this is not a race with completion.
RPC_ADD2=$(rpc_call '{"jsonrpc":"2.0","id":6,"method":"aria2.addUri","params":["token:'"$RPC_TOKEN"'",["http://127.0.0.1:'"$RPC_SRV_PORT"'/file.bin?delay=0.15"]]}')
RPC_GID2=$(printf '%s' "$RPC_ADD2" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("result",""))' 2>/dev/null)
RPC_ACTIVE_STAT=0
for _ in $(seq 1 40); do
  RPC_STAT=$(rpc_call '{"jsonrpc":"2.0","id":7,"method":"aria2.getGlobalStat","params":["token:'"$RPC_TOKEN"'"]}')
  RPC_N=$(printf '%s' "$RPC_STAT" | python3 -c 'import sys,json; r=json.load(sys.stdin)["result"]; print(r["numActive"])' 2>/dev/null)
  if [ "${RPC_N:-0}" -ge 1 ] 2>/dev/null; then RPC_ACTIVE_STAT=1; break; fi
  sleep 0.1
done
if [ "$RPC_ACTIVE_STAT" = 1 ]; then
  ok "B-35: getGlobalStat reports numActive>=1 during a transfer"
else
  bad "B-35: getGlobalStat never saw the active download ($RPC_STAT)"
fi

# Poll to completion and assert byte-exactness (query string must not leak into the file name).
RPC_FINAL=""
for _ in $(seq 1 120); do
  RPC_ST=$(rpc_call '{"jsonrpc":"2.0","id":8,"method":"aria2.tellStatus","params":["token:'"$RPC_TOKEN"'","'"$RPC_GID"'"]}')
  RPC_FINAL=$(printf '%s' "$RPC_ST" | python3 -c 'import sys,json; print(json.load(sys.stdin)["result"]["status"])' 2>/dev/null)
  [ "$RPC_FINAL" = "complete" ] && break
  sleep 0.1
done
if [ "$RPC_FINAL" = "complete" ]; then
  ok "B-35: tellStatus reaches complete"
else
  bad "B-35: the RPC download never completed ($RPC_ST)"
fi
if [ -f "$RPC_DIR/file.bin" ] && [ "$(shasum -a 256 "$RPC_DIR/file.bin" | cut -d' ' -f1)" = "$RPC_REF" ]; then
  ok "B-35: the RPC download is byte-exact"
else
  bad "B-35: the RPC download bytes differ"
fi

# An unknown method is a JSON-RPC error, not a silent success.
RPC_UNKNOWN=$(rpc_call '{"jsonrpc":"2.0","id":9,"method":"aria2.notAMethod","params":["token:'"$RPC_TOKEN"'"]}')
if printf '%s' "$RPC_UNKNOWN" | python3 -c 'import sys,json; d=json.load(sys.stdin); assert d["id"]==9 and d["error"]["code"]==-32601' 2>/dev/null; then
  ok "B-35: an unknown method returns JSON-RPC error -32601"
else
  bad "B-35: an unknown method did not return a JSON-RPC error ($RPC_UNKNOWN)"
fi

# remove/forceRemove cancels: the status turns removed and no complete file appears.
RPC_ADD3=$(rpc_call '{"jsonrpc":"2.0","id":10,"method":"aria2.addUri","params":["token:'"$RPC_TOKEN"'",["http://127.0.0.1:'"$RPC_SRV_PORT"'/file.bin?delay=0.15"]]}')
RPC_GID3=$(printf '%s' "$RPC_ADD3" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("result",""))' 2>/dev/null)
sleep 0.3
RPC_RM=$(rpc_call '{"jsonrpc":"2.0","id":11,"method":"aria2.forceRemove","params":["token:'"$RPC_TOKEN"'","'"$RPC_GID3"'"]}')
sleep 0.3
RPC_ST3=$(rpc_call '{"jsonrpc":"2.0","id":12,"method":"aria2.tellStatus","params":["token:'"$RPC_TOKEN"'","'"$RPC_GID3"'"]}')
if printf '%s' "$RPC_RM" | grep -qF "$RPC_GID3" && printf '%s' "$RPC_ST3" | grep -q '"removed"'; then
  ok "B-35: forceRemove cancels the download (status removed)"
else
  bad "B-35: forceRemove did not mark the download removed ($RPC_RM / $RPC_ST3)"
fi

# With --enable-rpc absent, --rpc-listen-port binds nothing: the old CLI behaviour is intact.
kill "$RPC_PID" 2>/dev/null
RPC_PID=""
OFF_PORT=$(free_port)
OFF_DIR="$WORK/rpc-off"
"$BIN" -q -x 2 -s 2 --rpc-listen-port="$OFF_PORT" -d "$OFF_DIR" \
  "http://127.0.0.1:$RPC_SRV_PORT/file.bin?delay=0.05" >"$WORK/rpc-off.log" 2>&1 &
B35_OFF_PID=$!
sleep 0.6
if curl -s --max-time 1 -o /dev/null "http://127.0.0.1:$OFF_PORT/jsonrpc"; then
  bad "B-35: --rpc-listen-port bound a listener without --enable-rpc"
else
  ok "B-35: RPC is off by default (--rpc-listen-port alone starts no listener)"
fi
wait "$B35_OFF_PID" 2>/dev/null
expect_code "B-35: a normal download still works next to the RPC flags" 0 $?
B35_OFF_PID=""
if [ -f "$OFF_DIR/file.bin" ] && [ "$(shasum -a 256 "$OFF_DIR/file.bin" | cut -d' ' -f1)" = "$RPC_REF" ]; then
  ok "B-35: that plain download is byte-exact"
else
  bad "B-35: the plain download with RPC flags lost its bytes"
fi

say "== IPv6 (B-32) =="
# A second server bound to ::1 only, so a v4/v6 mix-up cannot pass by accident.
V6_PORT=$(free_port6)
V6_WORK="$WORK/v6"
python3 tests/server.py --port "$V6_PORT" --host ::1 --size "$BODY_SIZE" >"$WORK/v6-server.log" 2>&1 &
V6_SRV=$!
for _ in $(seq 1 60); do
  curl -sS -o /dev/null "http://[::1]:$V6_PORT/missing" 2>/dev/null && break
  sleep 0.1
done
V6BASE="http://[::1]:$V6_PORT"

"$BIN" -q -x 1 -s 1 -d "$V6_WORK/a" -o f.bin "$V6BASE/file.bin"
expect_code "B-32: IPv6 literal, single connection" 0 $?
cmp_hash "B-32: IPv6 single-connection bytes match curl" "$V6_WORK/a/f.bin"

"$BIN" -q -x 4 -s 4 -d "$V6_WORK/b" -o f.bin "$V6BASE/file.bin"
expect_code "B-32: IPv6 literal, 4 segments" 0 $?
cmp_hash "B-32: IPv6 segmented bytes match curl" "$V6_WORK/b/f.bin"

# The server answers with an absolute `Location: http://[::1]:PORT/file.bin`.
"$BIN" -q -x 2 -s 2 -d "$V6_WORK/c" -o f.bin "$V6BASE/redirect6"
expect_code "B-32: redirect to an absolute IPv6 URL" 0 $?
cmp_hash "B-32: IPv6 redirect bytes match curl" "$V6_WORK/c/f.bin"

# The brackets survive into the request's Host header.
"$BIN" -q -x 1 -s 1 -d "$V6_WORK/d" -o echo.txt "$V6BASE/echo"
expect_code "B-32: IPv6 echo request" 0 $?
if [ -f "$V6_WORK/d/echo.txt" ] && grep -qx "Host: \[::1\]:$V6_PORT" "$V6_WORK/d/echo.txt"; then
  ok "B-32: the Host header keeps the IPv6 brackets"
else
  bad "B-32: the IPv6 Host header lost its brackets ($(grep -i '^host:' "$V6_WORK/d/echo.txt" 2>/dev/null | tr -d '\r'))"
fi

# A broken bracket or a non-address inside the brackets is a bad URL (exit 3), not a
# network failure later on.
"$BIN" -q "http://[::1:$V6_PORT/file.bin" >/dev/null 2>&1
expect_code "B-32: an unclosed IPv6 bracket is exit 3" 3 $?
"$BIN" -q "http://[not-an-address]:$V6_PORT/file.bin" >/dev/null 2>&1
expect_code "B-32: a non-address inside brackets is exit 3" 3 $?

# A name with both record families still connects: `localhost` resolves to ::1 and
# 127.0.0.1 here, and only the IPv4 server is listening on this port. The v6 attempt is
# refused and the A address answers; no Happy Eyeballs, just sequential tries.
"$BIN" -q -x 1 -s 1 -d "$V6_WORK/e" -o f.bin "http://localhost:$PORT/file.bin"
expect_code "B-32: a name with A and AAAA falls back to the family that answers" 0 $?
cmp_hash "B-32: localhost fallback bytes match curl" "$V6_WORK/e/f.bin"

# The same name against the IPv6-only server: the AAAA address is tried and answers.
"$BIN" -q -x 1 -s 1 -d "$V6_WORK/f" -o f.bin "http://localhost:$V6_PORT/file.bin"
expect_code "B-32: a name resolves to AAAA and dials IPv6" 0 $?
cmp_hash "B-32: localhost IPv6 bytes match curl" "$V6_WORK/f/f.bin"

# --disable-ipv6 is a promise: an IPv6 literal URL is refused with the URL exit code (3),
# while IPv4 keeps working, and a name is only dialled through its A record.
"$BIN" -q --disable-ipv6 "$V6BASE/file.bin" >/dev/null 2>&1
expect_code "B-32: --disable-ipv6 refuses an IPv6 literal URL (exit 3)" 3 $?
"$BIN" -q -x 1 -s 1 -d "$V6_WORK/g" -o f.bin --disable-ipv6 "$BASE/file.bin"
expect_code "B-32: --disable-ipv6 keeps IPv4 downloads working" 0 $?
cmp_hash "B-32: --disable-ipv6 IPv4 bytes match curl" "$V6_WORK/g/f.bin"
# The v6-only server is reached via localhost's AAAA; with AAAA skipped the A record is
# refused, so this is a connect failure (6), not a bad URL (3).
"$BIN" -q --disable-ipv6 "http://localhost:$V6_PORT/file.bin" >/dev/null 2>&1
expect_code "B-32: --disable-ipv6 skips AAAA answers" 6 $?
for b32_bad in "--enable-dht6=maybe" "--enable-dht6=" "--disable-ipv6=1" "--disable-ipv6=yes"; do
  "$BIN" -q "$b32_bad" "$BASE/file.bin" >/dev/null 2>&1
  expect_code "B-32: ${b32_bad} is a usage error" 2 $?
done
if $BIN --help 2>&1 | grep -q -- "--enable-dht6" \
   && $BIN --help 2>&1 | grep -q -- "--dht-entry-point6" \
   && $BIN --help 2>&1 | grep -q -- "--disable-ipv6"; then
  ok "B-32: the IPv6 flags are in --help"
else
  bad "B-32: --help does not document the IPv6 flags"
fi

# An IPv6-only DHT: a single node bound to ::1 answers find_node/get_peers, so a v6 socket
# is the only way to reach it. A v4 bootstrap on a dead port makes that unambiguous.
B32_TP=$(free_port); B32_PP=$(free_port); B32_DHT=$(free_port6); B32_LP=$(free_port)
start_seed "$TOR/v6.bin" "$TOR/v6.torrent" --size 131072 --piece 32768 \
  --tracker-port "$B32_TP" --peer-port "$B32_PP"
B32_HASH=$(grep -o 'btih:[0-9a-f]*' "$WORK/seed.log" | head -1 | cut -d: -f2)
B32_SRC=$(shasum -a 256 "$TOR/v6.bin" | cut -d' ' -f1)
mkdir -p "$TOR/v6home/.cache/baria2" "$TOR/v6seed"
cp "$TOR/v6.bin" "$TOR/v6seed/v6.bin"
rm -f "$TOR/v6home/.cache/baria2/dht-nodes6.txt"
python3 tests/dht_chain.py --host ::1 --base-port "$B32_DHT" --depth 1 \
  --info-hash "$B32_HASH" --peer-port "$B32_PP" \
  --log "$WORK/v6chain.log" --ready "$WORK/v6chain.ready" >"$WORK/v6chain.out" 2>&1 &
CHAINJOB=$!
for _ in $(seq 1 50); do [ -f "$WORK/v6chain.ready" ] && break; sleep 0.1; done

HOME="$TOR/v6home" "$BIN" -q -d "$TOR/v6out" --listen-port "$B32_LP" --seed-time 0 \
  --no-default-trackers --dht-bootstrap 127.0.0.1:1 --enable-dht6 \
  --dht-entry-point6 "[::1]:$B32_DHT" \
  "magnet:?xt=urn:btih:${B32_HASH}&dn=v6.bin"
expect_code "B-32: a magnet resolved through an IPv6-only DHT node" 0 $?
if [ "$(shasum -a 256 "$TOR/v6out/v6.bin" 2>/dev/null | cut -d' ' -f1)" = "$B32_SRC" ]; then
  ok "B-32: IPv6 DHT payload is byte-exact"
else
  bad "B-32: IPv6 DHT payload differs"
fi
if grep -q '^node 0 get_peers' "$WORK/v6chain.log" 2>/dev/null; then
  ok "B-32: the lookup asked the IPv6-only node"
else
  bad "B-32: the IPv6-only node was never asked"
fi

# The announcement reaches the same v6 node (its get_peers token is what announce needs),
# and the table it taught us is persisted in the bracketed v6 form on its own file.
HOME="$TOR/v6home" "$BIN" -q -d "$TOR/v6seed" --seed-time 0 \
  --listen-port "$B32_LP" --no-default-trackers --dht-bootstrap 127.0.0.1:1 \
  --enable-dht6 --dht-entry-point6 "[::1]:$B32_DHT" "$TOR/v6.torrent"
expect_code "B-32: seed-only run with an IPv6 DHT announce" 0 $?
if grep -q '^node 0 announce_peer' "$WORK/v6chain.log" 2>/dev/null; then
  ok "B-32: announce_peer reached the IPv6-only node"
else
  bad "B-32: announce_peer never reached the IPv6-only node"
fi
B32_TABLE="$TOR/v6home/.cache/baria2/dht-nodes6.txt"
if [ -s "$B32_TABLE" ] && grep -qE "^[0-9a-f]{40} \[::1\]:${B32_DHT}$" "$B32_TABLE"; then
  ok "B-32: the IPv6 node table persisted with a bracketed literal"
else
  bad "B-32: IPv6 node table missing or malformed"
fi
B32_LOAD=$(HOME="$TOR/v6home" "$BIN" -d "$TOR/v6seed" --seed-time 0 \
  --listen-port "$B32_LP" --no-default-trackers --dht-bootstrap 127.0.0.1:1 \
  --enable-dht6 --dht-entry-point6 "[::1]:$B32_DHT" "$TOR/v6.torrent" 2>&1)
if printf '%s' "$B32_LOAD" | grep -q "DHT node(s) from the saved table"; then
  ok "B-32: the next run loaded the IPv6 table"
else
  bad "B-32: the IPv6 table was not reused"
fi
kill "$CHAINJOB" 2>/dev/null; wait "$CHAINJOB" 2>/dev/null
CHAINJOB=""

# The seeding listener is dual-stack under --enable-dht6, so an announced v6 peer has
# somewhere to connect. Prove it with a plain TCP connect to ::1.
B32_LP3=$(free_port)
HOME="$TOR/v6home" "$BIN" -q -d "$TOR/v6seed" --seed-time 1 --listen-port "$B32_LP3" \
  --no-default-trackers --no-dht-announce --enable-dht6 "$TOR/v6.torrent" >/dev/null 2>&1 &
SEEDJOB=$!
if python3 -c 'import socket,time,sys
for _ in range(80):
    try:
        socket.create_connection(("::1", int(sys.argv[1])), 0.3).close(); sys.exit(0)
    except OSError:
        time.sleep(0.1)
sys.exit(1)' "$B32_LP3"; then
  ok "B-32: the seeder accepts a v6 peer on --listen-port"
else
  bad "B-32: no v6 listener behind --enable-dht6"
fi
kill "$SEEDJOB" 2>/dev/null; wait "$SEEDJOB" 2>/dev/null
SEEDJOB=""
stop_seed

# Unit level: the endpoint grammar, nodes6 records, the saved-line extension and a routing
# table holding both families.
if [ -x "$BLOOD_BIN" ]; then
  for b32_case in "baria2.dht.a bootstrap endpoint splits v4, names and bracketed or bare IPv6" \
                   "baria2.dht.compact nodes6 records decode to IPv6 literals" \
                   "baria2.dht.the saved node line carries both address families" \
                   "baria2.dhttable.mixed address families share a table and closest_in splits them"; do
    if "$BLOOD_BIN" test "$b32_case" --engine native > "$WORK/b32-unit.log" 2>&1; then
      ok "B-32: ${b32_case#baria2.*.}"
    else
      bad "B-32: ${b32_case#baria2.*.}"
      tail -n 4 "$WORK/b32-unit.log" | sed 's/^/       /'
    fi
  done
else
  say "  skip B-32 unit tests: no blood toolchain at $BLOOD_BIN"
fi
say "== per-connection progress and a friendly SIGINT (B-20) =="
# Ctrl-C is a stop, not a crash: the .part and the control file stay behind, the run says how to
# resume it, and the exit code is the project's incomplete one (7) — the same code a cancelled
# RPC job and --lowest-speed-limit use — never the shell's 130.
json_workers() { # log-file min-rows -> "<rows> <bytes>" for the richest workers array
  python3 - "$1" "$2" <<'PY'
import json, sys
path, want = sys.argv[1], int(sys.argv[2])
best = None
for line in open(path, encoding="utf-8"):
    if line.startswith("{"):
        rec = json.loads(line)
        if "workers" in rec:
            best = rec["workers"]
if best is None:
    sys.exit("no record carried a workers array")
if len(best) < want:
    sys.exit(f"{len(best)} worker row(s), wanted {want}: {best}")
for row in best:
    for key in ("id", "bytes", "speed"):
        if not isinstance(row.get(key), int) or isinstance(row.get(key), bool):
            sys.exit(f"{key} is not an integer in {row}")
    if row["bytes"] <= 0:
        sys.exit(f"a worker row reported no bytes: {row}")
print(len(best), sum(row["bytes"] for row in best))
PY
}
json_interrupted() { # log-file -> the last record is an error record with code 7
  python3 - "$1" <<'PY'
import json, sys
lines = [l for l in open(sys.argv[1], encoding="utf-8") if l.startswith("{")]
if not lines:
    sys.exit("no JSON record")
rec = json.loads(lines[-1])
if rec.get("status") != "error" or rec.get("error") != 7:
    sys.exit(f"not an interrupted record: {rec}")
PY
}

B20="$WORK/b20"
mkdir -p "$B20"
"$BIN" -x 4 -s 4 -d "$B20" -o f.bin --log="$B20/run.log" \
  "$BASE/file.bin?delay=0.2" >"$B20/out" 2>"$B20/err" &
B20_PID=$!
sleep 2
kill -INT "$B20_PID" 2>/dev/null
wait "$B20_PID" 2>/dev/null
expect_code "B-20: one SIGINT exits with the incomplete code" 7 $?
if [ -f "$B20/f.bin.part" ] && [ -f "$B20/f.bin.baria2" ]; then
  ok "B-20: the .part and control file are left behind"
else
  bad "B-20: the interrupted run left no resumable state"
fi
if grep -q "rerun with -c to resume" "$B20/err"; then
  ok "B-20: the run says the state is resumable and how to resume it"
else
  bad "B-20: the resume hint is missing ($(tail -n 1 "$B20/err"))"
fi
if [ -s "$B20/run.log" ] && json_interrupted "$B20/run.log"; then
  ok "B-20: --log still ends with an interrupted record carrying code 7"
else
  bad "B-20: the interrupted log's final record is wrong ($(tail -n 1 "$B20/run.log"))"
fi
if B20_ROWS=$(json_workers "$B20/run.log" 2); then
  ok "B-20: the --log record names each connection (${B20_ROWS%% *} rows, ${B20_ROWS#* } bytes)"
else
  bad "B-20: the --log record carried no per-connection rows ($(tail -n 1 "$B20/run.log"))"
fi
if tr '\r' '\n' < "$B20/out" | grep -q '#1='; then
  ok "B-20: the progress line names each connection's rate"
else
  bad "B-20: the progress line showed no per-connection detail"
fi
if tr '\r' '\n' < "$B20/out" | grep -q 'conns='; then
  ok "B-20: the aggregate line is kept next to the detail"
else
  bad "B-20: the aggregate progress line went missing"
fi

stats_reset /file.bin
"$BIN" -q -c -x 4 -s 4 -d "$B20" -o f.bin "$BASE/file.bin?delay=0.2"
expect_code "B-20: -c resumes after the SIGINT" 0 $?
cmp_hash "B-20: the resumed file is byte-exact" "$B20/f.bin"
if [ ! -f "$B20/f.bin.baria2" ]; then ok "B-20: the control file is removed after the resume"; else bad "B-20: the control file survived the resume"; fi

# Uninterrupted runs are untouched: same bytes, same exit code, no leftovers.
B20OK="$WORK/b20ok"
mkdir -p "$B20OK"
"$BIN" -q -x 4 -s 4 -d "$B20OK" -o f.bin --log="$B20OK/run.log" "$BASE/file.bin"
expect_code "B-20: a normal multi-connection download still exits 0" 0 $?
cmp_hash "B-20: a normal multi-connection download is byte-exact" "$B20OK/f.bin"
if [ ! -f "$B20OK/f.bin.baria2" ] && [ ! -f "$B20OK/f.bin.part" ]; then
  ok "B-20: a normal download leaves no resume state"
else
  bad "B-20: a normal download left a .part or control file"
fi
if B20OK_ROWS=$(json_workers "$B20OK/run.log" 2) && [ "${B20OK_ROWS#* }" = "$BODY_SIZE" ]; then
  ok "B-20: the complete record's worker rows add up to $BODY_SIZE bytes"
else
  bad "B-20: the complete record's worker rows do not add up ($B20OK_ROWS)"
fi

# One connection and the aggregate line already says everything: no detail, same record shape.
B20ONE="$WORK/b20one"
mkdir -p "$B20ONE"
"$BIN" -x 1 -s 1 -d "$B20ONE" -o f.bin --log="$B20ONE/run.log" "$BASE/file.bin" >"$B20ONE/out" 2>&1
expect_code "B-20: a single-connection download exits 0" 0 $?
if tr '\r' '\n' < "$B20ONE/out" | grep -q '#0='; then
  bad "B-20: one connection still printed per-connection detail"
else
  ok "B-20: one connection keeps the aggregate line only"
fi
if tail -n 1 "$B20ONE/run.log" | grep -q '"workers"'; then
  bad "B-20: a one-connection record grew a workers array"
else
  ok "B-20: a one-connection record keeps the B-25 shape"
fi

# The second SIGINT is the user insisting: the run must be gone, not finishing a slow transfer.
B20KILL="$WORK/b20kill"
mkdir -p "$B20KILL"
"$BIN" -x 4 -s 4 -d "$B20KILL" -o f.bin "$BASE/file.bin?delay=0.5" >/dev/null 2>&1 &
B20K_PID=$!
sleep 1.5
kill -INT "$B20K_PID" 2>/dev/null
sleep 0.1
kill -INT "$B20K_PID" 2>/dev/null
B20K_ALIVE=1
for _ in $(seq 1 40); do
  if ! kill -0 "$B20K_PID" 2>/dev/null; then B20K_ALIVE=0; break; fi
  sleep 0.1
done
wait "$B20K_PID" 2>/dev/null
B20K_CODE=$?
if [ "$B20K_ALIVE" = 0 ]; then
  ok "B-20: a second SIGINT ends the run at once"
else
  bad "B-20: a second SIGINT left the run alive"
fi
if [ "$B20K_CODE" = 130 ] || [ "$B20K_CODE" = 7 ]; then
  ok "B-20: the second SIGINT leaves with 130 (or 7 if the checkpoint had already finished)"
else
  bad "B-20: the second SIGINT exited $B20K_CODE"
fi

say "== file allocation and digest cache (B-26) =="
# A second server with a 32 MiB body: a sparse file only stays sparse on APFS above roughly
# 20 MiB, so the 5 MiB fixture cannot show `trunc` and `prealloc` apart by block count.
B26_PORT=$(free_port)
python3 tests/server.py --port "$B26_PORT" --size 33554432 >"$WORK/b26-server.log" 2>&1 &
B26_SRV=$!
for _ in $(seq 1 60); do
  curl -sS -o /dev/null "http://127.0.0.1:$B26_PORT/echo" 2>/dev/null && break
  sleep 0.1
done
B26_BASE="http://127.0.0.1:$B26_PORT"
curl -sS "$B26_BASE/file.bin" -o "$WORK/b26-ref.bin"
B26_REF=$(shasum -a 256 "$WORK/b26-ref.bin" | cut -d' ' -f1)
b26_cmp() { # name file
  if [ -f "$2" ] && [ "$(shasum -a 256 "$2" | cut -d' ' -f1)" = "$B26_REF" ]; then
    ok "$1"
  else
    bad "$1 (bytes differ)"
  fi
}
b26_bytes() { stat -c %s "$1" 2>/dev/null || stat -f%z "$1"; }
b26_kb() { python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_blocks * 512 // 1024)' "$1"; }

# The three modes must leave three different file shapes behind an interrupted transfer:
# `none` only what arrived, `trunc` the full logical length with (almost) no blocks, and
# `prealloc` the full length with the blocks actually allocated.
for b26_mode in none trunc prealloc; do
  B26D="$WORK/b26-$b26_mode"
  mkdir -p "$B26D"
  "$BIN" -q -x 2 -s 2 --file-allocation="$b26_mode" -d "$B26D" -o f.bin "$B26_BASE/file.bin?delay=2" >/dev/null 2>&1 &
  B26P=$!
  # The probe sleeps 2 s; the body requests sleep too, so nothing is written before ~4 s.
  sleep 3.4
  kill -9 "$B26P" 2>/dev/null
  wait "$B26P" 2>/dev/null
  if [ ! -f "$B26D/f.bin.part" ]; then
    bad "B-26: --file-allocation=$b26_mode produced no .part"
    continue
  fi
  B26_SIZE=$(b26_bytes "$B26D/f.bin.part")
  B26_KB=$(b26_kb "$B26D/f.bin.part")
  if [ "$b26_mode" = none ]; then
    if [ "$B26_SIZE" -lt 33554432 ]; then
      ok "B-26: none leaves only the bytes that arrived (${B26_SIZE})"
    else
      bad "B-26: none extended the file to ${B26_SIZE}"
    fi
  elif [ "$b26_mode" = trunc ]; then
    if [ "$B26_SIZE" -eq 33554432 ] && [ "$B26_KB" -lt 8192 ]; then
      ok "B-26: trunc is a sparse ${B26_SIZE}-byte file using ${B26_KB} KiB"
    else
      bad "B-26: trunc gave size ${B26_SIZE}, ${B26_KB} KiB (wanted full size, <8 MiB)"
    fi
  else
    if [ "$B26_SIZE" -eq 33554432 ] && [ "$B26_KB" -ge 30000 ]; then
      ok "B-26: prealloc allocated ${B26_KB} KiB for a ${B26_SIZE}-byte file"
    else
      bad "B-26: prealloc gave size ${B26_SIZE}, ${B26_KB} KiB (wanted full size, >=30 MiB)"
    fi
  fi
  # A resume works under every policy: the sidecar, not the file length, says what is good.
  "$BIN" -q -x 2 -s 2 -c --file-allocation="$b26_mode" -d "$B26D" -o f.bin "$B26_BASE/file.bin"
  expect_code "B-26: resume under --file-allocation=$b26_mode" 0 $?
  b26_cmp "B-26: a resumed $b26_mode download is byte-exact" "$B26D/f.bin"
done

# A normal download is byte-exact under each policy, and the cache flag changes no content.
for b26_mode in none trunc prealloc; do
  B26F="$WORK/b26-full-$b26_mode"
  "$BIN" -q -x 2 -s 2 --file-allocation="$b26_mode" --disk-cache=1M -d "$B26F" -o f.bin "$B26_BASE/file.bin"
  expect_code "B-26: a normal download with --file-allocation=$b26_mode --disk-cache=1M" 0 $?
  b26_cmp "B-26: the $b26_mode download is byte-exact" "$B26F/f.bin"
done

# falloc cannot keep its promise in this toolchain, so it is refused instead of silently mapped.
"$BIN" --file-allocation=falloc "$B26_BASE/file.bin" >"$WORK/b26-falloc.log" 2>&1
expect_code "B-26: --file-allocation=falloc is refused" 2 $?
if grep -q "fallocate is not available in this toolchain" "$WORK/b26-falloc.log"; then
  ok "B-26: falloc says fallocate is not available"
else
  bad "B-26: falloc was refused without the reason ($(cat "$WORK/b26-falloc.log" | tr '\n' ' '))"
fi
for b26_bad in sparse none=1 ""; do
  "$BIN" "--file-allocation=$b26_bad" "$B26_BASE/file.bin" >/dev/null 2>&1
  expect_code "B-26: --file-allocation='$b26_bad' is a usage error" 2 $?
done
for b26_bad in bogus 12Q; do
  "$BIN" "--disk-cache=$b26_bad" "$B26_BASE/file.bin" >/dev/null 2>&1
  expect_code "B-26: --disk-cache=$b26_bad is a usage error" 2 $?
done

# Both keys come from ~/.baria2.toml, and a refused value there is still exit 2.
mkdir -p "$WORK/b26cfg/home"
printf 'file-allocation = "trunc"\ndisk-cache = "2M"\n' > "$WORK/b26cfg/home/.baria2.toml"
HOME="$WORK/b26cfg/home" "$BIN" -q -x 2 -s 2 -d "$WORK/b26cfg/out" -o f.bin "$B26_BASE/file.bin"
expect_code "B-26: config file-allocation/disk-cache keys exit 0" 0 $?
b26_cmp "B-26: the config-mode download is byte-exact" "$WORK/b26cfg/out/f.bin"
printf 'file-allocation = "falloc"\n' > "$WORK/b26cfg/home/.baria2.toml"
HOME="$WORK/b26cfg/home" "$BIN" -q "$B26_BASE/file.bin" >/dev/null 2>&1
expect_code "B-26: config file-allocation=falloc is a usage error" 2 $?
printf 'disk-cache = "lots"\n' > "$WORK/b26cfg/home/.baria2.toml"
HOME="$WORK/b26cfg/home" "$BIN" -q "$B26_BASE/file.bin" >/dev/null 2>&1
expect_code "B-26: config disk-cache=lots is a usage error" 2 $?

# The digest cache is a pure data structure: bounds, eviction and hit/miss counters are proven
# without a transfer.
if [ -x "$BLOOD_BIN" ]; then
  for b26_case in "a disabled cache neither stores nor counts" "hits and misses follow the stored keys" "the byte cap evicts the oldest entries" "replacement and forget keep the accounting exact" "a key names the file stamp and the range"; do
    if "$BLOOD_BIN" test "baria2.cache.${b26_case}" --engine native > "$WORK/b26-unit.log" 2>&1; then
      ok "B-26: ${b26_case}"
    else
      bad "B-26: ${b26_case}"
      tail -n 4 "$WORK/b26-unit.log" | sed 's/^/       /'
    fi
  done
  if "$BLOOD_BIN" test "baria2.alloc.the allocation grammar names three modes and refuses falloc" --engine native > "$WORK/b26-unit.log" 2>&1; then
    ok "B-26: the allocation grammar names three modes and refuses falloc"
  else
    bad "B-26: the allocation grammar names three modes and refuses falloc"
    tail -n 4 "$WORK/b26-unit.log" | sed 's/^/       /'
  fi
else
  say "  skip B-26 unit tests: no blood toolchain at $BLOOD_BIN"
fi
kill "$B26_SRV" 2>/dev/null
B26_SRV=""

say "== B-37: parameterized URIs =="
B37="$WORK/b37"
mkdir -p "$B37"

# A numeric range is one download per value; the server serves the same body under /seq/.
$BIN -q -Z -d "$B37/num" "$BASE/seq/[1-3].bin"
expect_code "B-37: -Z expands [1-3] into three downloads" 0 $?
cmp_hash "B-37: expanded 1.bin is byte-exact" "$B37/num/1.bin"
cmp_hash "B-37: expanded 2.bin is byte-exact" "$B37/num/2.bin"
cmp_hash "B-37: expanded 3.bin is byte-exact" "$B37/num/3.bin"
if [ "$(ls "$B37/num" | wc -l | tr -d ' ')" = "3" ]; then
  ok "B-37: [1-3] wrote exactly three files"
else
  bad "B-37: [1-3] wrote $(ls "$B37/num" | wc -l | tr -d ' ') files"
fi

# The long form is the same switch; alphabetic ranges are inclusive single letters.
$BIN -q --parameterized-uri=true -d "$B37/alpha" "$BASE/seq/[a-c].bin"
expect_code "B-37: --parameterized-uri=true expands [a-c]" 0 $?
for b37c in a b c; do
  cmp_hash "B-37: expanded ${b37c}.bin is byte-exact" "$B37/alpha/${b37c}.bin"
done

# A set list, then two groups as a cartesian product in left-to-right order.
$BIN -q -Z -d "$B37/set" "$BASE/seq/{x,y}.bin"
expect_code "B-37: {x,y} expands into two downloads" 0 $?
cmp_hash "B-37: set value x.bin is byte-exact" "$B37/set/x.bin"
cmp_hash "B-37: set value y.bin is byte-exact" "$B37/set/y.bin"
$BIN -q -Z -d "$B37/cart" "$BASE/seq/{x,y}{1,2}.bin"
expect_code "B-37: two groups become a cartesian product" 0 $?
if [ "$(ls "$B37/cart" | wc -l | tr -d ' ')" = "4" ]; then
  ok "B-37: the cartesian product wrote four files"
else
  bad "B-37: the cartesian product wrote $(ls "$B37/cart" | wc -l | tr -d ' ') files"
fi
cmp_hash "B-37: first product value x1.bin" "$B37/cart/x1.bin"
cmp_hash "B-37: last product value y2.bin" "$B37/cart/y2.bin"

# Leading zeros in START set the width of every value.
$BIN -q -Z -d "$B37/pad" "$BASE/seq/[001-003].bin"
expect_code "B-37: [001-003] keeps its padding" 0 $?
cmp_hash "B-37: padded 001.bin is byte-exact" "$B37/pad/001.bin"
cmp_hash "B-37: padded 002.bin is byte-exact" "$B37/pad/002.bin"
cmp_hash "B-37: padded 003.bin is byte-exact" "$B37/pad/003.bin"

# Plain and parameterized URLs on one command line keep their order.
$BIN -q -Z -d "$B37/mix" "$BASE/file.bin" "$BASE/seq/[4-5].bin"
expect_code "B-37: plain and parameterized URLs mix" 0 $?
cmp_hash "B-37: the plain URL still downloads" "$B37/mix/file.bin"
cmp_hash "B-37: mixed range wrote 4.bin" "$B37/mix/4.bin"
cmp_hash "B-37: mixed range wrote 5.bin" "$B37/mix/5.bin"

# An -i line is expanded too, and keeps its indented options.
printf '%s\n  dir=%s\n' "$BASE/seq/[7-8].bin" "$B37/input" > "$B37/list.txt"
$BIN -q -Z -i "$B37/list.txt"
expect_code "B-37: -i expands a pattern line" 0 $?
cmp_hash "B-37: -i expansion wrote 7.bin" "$B37/input/7.bin"
cmp_hash "B-37: -i expansion wrote 8.bin" "$B37/input/8.bin"

# Without the flag the brackets stay part of the URI; the fixture answers 404 for /seq/
# names that still contain a pattern delimiter, so this proves no expansion happened.
$BIN -q -d "$B37/lit" "$BASE/seq/[1-3].bin" >/dev/null 2>&1
expect_code "B-37: without -Z the bracketed URI is literal (404)" 3 $?
if [ -e "$B37/lit/[1-3].bin" ]; then
  bad "B-37: the literal URI was expanded without -Z"
else
  ok "B-37: no expanded files were written without -Z"
fi
$BIN -q --parameterized-uri=false -d "$B37/lit2" "$BASE/seq/[1-3].bin" >/dev/null 2>&1
expect_code "B-37: --parameterized-uri=false stays literal" 3 $?

# Malformed patterns are usage errors before any request.
$BIN -q -Z "$BASE/seq/[1-3.bin" >"$B37/bad1.log" 2>&1
expect_code "B-37: an unclosed range is a usage error" 2 $?
if grep -q "invalid parameterized URI" "$B37/bad1.log"; then
  ok "B-37: the unclosed range is named in the error"
else
  bad "B-37: the unclosed range message is unclear ($(cat "$B37/bad1.log" | tr '\n' ' '))"
fi
$BIN -q -Z "$BASE/seq/{a,b.bin" >"$B37/bad2.log" 2>&1
expect_code "B-37: an unclosed set list is a usage error" 2 $?
$BIN -q -Z "$BASE/seq/[3-1].bin" >"$B37/bad3.log" 2>&1
expect_code "B-37: a reversed numeric range is a usage error" 2 $?
$BIN -q -Z "$BASE/seq/[a-1].bin" >/dev/null 2>&1
expect_code "B-37: a mixed numeric/alphabetic range is a usage error" 2 $?

# The config key is the same switch as -Z.
mkdir -p "$B37/home"
printf 'parameterized-uri = true\n' > "$B37/home/.baria2.toml"
HOME="$B37/home" "$BIN" -q -d "$B37/cfg" "$BASE/seq/[8-9].bin"
expect_code "B-37: config parameterized-uri=true expands" 0 $?
cmp_hash "B-37: config expansion wrote 8.bin" "$B37/cfg/8.bin"
cmp_hash "B-37: config expansion wrote 9.bin" "$B37/cfg/9.bin"

say "== B-39: HTTP webseed (BEP 19 url-list) =="
# A torrent whose swarm is empty and whose only source is an HTTP mirror. The fixture counts
# every Range request it serves, so "the payload came from the mirror" and "the piece was not
# fetched twice" are observed instead of assumed.
B39="$WORK/b39"; mkdir -p "$B39"
b39_hash() { shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1; }
b39_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }
b39_start() { # dir port extra...
  local dir="$1" port="$2"
  shift 2
  python3 tests/webseed_server.py --payload "$dir/src.bin" --torrent "$dir/t.torrent" \
    --port "$port" --request-log "$dir/req.log" "$@" >"$dir/fix.log" 2>&1 &
  B39_FIX=$!
  for _ in $(seq 1 50); do grep -q "webseed:" "$dir/fix.log" 2>/dev/null && break; sleep 0.1; done
  wait_port "$port"
}
b39_stop() { kill "$B39_FIX" 2>/dev/null; wait "$B39_FIX" 2>/dev/null; }
b39_requests() { wc -l < "$1" 2>/dev/null | tr -d ' '; }

# 1. webseed-only, absolute url-list: no peers exist anywhere, the mirror is the whole source.
mkdir -p "$B39/abs"
B39_P=$(free_port); B39_LP=$(free_port)
b39_start "$B39/abs" "$B39_P"
$BIN -q -d "$B39/abs/out" --no-default-trackers --no-dht-announce \
  --dht-bootstrap=127.0.0.1:1 --listen-port="$B39_LP" "$B39/abs/t.torrent" >"$B39/abs/run.log" 2>&1
expect_code "B-39: a webseed-only torrent downloads (zero peers)" 0 $?
if [ "$(b39_hash "$B39/abs/out/ws.bin")" = "$(b39_hash "$B39/abs/src.bin")" ]; then
  ok "B-39: the webseed payload is byte-exact"
else
  bad "B-39: the webseed payload differs"
fi
if [ "$(b39_requests "$B39/abs/req.log")" = "16" ]; then
  ok "B-39: one Range request per piece (16)"
else
  bad "B-39: expected 16 Range requests, saw $(b39_requests "$B39/abs/req.log")"
fi
b39_stop

# 2. BEP 19 relative url-list: the base is the URL the .torrent came from.
mkdir -p "$B39/rel"
B39_P=$(free_port); B39_LP=$(free_port)
b39_start "$B39/rel" "$B39_P" --relative
$BIN -q -d "$B39/rel/out" --no-default-trackers --no-dht-announce \
  --dht-bootstrap=127.0.0.1:1 --listen-port="$B39_LP" "http://127.0.0.1:$B39_P/x.torrent" >>"$B39/rel/run.log" 2>&1
expect_code "B-39: a relative url-list resolves against the .torrent URL" 0 $?
if [ "$(b39_hash "$B39/rel/out/ws.bin")" = "$(b39_hash "$B39/rel/src.bin")" ]; then
  ok "B-39: the relative-url-list payload is byte-exact"
else
  bad "B-39: the relative-url-list payload differs"
fi
# 3. The same torrent from a local path has no base: the relative entry is dropped, never
#    guessed against the working directory, and the run has no source left.
$BIN -q -d "$B39/rel/local" --no-default-trackers --no-dht-announce \
  --dht-bootstrap=127.0.0.1:1 --listen-port="$B39_LP" "$B39/rel/t.torrent" >"$B39/rel/local.log" 2>&1
expect_code "B-39: a relative url-list on a local .torrent leaves no source (exit 7)" 7 $?
if grep -q "no peers for this torrent" "$B39/rel/local.log"; then
  ok "B-39: the dropped relative entry is reported as no source"
else
  bad "B-39: the dropped relative entry was not reported ($(tr '\n' ' ' < "$B39/rel/local.log"))"
fi
b39_stop

# 4. A mirror that corrupts one piece can never complete the payload, and the good pieces stay.
mkdir -p "$B39/bad"
B39_P=$(free_port); B39_LP=$(free_port)
b39_start "$B39/bad" "$B39_P" --size 131072 --corrupt-piece 3
$BIN -d "$B39/bad/out" --no-default-trackers --no-dht-announce \
  --dht-bootstrap=127.0.0.1:1 --listen-port="$B39_LP" "$B39/bad/t.torrent" >"$B39/bad/run.log" 2>&1
expect_code "B-39: a corrupted piece on the mirror ends incomplete (exit 7)" 7 $?
if grep -q "failed its SHA-1" "$B39/bad/run.log" && grep -q "cannot produce piece 3" "$B39/bad/run.log"; then
  ok "B-39: the mirror's bad piece is re-hashed, retried and then left to the swarm"
else
  bad "B-39: the corrupted piece was not reported ($(tr '\n' ' ' < "$B39/bad/run.log" | cut -c1-300))"
fi
if [ "$(b39_hash "$B39/bad/out/ws.bin")" != "$(b39_hash "$B39/bad/src.bin")" ]; then
  ok "B-39: the corrupted payload was never accepted as complete"
else
  bad "B-39: a corrupted piece completed the payload"
fi
b39_stop

# 5. A mirror that ignores Range hands back the whole file under a 206-less answer: refused,
#    because writing those bytes at the piece offset would corrupt the payload silently.
mkdir -p "$B39/nr"
B39_P=$(free_port); B39_LP=$(free_port)
b39_start "$B39/nr" "$B39_P" --size 65536 --no-range
$BIN -d "$B39/nr/out" --no-default-trackers --no-dht-announce \
  --dht-bootstrap=127.0.0.1:1 --listen-port="$B39_LP" "$B39/nr/t.torrent" >"$B39/nr/run.log" 2>&1
expect_code "B-39: a mirror without range support does not fabricate a payload" 7 $?
if grep -q "answered HTTP 200 to a range request" "$B39/nr/run.log"; then
  ok "B-39: the non-range answer is named in the error"
else
  bad "B-39: the non-range answer was not named ($(tr '\n' ' ' < "$B39/nr/run.log" | cut -c1-200))"
fi
b39_stop

# 6. --select-file: unselected pieces are never requested from the mirror either.
mkdir -p "$B39/sel"
B39_P=$(free_port); B39_LP=$(free_port)
b39_start "$B39/sel" "$B39_P" --size 131072 --multi
$BIN -q -d "$B39/sel/out" --select-file=1 --no-default-trackers --no-dht-announce \
  --dht-bootstrap=127.0.0.1:1 --listen-port="$B39_LP" "$B39/sel/t.torrent" >"$B39/sel/run.log" 2>&1
expect_code "B-39: a selected file downloads from the webseed" 0 $?
if [ "$(b39_requests "$B39/sel/req.log")" = "4" ]; then
  ok "B-39: --select-file kept the unselected file's pieces off the mirror (4 of 8)"
else
  bad "B-39: --select-file fetched $(b39_requests "$B39/sel/req.log") ranges, wanted 4"
fi
if [ "$(b39_hash "$B39/sel/out/ws.bin/a.bin")" = "$(head -c 65536 "$B39/sel/src.bin" | shasum -a 256 | cut -d' ' -f1)" ]; then
  ok "B-39: the selected file is byte-exact"
else
  bad "B-39: the selected file differs"
fi
b39_stop

# 7. Rate limits: the mirror's bytes pay the same bucket the swarm's bytes pay.
mkdir -p "$B39/lim"
B39_P=$(free_port); B39_LP=$(free_port)
b39_start "$B39/lim" "$B39_P" --size 4194304 --piece 65536
B39_T0=$(b39_ms)
$BIN -q -d "$B39/lim/free" --no-default-trackers --no-dht-announce \
  --dht-bootstrap=127.0.0.1:1 --listen-port="$B39_LP" "$B39/lim/t.torrent" >"$B39/lim/free.log" 2>&1
B39_FREE=$(( $(b39_ms) - B39_T0 ))
expect_code "B-39: the 4 MiB webseed download without a limit" 0 $?
B39_T0=$(b39_ms)
$BIN -q -d "$B39/lim/paid" --max-overall-download-limit=1M --no-default-trackers --no-dht-announce \
  --dht-bootstrap=127.0.0.1:1 --listen-port="$B39_LP" "$B39/lim/t.torrent" >"$B39/lim/paid.log" 2>&1
B39_PAID=$(( $(b39_ms) - B39_T0 ))
expect_code "B-39: the 4 MiB webseed download at 1M" 0 $?
if [ "$B39_PAID" -ge 4000 ] && [ "$B39_FREE" -lt 3500 ]; then
  ok "B-39: --max-overall-download-limit paces the webseed (${B39_FREE} ms free, ${B39_PAID} ms at 1M)"
else
  bad "B-39: the webseed ignored the rate limit (${B39_FREE} ms free, ${B39_PAID} ms at 1M)"
fi
if [ "$(b39_hash "$B39/lim/paid/ws.bin")" = "$(b39_hash "$B39/lim/src.bin")" ]; then
  ok "B-39: the rate-limited payload is byte-exact"
else
  bad "B-39: the rate-limited payload differs"
fi
b39_stop

# 8. Resume: pieces already on disk are re-hashed and never fetched again, and a piece that
#    was cut in the middle is fetched again from its start.
mkdir -p "$B39/res/out"
B39_P=$(free_port); B39_LP=$(free_port)
b39_start "$B39/res" "$B39_P" --size 131072 --piece 16384
head -c 54144 "$B39/res/src.bin" > "$B39/res/out/ws.bin"
$BIN -q -d "$B39/res/out" --no-default-trackers --no-dht-announce \
  --dht-bootstrap=127.0.0.1:1 --listen-port="$B39_LP" "$B39/res/t.torrent" >"$B39/res/run.log" 2>&1
expect_code "B-39: a partially downloaded payload resumes from the webseed" 0 $?
if [ "$(b39_requests "$B39/res/req.log")" = "5" ]; then
  ok "B-39: resume fetched only the 5 pieces that were missing (3 whole pieces were kept)"
else
  bad "B-39: resume fetched $(b39_requests "$B39/res/req.log") ranges, wanted 5"
fi
if [ "$(b39_hash "$B39/res/out/ws.bin")" = "$(b39_hash "$B39/res/src.bin")" ]; then
  ok "B-39: the resumed payload is byte-exact"
else
  bad "B-39: the resumed payload differs"
fi
b39_stop

# The url-list filters are pure: the entries() unit tests pin what is kept, resolved or dropped.
if [ -x "$BLOOD_BIN" ]; then
  for b39_case in "baria2.webseed.absolute entries survive and non-http schemes are dropped" \
                  "baria2.webseed.a relative entry resolves against the .torrent URL" \
                  "baria2.webseed.without a base a relative entry is dropped, never guessed" \
                  "baria2.webseed.an empty url-list yields no mirror at all"; do
    if "$BLOOD_BIN" test "$b39_case" --engine native > "$WORK/b39-unit.log" 2>&1; then
      ok "B-39: ${b39_case#baria2.*.}"
    else
      bad "B-39: ${b39_case#baria2.*.}"
      tail -n 4 "$WORK/b39-unit.log" | sed 's/^/       /'
    fi
  done
else
  say "  skip B-39 unit tests: no blood toolchain at $BLOOD_BIN"
fi

say "== F1: length, end of body, writing (B-41) =="
F1="$WORK/f1"
mkdir -p "$F1"

# A 0-byte body must produce an empty file, not a trap: `total - 1` used to abort the process.
$BIN -q -d "$F1/zero" -o zero.bin "$BASE/zero.bin" >"$F1/zero.log" 2>&1
expect_code "B-41: a 0-byte body completes" 0 $?
if [ -f "$F1/zero/zero.bin" ] && [ ! -s "$F1/zero/zero.bin" ] && ! grep -q "blood trap" "$F1/zero.log"; then
  ok "B-41: the empty file was renamed and no trap fired"
else
  bad "B-41: a 0-byte body did not produce an empty final file"
fi

# Chunked without the terminal `0` line: incomplete, and the .part must stay put.
$BIN -q -d "$F1/trunc" -o t.bin "$BASE/chunked-trunc.bin" >"$F1/trunc.log" 2>&1
expect_code "B-41: a chunked body cut mid-stream fails" 7 $?
if [ -f "$F1/trunc/t.bin.part" ] && [ ! -f "$F1/trunc/t.bin" ]; then
  ok "B-41: the truncated body left a .part and no final file"
else
  bad "B-41: the truncated body was renamed as complete"
fi

# A 17-digit chunk size cannot be delivered: refuse it, do not trap on the multiply.
$BIN -q -d "$F1/badsize" -o b.bin "$BASE/chunked-badsize.bin" >"$F1/badsize.log" 2>&1
expect_code "B-41: an unparseable chunk size fails" 7 $?
if ! grep -q "blood trap" "$F1/badsize.log"; then
  ok "B-41: the bad chunk size did not abort the process"
else
  bad "B-41: the bad chunk size aborted the process"
fi

# HEAD 405 -> one-byte ranged GET: the size comes from Content-Range, so the file is whole.
$BIN -q -d "$F1/head" -o h.bin "$BASE/head405.bin" >"$F1/head.log" 2>&1
expect_code "B-41: the HEAD-405 fallback completes" 0 $?
cmp_hash "B-41: the HEAD-405 fallback downloads the whole file" "$F1/head/h.bin"

# A 206 from the wrong offset must not be written as if it were this segment.
$BIN -q -x 2 -s 2 -d "$F1/wrong" -o w.bin "$BASE/wrong-range.bin" >"$F1/wrong.log" 2>&1
expect_code "B-41: a 206 from the wrong offset fails" 7 $?
if [ ! -f "$F1/wrong/w.bin" ]; then
  ok "B-41: the mismatched range was never renamed as complete"
else
  bad "B-41: the mismatched range produced a final file"
fi

# The three pure rules behind the fix are unit-tested (no fixtures, no network).
if [ -x "$BLOOD_BIN" ]; then
  for f1_case in "baria2.http.a body is complete only when what arrived matches what was announced" \
                  "baria2.http.chunk sizes parse as hex and refuse overflow" \
                  "baria2.http.range helpers read Content-Range, not Content-Length"; do
    if "$BLOOD_BIN" test "$f1_case" --engine native > "$WORK/f1-unit.log" 2>&1; then
      ok "B-41: ${f1_case#baria2.*.}"
    else
      bad "B-41: ${f1_case#baria2.*.}"
      tail -n 4 "$WORK/f1-unit.log" | sed 's/^/       /'
    fi
  done
else
  say "  skip B-41 unit tests: no blood toolchain at $BLOOD_BIN"
fi

say "== F2: names that come from outside (B-42) =="
F2="$WORK/f2"
mkdir -p "$F2/url" "$F2/tor/d"

# A percent-encoded separator in the leaf is a path, not a name: it must not leave -d.
$BIN -q -d "$F2/url" "$BASE/names/%2e%2e%2fescape.bin" >"$F2/url.log" 2>&1
expect_code "B-42: a URL leaf with an encoded ../ still downloads" 0 $?
if [ ! -e "$F2/escape.bin" ] && [ -f "$F2/url/index.html" ]; then
  ok "B-42: the encoded traversal became a plain name inside -d"
else
  bad "B-42: the encoded traversal escaped -d"
fi

# A .torrent whose `path` walks up must be refused, not repaired.
python3 - "$F2/evil.torrent" <<'PYEOF'
import hashlib
import sys


def bencode(v):
    if isinstance(v, int):
        return b"i%de" % v
    if isinstance(v, bytes):
        return b"%d:%s" % (len(v), v)
    if isinstance(v, str):
        return bencode(v.encode())
    if isinstance(v, list):
        return b"l" + b"".join(bencode(x) for x in v) + b"e"
    if isinstance(v, dict):
        return b"d" + b"".join(bencode(k) + bencode(v[k]) for k in sorted(v)) + b"e"
    raise TypeError(v)


payload = b"z" * 16384
info = {
    "name": "tor",
    "piece length": 16384,
    "pieces": hashlib.sha1(payload).digest(),
    "files": [{"length": len(payload), "path": ["..", "escape.bin"]}],
}
meta = {"announce": "http://127.0.0.1:1/announce", "info": info}
with open(sys.argv[1], "wb") as f:
    f.write(bencode(meta))
PYEOF
LP=$(free_port)
$BIN -q -d "$F2/tor/d" --no-default-trackers --no-dht-announce --dht-bootstrap=127.0.0.1:1 \
  --listen-port="$LP" "$F2/evil.torrent" >"$F2/tor.log" 2>&1
if [ $? -ne 0 ] && [ ! -e "$F2/tor/escape.bin" ]; then
  ok "B-42: a .torrent that walks up is refused and writes nothing outside -d"
else
  bad "B-42: a .torrent with ../ in its path was accepted"
fi
if grep -q "not a usable name" "$F2/tor.log"; then
  ok "B-42: the refusal names the offending component"
else
  bad "B-42: the refusal did not say which component was refused"
fi

# The three rules behind the fix are unit-tested (no fixtures, no network).
if [ -x "$BLOOD_BIN" ]; then
  for f2_case in "baria2.filename.a quoted semicolon stays in the name" \
                  "baria2.url.an encoded separator cannot leave the target directory" \
                  "baria2.worker.the output name never names a path"; do
    if "$BLOOD_BIN" test "$f2_case" --engine native > "$WORK/f2-unit.log" 2>&1; then
      ok "B-42: ${f2_case#baria2.*.}"
    else
      bad "B-42: ${f2_case#baria2.*.}"
      tail -n 4 "$WORK/f2-unit.log" | sed 's/^/       /'
    fi
  done
else
  say "  skip B-42 unit tests: no blood toolchain at $BLOOD_BIN"
fi

say ""
say "passed: $PASS   failed: $FAIL"
[ "$FAIL" -eq 0 ]
