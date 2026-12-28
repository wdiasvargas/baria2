#!/usr/bin/env python3
"""Deterministic NNTP-over-TLS fixture for baria2's NZB path (B-38).

One provider (or a few, see --starttls/--refuse-starttls), one file, fixed parts. The
payload is generated here and every article is yEnc-encoded by this script, so the client's
output can be compared byte-for-byte against `--expect-out`. What the fixture deliberately
exercises:

  * implicit TLS (the suite's RSA test certificate; Blood speaks TLS 1.3 only), or a plain
    listener upgraded by STARTTLS (`--starttls`, RFC 4642) on the same accepted socket,
  * RFC 4643 AUTHINFO USER/PASS (a wrong password gets 481), before or after STARTTLS,
  * BODY by Message-ID with persistent connections (one greeting per connection),
  * dot-stuffing on the wire and yEnc `=` escapes, including a data line that starts with
    `.` and one that starts with `=`,
  * a 430 for an article the NZB names but the server does not store,
  * a first-request truncation for the resume test (`--drop-id` / `--drop-after`),
  * pipelining: `pipelined_max` records how many BODY commands were already outstanding when
    the next one arrived, so a test can prove more than one was in flight,
  * a JSON connection counter (`--stats-out`) so a test can prove the pool size,
  * NZBs served over HTTP(S) (`--http-port` / `--https-port`), with Basic auth when
    `--http-user`/`--http-pass` are given, a 404 and a redirect.

Usage:
  python3 nntp_server.py --port P --cert srv.pem --key srv.key --user u --pass p \
      --nzb-out good.nzb --nzb-missing-out missing.nzb --expect-out expected.bin \
      --stats-out stats.json [--drop-id ID --drop-after BYTES] \
      [--starttls [--refuse-starttls 454]] [--http-port H] [--https-port H] \
      [--http-user U --http-pass P]
"""
import argparse
import base64
import json
import select
import socket
import ssl
import socketserver
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ARGS = None
LOCK = threading.Lock()
STATS = {
    "connections": 0,
    "active": 0,
    "max_active": 0,
    "bodies": 0,
    "missing_bodies": 0,
    "auth_failures": 0,
    "bodies_by_id": {},
    "drops": 0,
    "escaped_bytes": 0,
    "dot_stuffed_lines": 0,
    "pipelined_max": 0,
    "commands": 0,
    "starttls": 0,
    "http_requests": 0,
    "http_401": 0,
}
ARTICLES = {}          # message-id -> already dot-stuffed article lines
PAYLOAD = b""
PARTS = []             # (id, bytes, crc32)
DROP_SEEN = set()
NL = b"\r\n"
# How long the fixture waits for more commands to arrive before it answers the one it read.
# A pipelining client has already written the whole batch, so the extra lines land well
# inside this window on loopback; a sequential client never sends anything early, so the
# wait costs it one short grace period per command.
PIPELINE_WINDOW = 0.05


def crc32(data):
    crc = 0xFFFFFFFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ 0xEDB88320 if crc & 1 else crc >> 1
    return crc ^ 0xFFFFFFFF


def stats_write():
    if not ARGS.stats_out:
        return
    with LOCK:
        blob = json.dumps(STATS, sort_keys=True)
    with open(ARGS.stats_out, "w", encoding="utf-8") as f:
        f.write(blob)


