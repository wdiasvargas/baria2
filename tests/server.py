#!/usr/bin/env python3
"""Local HTTP test server for baria2.

Serves a deterministic file with full Range/206 support, plus endpoints that
exercise the fallback paths a downloader needs:

  /file.bin      HEAD/GET with Content-Length, Accept-Ranges: bytes, ETag, Last-Modified
                 GET honours single `Range: bytes=start-end` (incl. open-ended) -> 206
  /norange.bin   same body size, no Accept-Ranges, ignores Range -> always 200 full body
  /redirect     302 -> /file.bin (relative Location, exercises redirect following)
  /redirect6    302 -> the same file as an absolute URL on the bound host, bracketed when it is
                 an IPv6 literal (B-32: the next hop must parse and dial `[::1]`)
  /hop?n=3      n chained 302s, then /file.bin (redirect-limit test)
  /missing      404
  /slow.bin     body of --size bytes sent in 64 KiB chunks with --chunk-delay seconds
                between them (progress/ETA test)
  /etag-mismatch  file.bin with a different ETag (resume validation test)
  /chunked.bin    same body, no Content-Range, no Content-Length, chunked encoding
                  (with a Range-aware variant at /chunked-range.bin)
  /flaky.bin      Range-capable but drops the first 2 responses mid-body, to exercise
                  the per-segment reconnect and retry path
  /echo           returns the request headers as text (header plumbing test)
  /ka/file.bin    like /file.bin; its own counter, for the keep-alive reuse tests (B-02)
  /close/file.bin like /file.bin but answers `Connection: close`, so every request is a
                  fresh TCP connection (keep-alive must degrade, not break)
  /uneven*/file.bin  Range-capable, but the first connection to ask for a range on a given
                  /uneven* path is throttled to ~320 KiB/s for the whole response while
                  every other connection runs at full speed; /stats reports how many bytes
                  that connection served (B-03: a slow connection must not cap a pool that
                  can pull from a longer queue)
  /retry/<k>/...  like /file.bin but without ranges: the first k GETs are dropped before the
                  response head, so a client's attempt budget is countable server-side
                  (B-23: --max-tries / --retry-wait)
  /retryr/<k>/... same, but Range-capable (206), to count attempts on the segment path
  /silent/...     accepts the connection and never answers, so only a read timeout can end it
                  (B-23: --timeout)
  /trickle.bin    the body in 4 KiB pieces every 400 ms (~10 KiB/s), to trip
                  --lowest-speed-limit (B-23)
  /cd/utf8, /cd/latin
                 file.bin's body plus `Content-Disposition: attachment; filename="caf%C3%A9.bin"`
                 (or `r%E9sum%E9.txt`), i.e. percent-encoded non-ASCII names to decode
                 (B-24: --content-disposition-default-utf8 vs the ISO-8859-1 default)
  /conditional.bin  file.bin, but a GET/HEAD whose If-Modified-Since is not older than
                 Last-Modified is answered 304 with no body (B-24: --conditional-get, --remote-time)
  /stats          ?path=/file.bin -> {"path", "connections", "requests", "bytes", "slow_bytes"}
                  from the server's side; `&reset=1` zeroes that path first. Connections are
                  counted by (path, client port), so reuse shows up as fewer connections than
                  requests.
  /seq/<name>.bin the same body under any name, so a parameterized URI expanded to
                  /seq/1.bin, /seq/2.bin, ... has three byte-identical targets (B-37)

Usage: python3 server.py [--port 8080] [--host 127.0.0.1] [--size 1048576] [--chunk-delay 0.05]

--host ::1 (or --ipv6) binds a loopback IPv6 address only, which is how the suite proves the
IPv6 path end to end (B-32). The default stays 127.0.0.1 so IPv4 tests are untouched.
"""
import argparse
import base64
import email.utils
import hashlib
import hmac
import json
import os
import socket
import ssl
import struct
import sys
import threading
import time
from datetime import timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ARGS = None
BODY = b""
ETAG = ""
FLAKY = {"n": 0}
RETRY_HITS = {}            # B-23: path -> GETs seen, for /retry/<k>/...
LAST_MODIFIED = "Wed, 01 Jan 2025 00:00:00 GMT"
STATS = {}                 # path -> {"conns": set(port), "reqs": int, "bytes": int, "slow_bytes": int}
STATS_LOCK = threading.Lock()
# B-03: one connection per path is deliberately slow, so a client that pins a range to its
# first connection cannot finish faster than that connection's share. Path -> its slow port.
SLOW_PORTS = {}
SLOW_LOCK = threading.Lock()
SLOW_CHUNK = 32 * 1024
SLOW_DELAY = 0.1           # ~320 KiB/s


