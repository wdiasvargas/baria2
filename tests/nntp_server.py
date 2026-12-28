#!/usr/bin/env python3
"""Deterministic NNTP-over-TLS fixture for baria2's NZB path (B-38).

One provider, one file, fixed parts. The payload is generated here and every article is
yEnc-encoded by this script, so the client's output can be compared byte-for-byte against
`--expect-out`. What the fixture deliberately exercises:

  * implicit TLS (the suite's RSA test certificate; Blood speaks TLS 1.3 only),
  * RFC 4643 AUTHINFO USER/PASS (a wrong password gets 481),
  * BODY by Message-ID with persistent connections (one greeting per connection),
  * dot-stuffing on the wire and yEnc `=` escapes, including a data line that starts with
    `.` and one that starts with `=`,
  * a 430 for an article the NZB names but the server does not store,
  * a first-request truncation for the resume test (`--drop-id` / `--drop-after`),
  * a JSON connection counter (`--stats-out`) so a test can prove the pool size.

Usage:
  python3 nntp_server.py --port P --cert srv.pem --key srv.key --user u --pass p \
      --nzb-out good.nzb --nzb-missing-out missing.nzb --expect-out expected.bin \
      --stats-out stats.json [--drop-id ID --drop-after BYTES]
"""
import argparse
import json
import socket
import ssl
import socketserver
import threading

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
}
ARTICLES = {}          # message-id -> already dot-stuffed article lines
PAYLOAD = b""
PARTS = []             # (id, bytes, crc32)
DROP_SEEN = set()
NL = b"\r\n"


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


class Handler(socketserver.StreamRequestHandler):
    def setup(self):
        super().setup()
        self.authenticated = False
        with LOCK:
            STATS["connections"] += 1
            STATS["active"] += 1
            STATS["max_active"] = max(STATS["max_active"], STATS["active"])
        stats_write()

    def finish(self):
        with LOCK:
            STATS["active"] -= 1
        stats_write()
        super().finish()

    def read_command(self):
        raw = self.rfile.readline(65536)
        if not raw:
            return None
        if raw.endswith(NL):
            raw = raw[:-2]
        elif raw.endswith(b"\n"):
            raw = raw[:-1]
        return raw.decode("utf-8", "replace")

    def send(self, text):
        self.wfile.write(text.encode() + NL)

    def handle(self):
        self.send("200 baria2 B-38 fixture ready")
        while True:
            command = self.read_command()
            if command is None:
                return
            if command == "":
                continue
            upper = command.upper()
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
                if mid not in ARTICLES:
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
                        self.wfile.write(take + NL)
                        budget -= len(line)
                    return
                self.send(f"222 0 <{mid}>")
                for line in ARTICLES[mid]:
                    if line.startswith(b"."):
                        line = b"." + line
                        with LOCK:
                            STATS["dot_stuffed_lines"] += 1
                    self.wfile.write(line + NL)
                self.wfile.write(b"." + NL)
            elif upper == "QUIT":
                self.send("205 closing connection")
                return
            elif upper.startswith("AUTHINFO"):
                self.send("501 unsupported AUTHINFO form")
            else:
                self.send("500 command not recognized")


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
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
    ap.add_argument("--expect-out", required=True)
    ap.add_argument("--stats-out", required=True)
    ap.add_argument("--drop-id", default="")
    ap.add_argument("--drop-after", type=int, default=0)
    ARGS = ap.parse_args()
    build_fixture()
    stats_write()
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(ARGS.cert, ARGS.key)
    server = Server((ARGS.host, ARGS.port), Handler, ctx)
    server.serve_forever()


if __name__ == "__main__":
    main()