def yenc_lines(data, wrap=128):
    """yEnc-encode `data`, wrapping at `wrap` bytes and preferring a line break before an
    escaped byte, so the fixture contains lines starting with `=` too. The decoder must
    treat only `=ybegin`/`=ypart`/`=yend` as control lines."""
    encoded = bytearray()
    for b in data:
        e = (b + 42) & 0xFF
        if e in (0x00, 0x0A, 0x0D, 0x3D):
            encoded += b"=" + bytes([(e + 64) & 0xFF])
            with LOCK:
                STATS["escaped_bytes"] += 1
        else:
            encoded.append(e)
    lines = []
    cur = bytearray()
    i = 0
    while i < len(encoded):
        c = encoded[i]
        escaped = c == 0x3D and i + 1 < len(encoded)
        step = 2 if escaped else 1
        if len(cur) >= 24 and c == 0x2E:
            # A legal line break: the next line starts with `.` and is dot-stuffed on the
            # wire, which is the transport rule the client must undo first.
            lines.append(bytes(cur))
            cur = bytearray()
        if escaped and len(cur) >= 12:
            # `=` at column zero is a data escape, not a control line.
            lines.append(bytes(cur))
            cur = bytearray()
        cur += encoded[i:i + step]
        i += step
        if len(cur) >= wrap:
            lines.append(bytes(cur))
            cur = bytearray()
    if cur:
        lines.append(bytes(cur))
    return lines


def make_payload():
    """Deterministic bytes with every value, CR/LF/NUL/'=' and a byte that encodes to `.`.
    The marker sequence at regular intervals is what puts escapes at line boundaries."""
    out = bytearray()
    i = 0
    while i < 12000:
        out.append((i * 37 + 11) & 0xFF)
        if i % 97 == 0:
            out += b"\x04=\x00\x0a\x0d."
        i += 1
    return bytes(out)


def encode_part(payload, begin, end, part_no, total_parts, total, name, first):
    chunk = payload[begin - 1:end]
    crc = crc32(chunk)
    lines = []
    if first:
        lines.append(f"=ybegin part={part_no} total={total_parts} line=128 size={total} name={name}".encode())
    lines.append(f"=ypart begin={begin} end={end}".encode())
    lines.extend(yenc_lines(chunk))
    whole = crc32(payload) if first else crc32(payload)
    lines.append(f"=yend size={len(chunk)} part={part_no} pcrc32={crc:08x} crc32={whole:08x}".encode())
    return lines, crc


def build_fixture():
    payload = make_payload()
    PAYLOAD = payload
    name = "payload.bin"
    sizes = [901, 2048, 733, 1501, 4096, 999, 1200, 512]
    if sum(sizes) != len(payload):
        # Last part takes the remainder; the fixture must stay deterministic.
        sizes = sizes[:-1] + [len(payload) - sum(sizes[:-1])]
    segment_ids = []
    pos = 1
    for idx, size in enumerate(sizes, start=1):
        end = pos + size - 1
        mid = f"part{idx}@baria2.test"
        if idx == 3:
            # Entity exercise: the NZB writes this as `part3&amp;x`, the provider knows it
            # under the decoded name.
            mid = "part3&x@baria2.test"
        segment_ids.append((mid, size, pos, end, idx))
        pos = end + 1
    for mid, size, begin, end, idx in segment_ids:
        lines, crc = encode_part(payload, begin, end, idx, len(segment_ids), len(payload), name, idx == 1)
        ARTICLES[mid] = lines
        PARTS.append((mid, size, crc))
    write_nzbs(segment_ids, name, payload)
    with open(ARGS.expect_out, "wb") as f:
        f.write(payload)