def stats_snapshot(path, reset=False):
    with STATS_LOCK:
        entry = STATS.get(path)
        if entry is None:
            entry = {"conns": set(), "reqs": 0, "bytes": 0, "slow_bytes": 0}
            STATS[path] = entry
        out = {
            "path": path,
            "connections": len(entry["conns"]),
            "requests": entry["reqs"],
            "bytes": entry["bytes"],
            "slow_bytes": entry["slow_bytes"],
        }
        if reset:
            entry["conns"] = set()
            entry["reqs"] = 0
            entry["bytes"] = 0
            entry["slow_bytes"] = 0
            with SLOW_LOCK:
                SLOW_PORTS.pop(path, None)
    return out


def stat_entry(path):
    """STATS entry for `path`; caller holds STATS_LOCK."""
    return STATS.setdefault(path, {"conns": set(), "reqs": 0, "bytes": 0, "slow_bytes": 0})


def not_modified_since(value):
    """True when the client's date is not older than LAST_MODIFIED (B-24).

    HTTP dates have one-second resolution, so a timestamp inside the same second counts as
    "not modified", which is what a server comparing them would do.
    """
    try:
        seen = email.utils.parsedate_to_datetime(value)
        remote = email.utils.parsedate_to_datetime(LAST_MODIFIED)
    except (TypeError, ValueError):
        return False
    if seen is None or remote is None:
        return False
    if seen.tzinfo is None:
        seen = seen.replace(tzinfo=timezone.utc)
    if remote.tzinfo is None:
        remote = remote.replace(tzinfo=timezone.utc)
    return seen >= remote


def stats_note(path, port):
    with STATS_LOCK:
        entry = stat_entry(path)
        entry["conns"].add(port)
        entry["reqs"] += 1


def stats_bytes(path, n):
    if n <= 0:
        return
    with STATS_LOCK:
        stat_entry(path)["bytes"] += n


def stats_slow_bytes(path, n):
    if n <= 0:
        return
    with STATS_LOCK:
        stat_entry(path)["slow_bytes"] += n


def slow_port_for(path, port):
    """First ranged request on a path marks its connection as the slow one (B-03)."""
    with SLOW_LOCK:
        if path not in SLOW_PORTS:
            SLOW_PORTS[path] = port
        return SLOW_PORTS[path] == port


def bind_host() -> str:
    """Address the server binds (B-32: IPv4 loopback by default, or an IPv6 one)."""
    if ARGS.host:
        return ARGS.host
    return "::1" if ARGS.ipv6 else "127.0.0.1"


def shown_host(host: str) -> str:
    """A host as a URL writes it: an IPv6 literal is bracketed."""
    return f"[{host}]" if ":" in host else host


def build_body(size: int) -> bytes:
    """Deterministic pseudorandom-ish body so corruption is detectable."""
    seed = b"baria2-test-payload"
    out = bytearray()
    block = seed
    while len(out) < size:
        block = hashlib.sha256(seed + len(out).to_bytes(8, "big")).digest()
        out += block * 8
    return bytes(out[:size])



AUTH_USER = "alice"
AUTH_PASS = "s3cr3t"
_auth_state = {}
_slow_hits = {}
_auth_lock = threading.Lock()
_nonce_counter = [0]

def _new_nonce():
    _nonce_counter[0] += 1
    return f"nonce{_nonce_counter[0]}"

def _params(text):
    out, start, quoted, i = [], 0, False, 0
    while i < len(text):
        c = text[i]
        if c == '"': quoted = not quoted
        if c == "," and not quoted:
            part = text[start:i].strip()
            if part: out.append(part)
            start = i + 1
        i += 1
    part = text[start:].strip()
    if part: out.append(part)
    params = {}
    for item in out:
        if "=" in item:
            k, v = item.split("=", 1)
            v = v.strip()
            if len(v) >= 2 and v[0] == '"' and v[-1] == '"': v = v[1:-1]
            params[k.strip().lower()] = v
    return params