def write_nzbs(segments, name, payload):
    subject = "baria2 B-38 fixture &amp; escapes &lt;ok&gt;"
    body = [
        '<?xml version="1.0" encoding="iso-8859-1"?>',
        '<!DOCTYPE nzb PUBLIC "-//newzBin//DTD NZB 1.1//EN" "http://www.newzbin.com/DTD/nzb/nzb-1.1.dtd">',
        '<nzb xmlns="http://www.newzbin.com/DTD/2003/nzb">',
        f'  <file poster="fixture &amp; baria2" date="1700000000" subject="{subject}">',
        '    <groups>',
        '      <group>alt.binaries.test</group>',
        '    </groups>',
        '    <segments>',
    ]
    for mid, size, begin, end, idx in segments:
        wire = mid.replace("&", "&amp;")
        body.append(f'      <segment bytes="{size}" number="{idx}">{wire}</segment>')
    body += ['    </segments>', '  </file>', '</nzb>', '']
    with open(ARGS.nzb_out, "w", encoding="utf-8") as f:
        f.write("\n".join(body))
    missing = [
        '<?xml version="1.0" encoding="iso-8859-1"?>',
        '<nzb xmlns="http://www.newzbin.com/DTD/2003/nzb">',
        '  <file poster="fixture" date="1700000000" subject="missing article">',
        '    <groups><group>alt.binaries.test</group></groups>',
        '    <segments>',
        '      <segment bytes="1000" number="1">missing@baria2.test</segment>',
        '    </segments>',
        '  </file>',
        '</nzb>',
        '',
    ]
    with open(ARGS.nzb_missing_out, "w", encoding="utf-8") as f:
        f.write("\n".join(missing))
    # A second index over the same articles with one 430 in the middle: pipelining must keep
    # the stream in sync and the other articles must still land at their own offsets. The
    # sizes come from the real parts, so the offsets are the true ones.
    with open(ARGS.nzb_pipelined_out, "w", encoding="utf-8") as f:
        rows = [
            '<?xml version="1.0" encoding="iso-8859-1"?>',
            '<nzb xmlns="http://www.newzbin.com/DTD/2003/nzb">',
            '  <file poster="fixture" date="1700000000" subject="pipelined with a missing part">',
            '    <groups><group>alt.binaries.test</group></groups>',
            '    <segments>',
        ]
        for (mid, size, begin, end, idx), part in zip(segments, PARTS):
            # Part 4 is the one the provider does not carry: same declared size, so the
            # offsets still add up to the payload and the hole is a plain zero region.
            if idx == 4:
                rows.append(f'      <segment bytes="{part[1]}" number="4">hole@baria2.test</segment>')
            else:
                rows.append(f'      <segment bytes="{part[1]}" number="{idx}">{mid.replace("&", "&amp;")}</segment>')
        rows += ['    </segments>', '  </file>', '</nzb>', '']
        f.write("\n".join(rows))
    # Something that ends in .nzb but is not an NZB at all: the client must say exit 2.
    with open(ARGS.nzb_broken_out, "w", encoding="utf-8") as f:
        f.write("this is not an nzb\n")


class Handler(socketserver.StreamRequestHandler):
    rbufsize = 0

    def setup(self):
        super().setup()
        self.authenticated = False
        self.pending = b""
        self.dead = False
        with LOCK:
            STATS["connections"] += 1
            STATS["active"] += 1
            STATS["max_active"] = max(STATS["max_active"], STATS["active"])
        stats_write()
        if ARGS.starttls:
            self.__setup_starttls()

    def __setup_starttls(self):
        """RFC 4642: greeting and the STARTTLS reply travel in the clear on the socket that
        then becomes the TLS record layer. `--refuse-starttls` answers 454/500 instead and
        closes, which is the failure the client must report as exit 6."""
        self.send("200 baria2 B-38 fixture ready")
        line = self.read_command()
        if line is None:
            self.dead = True
            return
        if line.strip().upper() != "STARTTLS":
            self.send("500 command not recognized")
            self.dead = True
            return
        if ARGS.refuse_starttls:
            self.send(f"{ARGS.refuse_starttls} STARTTLS not available")
            self.dead = True
            return
        with LOCK:
            STATS["starttls"] += 1
        stats_write()
        self.send("382 Continue with TLS negotiation")
        self.connection = self.server.ctx.wrap_socket(self.connection, server_side=True)

    def finish(self):
        with LOCK:
            STATS["active"] -= 1
        stats_write()
        super().finish()

    def send(self, text):
        self.connection.sendall(text.encode() + NL)

    def fill(self):
        while b"\n" not in self.pending:
            chunk = self.connection.recv(65536)
            if not chunk:
                return False
            self.pending += chunk
        return True

    def drain_extra(self):
        """Collect whatever the client already wrote into `pending` without blocking on a
        quiet socket: this is what makes a pipelined batch visible as such."""
        sock = self.connection
        deadline = time.monotonic() + PIPELINE_WINDOW
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                break
            ready, _, _ = select.select([sock], [], [], left)
            if not ready:
                break
            chunk = sock.recv(65536)
            if not chunk:
                break
            self.pending += chunk

    def read_command(self):
        if not self.fill():
            return None
        i = self.pending.find(b"\n")
        line = self.pending[:i]
        self.pending = self.pending[i + 1:]
        if line.endswith(b"\r"):
            line = line[:-1]
        return line.decode("utf-8", "replace")

    def note_pipeline(self):
        """`pipelined_max` = BODY commands already outstanding (this one included) when the
        next command arrived."""
        queued = 0
        for line in self.pending.split(b"\n"):
            if line.strip().upper().startswith(b"BODY "):
                queued += 1
        with LOCK:
            STATS["pipelined_max"] = max(STATS["pipelined_max"], 1 + queued)
            STATS["commands"] += 1
        stats_write()

    def handle(self):
        if self.dead:
            return
        if not ARGS.starttls:
            self.send("200 baria2 B-38 fixture ready")
        while True:
            command = self.read_command()
            if command is None:
                return
            if command == "":
                continue
            upper = command.upper()
            if upper.startswith("BODY "):
                self.drain_extra()
                self.note_pipeline()
            if upper.startswith("AUTHINFO USER "):
                user = command[len("AUTHINFO USER "):]
                if user == ARGS.user:
                    self.send("381 password required")
                else:
                    with LOCK:
                        STATS["auth_failures"] += 1
                    stats_write()
                    self.send("481 authentication failed")
            elif upper.startswith("AUTHINFO PASS "):
                password = command[len("AUTHINFO PASS "):]
                if password == ARGS.password:
                    self.authenticated = True
                    self.send("281 authentication accepted")
                else:
                    with LOCK:
                        STATS["auth_failures"] += 1
                    stats_write()
                    self.send("481 authentication failed")
            elif upper.startswith("BODY "):
                mid = command[len("BODY "):].strip()
                if ARGS.user and not getattr(self, "authenticated", False):
                    # A provider may require auth before BODY; the client always sends it.
                    self.send("480 authentication required")
                    continue
                with LOCK:
                    STATS["bodies"] += 1
                    STATS["bodies_by_id"][mid] = STATS["bodies_by_id"].get(mid, 0) + 1
                stats_write()
                if mid not in ARTICLES or mid == ARGS.hide_id:
                    # --hide-id makes this provider the "does not carry it" member of a
                    # failover pair while it still serves everything else.
                    with LOCK:
                        STATS["missing_bodies"] += 1
                    stats_write()
                    self.send("430 no such article")
                    continue
                if ARGS.drop_id == mid and mid not in DROP_SEEN:
                    DROP_SEEN.add(mid)
                    with LOCK:
                        STATS["drops"] += 1
                    stats_write()
                    # 222, then a deliberately truncated article, then close: the client
                    # must keep the completed parts and checkpoint a resumable sidecar.
                    self.send(f"222 0 <{mid}>")
                    lines = ARTICLES[mid]
                    budget = ARGS.drop_after
                    for line in lines:
                        if budget <= 0:
                            break
                        take = line[:budget]
                        self.connection.sendall(take + NL)
                        budget -= len(line)
                    return
                self.send(f"222 0 <{mid}>")
                for line in ARTICLES[mid]:
                    if line.startswith(b"."):
                        line = b"." + line
                        with LOCK:
                            STATS["dot_stuffed_lines"] += 1
                    self.connection.sendall(line + NL)
                self.connection.sendall(b"." + NL)
            elif upper == "QUIT":
                self.send("205 closing connection")
                return
            elif upper.startswith("AUTHINFO"):
                self.send("501 unsupported AUTHINFO form")
            elif upper == "STARTTLS":
                # Only meaningful on a plain listener that was not started with --starttls.
                self.send("500 STARTTLS not configured in this fixture mode")
            else:
                self.send("500 command not recognized")


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, addr, handler, ctx, mode):
        self.ctx = ctx
        self.mode = mode
        super().__init__(addr, handler)

    def get_request(self):
        sock, addr = super().get_request()
        if self.mode == "tls":
            return self.ctx.wrap_socket(sock, server_side=True), addr
        return sock, addr