def _digest_ok(auth, method, uri):
    p = _params(auth.split(" ", 1)[1] if " " in auth else auth)
    user, realm, nonce = p.get("username"), p.get("realm"), p.get("nonce")
    if not (user and realm and nonce): return False
    alg = p.get("algorithm", "MD5").upper()
    h = hashlib.sha256 if alg == "SHA-256" else hashlib.md5
    ha1 = h(f"{user}:{realm}:{AUTH_PASS}".encode()).hexdigest()
    ha2 = h(f"{method}:{uri}".encode()).hexdigest()
    qop = p.get("qop", "")
    if qop:
        sesame = f"{ha1}:{nonce}:{p.get('nc','')}:{p.get('cnonce','')}:{qop}:{ha2}"
    else:
        sesame = f"{ha1}:{nonce}:{ha2}"
    return hmac.compare_digest(h(sesame.encode()).hexdigest(), p.get("response", ""))

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "baria2-test"

    def log_message(self, fmt, *a):  # keep test output readable
        if ARGS.verbose:
            sys.stderr.write("srv: " + (fmt % a) + "\n")

    # ---------- helpers ----------
    def _parse_range(self):
        h = self.headers.get("Range")
        if not h or not h.startswith("bytes="):
            return None
        spec = h.split("=", 1)[1].split(",")[0].strip()
        if "-" not in spec:
            return None
        a, b = spec.split("-", 1)
        total = len(BODY)
        try:
            if a == "":
                n = int(b)
                if n <= 0:
                    return None
                return (max(0, total - n), total - 1)
            start = int(a)
            end = int(b) if b != "" else total - 1
        except ValueError:
            return None
        if start > end or start >= total:
            return None
        return (start, min(end, total - 1))

    def _send_body(self, start, end, status, extra_headers=None):
        length = end - start + 1
        self.send_response(status)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(length))
        self.send_header("ETag", ETAG)
        self.send_header("Last-Modified", LAST_MODIFIED)
        if getattr(self, "force_close", False):
            self.send_header("Connection", "close")
            self.close_connection = True
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{len(BODY)}")
        for k, v in (extra_headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command == "HEAD":
            return
        delay = getattr(self, "delay", 0.0)
        step = 65536
        slow = getattr(self, "slow", False)
        stat_path = self.path.split("?")[0]
        if slow:
            # One connection per /uneven* path is deliberately slow (B-03).
            step = SLOW_CHUNK
            delay = SLOW_DELAY
        if delay <= 0:
            self.wfile.write(BODY[start:end + 1])
            stats_bytes(stat_path, length)
            return
        for off in range(start, end + 1, step):
            piece = BODY[off:min(off + step, end + 1)]
            self.wfile.write(piece)
            self.wfile.flush()
            stats_bytes(stat_path, len(piece))
            if slow:
                stats_slow_bytes(stat_path, len(piece))
            time.sleep(delay)

    def _redirect(self, location, status=302):
        self.send_response(status)
        self.send_header("Location", location)
        self.send_header("Content-Length", "0")
        self.end_headers()

    # ---------- routes ----------
    def do_HEAD(self):
        self._handle(head_only=True)

    def do_GET(self):
        self._handle(head_only=False)

    def log_headers(self):
        if ARGS.header_log:
            with open(ARGS.header_log, "a") as f:
                f.write(f"{self.command} {self.path}\n")
                for k, v in self.headers.items():
                    f.write(f"{k}: {v}\n")
                f.write("\n")


    def _digest_challenge(self, nonce, stale, alg):
        self.send_response(401)
        self.send_header("WWW-Authenticate", f'Digest realm="testrealm", nonce="{nonce}", qop="auth", algorithm={alg}, opaque="opaque123"' + (", stale=true" if stale else ""))
        self.end_headers()

    def _auth_ok(self, path):
        auth = self.headers.get("Authorization", "")
        if path.startswith("/basic/"):
            ok = False
            if auth.startswith("Basic "):
                try:
                    ok = base64.b64decode(auth[6:]).decode() == f"{AUTH_USER}:{AUTH_PASS}"
                except Exception:
                    ok = False
            if ok: return True
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="test"')
            self.end_headers()
            return False
        alg = "SHA-256" if "256" in path else "MD5"
        forced_stale = path.startswith("/digest-stale/")
        with _auth_lock:
            st = _auth_state.setdefault(path, {"saw": False, "issued": False, "nonce": None})
            if auth.startswith("Digest "):
                if not st["saw"]:
                    st["saw"] = True
                    if forced_stale and not st["issued"]:
                        st["issued"] = True
                        st["nonce"] = _new_nonce()
                        self._digest_challenge(st["nonce"], True, alg)
                        return False
            if auth.startswith("Digest "):
                p = _params(auth.split(" ", 1)[1] if " " in auth else auth)
                if p.get("nonce") == st["nonce"] and _digest_ok(auth, self.command, path):
                    return True
            if not st["issued"]:
                st["issued"] = True
                st["nonce"] = _new_nonce()
            self._digest_challenge(st["nonce"], forced_stale and st["saw"], alg)
            return False

    def _retry_route(self, path, head_only, ranges):
        """B-23: the first `/retry/<k>/...` (or `/retryr/<k>/...`) GETs are dropped, then it serves.

        Counted per path and per GET, so the probe HEAD does not consume a failure. A clean FIN
        before the head can read as an empty reply, so the drop is a reset, which is what a
        mirror dying at request time really produces.
        """
        parts = path.strip("/").split("/")
        try:
            fails = int(parts[1])
        except (IndexError, ValueError):
            fails = 0
        if not head_only:
            with _auth_lock:
                seen = RETRY_HITS.get(path, 0)
                RETRY_HITS[path] = seen + 1
            if seen < fails:
                self.close_connection = True
                try:
                    self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                    self.connection.close()
                except OSError:
                    pass
                return
        if ranges:
            rng = self._parse_range()
            extra = {"Accept-Ranges": "bytes"}
            if rng is None:
                self._send_body(0, len(BODY) - 1, 200, extra)
            else:
                self._send_body(rng[0], rng[1], 206, extra)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(BODY)))
        self.send_header("ETag", ETAG)
        self.end_headers()
        if head_only:
            return
        self.wfile.write(BODY)
        stats_bytes(path, len(BODY))

    def _trickle(self, head_only):
        """B-23: a body that arrives, but far below any sane --lowest-speed-limit."""
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(BODY)))
        self.send_header("ETag", ETAG)
        self.end_headers()
        if head_only:
            return
        step = 4096
        for off in range(0, len(BODY), step):
            try:
                self.wfile.write(BODY[off:off + step])
                self.wfile.flush()
            except OSError:
                return
            stats_bytes(self.path, len(BODY[off:off + step]))
            time.sleep(0.4)

    def _handle(self, head_only):
        self.log_headers()
        query = self.path.split("?", 1)[1] if "?" in self.path else ""
        path = self.path.split("?")[0]
        if path == "/stats":
            wanted = "/file.bin"
            reset = False
            for part in query.split("&"):
                if part.startswith("path="):
                    wanted = part[5:]
                if part == "reset=1":
                    reset = True
            body = json.dumps(stats_snapshot(wanted, reset)).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if not head_only:
                self.wfile.write(body)
            return
        stats_note(path, self.client_address[1])
        if path.startswith("/silent/"):
            # B-23: an answer that never comes. Only the client's read timeout ends this.
            time.sleep(60)
            return
        if path.startswith("/retry/"):
            self._retry_route(path, head_only, False)
            return
        if path.startswith("/retryr/"):
            self._retry_route(path, head_only, True)
            return
        if path == "/trickle.bin":
            self._trickle(head_only)
            return
        self.force_close = path.startswith("/close/")
        # B-03: the first connection to request a range on an /uneven* path serves it
        # slowly; every other connection of the same path runs at full speed.
        self.slow = False
        if path.startswith("/uneven") and self.headers.get("Range") is not None:
            self.slow = slow_port_for(path, self.client_address[1])
        if path.startswith("/basic/") or path.startswith("/digest"):
            if not self._auth_ok(path):
                return
        if path.startswith("/slow-stall/") and self.command == "GET":
            with _auth_lock:
                first = not _slow_hits.get(path, False)
                _slow_hits[path] = True
            if first:
                # Stall the first range past the client's 15 s read deadline; the retry
                # (second request) must be served immediately.
                time.sleep(30)
        self.delay = 0.0
        if "delay=" in query:
            try:
                self.delay = float(query.split("delay=", 1)[1].split("&")[0])
            except ValueError:
                self.delay = 0.0
        if path in ("/file.bin", "/etag-mismatch", "/slow.bin", "/ka/file.bin", "/close/file.bin"):
            rng = self._parse_range()
            if path == "/slow.bin" and rng is None:
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(BODY)))
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("ETag", ETAG)
                self.end_headers()
                if head_only:
                    return
                chunk = 64 * 1024
                for off in range(0, len(BODY), chunk):
                    self.wfile.write(BODY[off:off + chunk])
                    self.wfile.flush()
                    time.sleep(ARGS.chunk_delay)
                return
            extra = {"Accept-Ranges": "bytes"}
            if path == "/slow.bin":
                extra["X-Slow"] = "1"
            if path == "/etag-mismatch":
                extra["ETag"] = '"deadbeef-mismatch"'
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(BODY)))
                for k, v in extra.items():
                    self.send_header(k, v)
                self.send_header("Last-Modified", LAST_MODIFIED)
                self.end_headers()
                if not head_only:
                    self.wfile.write(BODY)
                return
            if rng is None:
                self._send_body(0, len(BODY) - 1, 200, extra)
            else:
                self._send_body(rng[0], rng[1], 206, extra)
            return
        if path == "/cd/utf8" or path == "/cd/latin":
            # B-24: the same name bytes, for the two interpretations of the flag.
            encoded = "caf%C3%A9.bin" if path == "/cd/utf8" else "r%E9sum%E9.txt"
            extra = {"Accept-Ranges": "bytes", "Content-Disposition": f'attachment; filename="{encoded}"'}
            rng = self._parse_range()
            if rng is None:
                self._send_body(0, len(BODY) - 1, 200, extra)
            else:
                self._send_body(rng[0], rng[1], 206, extra)
            return
        if path == "/conditional.bin":
            since = self.headers.get("If-Modified-Since")
            if since and not_modified_since(since):
                self.send_response(304)
                self.send_header("ETag", ETAG)
                self.send_header("Last-Modified", LAST_MODIFIED)
                self.end_headers()
                return
            rng = self._parse_range()
            if rng is None:
                self._send_body(0, len(BODY) - 1, 200, {"Accept-Ranges": "bytes"})
            else:
                self._send_body(rng[0], rng[1], 206, {"Accept-Ranges": "bytes"})
            return
        if path == "/chunked.bin":
            # No length, no ranges: a correct client must stream and decode chunks.
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("ETag", ETAG)
            self.end_headers()
            if head_only:
                return
            step = 8192
            for off in range(0, len(BODY), step):
                piece = BODY[off:off + step]
                self.wfile.write(b"%x\r\n" % len(piece))
                self.wfile.write(piece)
                self.wfile.write(b"\r\n")
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
            return
        if path.startswith("/names/"):
            # B-42: any leaf under this prefix, so a percent-encoded traversal reaches the
            # naming rule instead of a 404. Ranged like /file.bin so both download paths work.
            rng = self._parse_range()
            if rng is None:
                self._send_body(0, len(BODY) - 1, 200, {"Accept-Ranges": "bytes"})
            else:
                self._send_body(rng[0], rng[1], 206, {"Accept-Ranges": "bytes"})
            return
        if path == "/zero.bin":
            # B-41: an empty file. A client that subtracts one from the total dies here.
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path == "/chunked-trunc.bin":
            # B-41: one chunk, then close without the terminal `0` line.
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            if not head_only:
                piece = BODY[:4096]
                self.wfile.write(b"%x\r\n" % len(piece) + piece + b"\r\n")
                self.wfile.flush()
            self.close_connection = True
            return
        if path == "/chunked-badsize.bin":
            # B-41: a chunk-size line that overflows u64.
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            if not head_only:
                self.wfile.write(b"11111111111111111\r\n")
                self.wfile.write(BODY[:16] + b"\r\n0\r\n\r\n")
                self.wfile.flush()
            return
        if path == "/head405.bin":
            # B-41: HEAD refused, so the probe falls back to `Range: bytes=0-0`; the reply says
            # one byte in Content-Length and the real size in Content-Range.
            if head_only:
                self.send_error(405)
                return
            rng = self._parse_range()
            if rng is None:
                self._send_body(0, len(BODY) - 1, 200, {"Accept-Ranges": "bytes"})
            else:
                self._send_body(rng[0], rng[1], 206, {"Accept-Ranges": "bytes"})
            return
        if path == "/wrong-range.bin":
            # B-41: HEAD and an unranged GET look normal; only a ranged GET answers from 0.
            rng = self._parse_range()
            if rng is None:
                self._send_body(0, len(BODY) - 1, 200, {"Accept-Ranges": "bytes"})
                return
            self.send_response(206)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Range", "bytes 0-999/%d" % len(BODY))
            self.send_header("Content-Length", "1000")
            self.end_headers()
            if not head_only:
                self.wfile.write(BODY[:1000])
                self.wfile.flush()
            return
        if path == "/flaky.bin":
            rng = self._parse_range()
            if rng is None:
                start, end, status = 0, len(BODY) - 1, 200
            else:
                start, end, status = rng[0], rng[1], 206
            self.send_response(status)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(end - start + 1))
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("ETag", ETAG)
            if status == 206:
                self.send_header("Content-Range", f"bytes {start}-{end}/{len(BODY)}")
            self.end_headers()
            if head_only:
                return
            FLAKY["n"] += 1
            if FLAKY["n"] <= 2:
                # Declare the full length, send a slice, then kill the socket: the client
                # must notice the short body and retry from where it stopped.
                self.wfile.write(BODY[start:start + 32768])
                self.wfile.flush()
                self.close_connection = True
                try:
                    self.connection.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
                return
            self.wfile.write(BODY[start:end + 1])
            return
        if path == "/echo":
            # Dumps the request headers as text so a client can be checked end to end.
            body = ""
            for k, v in self.headers.items():
                body += f"{k}: {v}\n"
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if not head_only:
                self.wfile.write(body.encode())
            return
        if path == "/norange.bin":
            # No Accept-Ranges: a correct client must fall back to one connection.
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(BODY)))
            self.send_header("ETag", ETAG)
            self.end_headers()
            if not head_only:
                self.wfile.write(BODY)
            return
        if path.startswith("/seq/") and path.endswith(".bin") and "[" not in path and "{" not in path:
            # B-37: the same body under any name, so an expanded `[1-3]` has three distinct
            # targets that still compare byte-exact with /file.bin. A still-parameterized
            # path is a 404, which is how the suite proves a literal URI was not expanded.
            rng = self._parse_range()
            extra = {"Accept-Ranges": "bytes"}
            if rng is None:
                self._send_body(0, len(BODY) - 1, 200, extra)
            else:
                self._send_body(rng[0], rng[1], 206, extra)
            return
        if path == "/redirect":
            self._redirect("/file.bin")
            return
        if path == "/redirect6":
            # B-32: an absolute Location on this server, `http://[::1]:PORT/file.bin` when it
            # is bound to IPv6, so the redirect hop has to parse the brackets and dial it.
            scheme = "https" if ARGS.tls_cert else "http"
            self._redirect(f"{scheme}://{shown_host(bind_host())}:{ARGS.port}/file.bin")
            return
        if path == "/hop":
            n = 3
            if "?" in self.path:
                q = dict(p.split("=", 1) for p in self.path.split("?", 1)[1].split("&") if "=" in p)
                n = int(q.get("n", "3"))
            self._redirect(f"/hop?n={n - 1}" if n > 1 else "/file.bin")
            return
        if path.startswith("/slow-stall/") or path.startswith("/basic/") or path.startswith("/digest") or path.startswith("/uneven"):
            rng = self._parse_range()
            if rng is None:
                self._send_body(0, len(BODY) - 1, 200, {"Accept-Ranges": "bytes"})
            else:
                self._send_body(rng[0], rng[1], 206, {"Accept-Ranges": "bytes"})
            return
        self.send_response(404)
        self.send_header("Content-Length", "0")
        self.end_headers()