class NzbHTTP(BaseHTTPRequestHandler):
    """Serves the generated NZBs so `--nzb=http://.../good.nzb` exercises the HTTP plumbing:
    Basic auth when the fixture was given credentials, a 404 and one redirect."""

    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def do_GET(self):
        with LOCK:
            STATS["http_requests"] += 1
        stats_write()
        if ARGS.http_user or ARGS.http_password:
            want = "Basic " + base64.b64encode(
                f"{ARGS.http_user}:{ARGS.http_password}".encode()).decode()
            if self.headers.get("Authorization") != want:
                with LOCK:
                    STATS["http_401"] += 1
                stats_write()
                self.send_response(401)
                self.send_header("WWW-Authenticate", 'Basic realm="baria2"')
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
        name = self.path.lstrip("/").split("?")[0]
        if name == "redirect.nzb":
            self.send_response(302)
            self.send_header("Location", "/good.nzb")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        files = {"good.nzb": ARGS.nzb_out, "broken.nzb": ARGS.nzb_broken_out}
        if name not in files:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        with open(files[name], "rb") as f:
            data = f.read()
        self.send_response(200)
        self.send_header("Content-Type", "application/x-nzb")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


class TlsHTTPServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, addr, handler, ctx):
        self.ctx = ctx
        super().__init__(addr, handler)

    def get_request(self):
        sock, addr = super().get_request()
        return self.ctx.wrap_socket(sock, server_side=True), addr


def main():
    global ARGS
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--cert", required=True)
    ap.add_argument("--key", required=True)
    ap.add_argument("--user", default="")
    ap.add_argument("--pass", dest="password", default="")
    ap.add_argument("--nzb-out", required=True)
    ap.add_argument("--nzb-missing-out", required=True)
    ap.add_argument("--nzb-pipelined-out", required=True)
    ap.add_argument("--nzb-broken-out", required=True)
    ap.add_argument("--expect-out", required=True)
    ap.add_argument("--stats-out", required=True)
    ap.add_argument("--drop-id", default="")
    ap.add_argument("--hide-id", default="")
    ap.add_argument("--drop-after", type=int, default=0)
    ap.add_argument("--starttls", action="store_true")
    ap.add_argument("--refuse-starttls", default="")
    ap.add_argument("--http-port", type=int, default=0)
    ap.add_argument("--https-port", type=int, default=0)
    ap.add_argument("--http-user", default="")
    ap.add_argument("--http-pass", dest="http_password", default="")
    ARGS = ap.parse_args()
    build_fixture()
    stats_write()
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(ARGS.cert, ARGS.key)
    mode = "starttls" if ARGS.starttls else "tls"
    server = Server((ARGS.host, ARGS.port), Handler, ctx, mode)
    if ARGS.http_port:
        httpd = ThreadingHTTPServer((ARGS.host, ARGS.http_port), NzbHTTP)
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
    if ARGS.https_port:
        httpsd = TlsHTTPServer((ARGS.host, ARGS.https_port), NzbHTTP, ctx)
        threading.Thread(target=httpsd.serve_forever, daemon=True).start()
    server.serve_forever()


if __name__ == "__main__":
    main()