def main():
    global ARGS, BODY, ETAG
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8080)
    ap.add_argument("--host", default=None, help="bind address (default 127.0.0.1; `::1` serves IPv6 only)")
    ap.add_argument("--ipv6", action="store_true", help="bind ::1, i.e. the same as --host ::1 (B-32)")
    ap.add_argument("--size", type=int, default=1024 * 1024)
    ap.add_argument("--chunk-delay", type=float, default=0.05)
    ap.add_argument("--tls-cert", default=None, help="serve HTTPS with this PEM certificate")
    ap.add_argument("--tls-key", default=None, help="key for --tls-cert")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--header-log", default=None, help="append every request's headers to this file")
    ARGS = ap.parse_args()
    BODY = build_body(ARGS.size)
    ETAG = 'W/"' + hashlib.sha256(BODY).hexdigest()[:16] + '"'
    class Server(ThreadingHTTPServer):
        request_queue_size = 128
        address_family = socket.AF_INET6 if ":" in bind_host() else socket.AF_INET

    srv = Server((bind_host(), ARGS.port), Handler)
    srv.daemon_threads = True
    scheme = "https" if ARGS.tls_cert else "http"
    if ARGS.tls_cert:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(ARGS.tls_cert, ARGS.tls_key or ARGS.tls_cert)
        srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    sys.stderr.write(f"srv: listening on {scheme}://{shown_host(bind_host())}:{ARGS.port} size={len(BODY)} etag={ETAG}\n")
    sys.stderr.flush()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
