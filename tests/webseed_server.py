#!/usr/bin/env python3
"""HTTP webseed fixture (BEP 19): a torrent whose only source is an HTTP mirror.

Publishes a payload as a `.torrent` carrying a `url-list`, answers `/announce` with no peers
at all, serves the metainfo on `/x.torrent` (for the --follow-torrent path) and serves the
payload by byte range on `/file.bin`, counting every request in --request-log.

The options exist to make each promise observable: --corrupt-piece flips one byte inside a
piece's range, --no-range answers 200 with the whole file instead of 206, --relative
publishes a relative url-list (BEP 19 resolves it against the .torrent URL), --throttle-bps
paces the body so a Ctrl-C has something to interrupt, and --multi publishes two equal
files with piece-aligned boundaries so --select-file can be seen to skip one.

Usage:
  python3 webseed_server.py --payload out.bin --torrent out.torrent --port 49xxx \
      [--size 262144] [--piece 16384] [--relative] [--corrupt-piece K] [--no-range] \
      [--multi] [--throttle-bps N] [--request-log FILE]
Prints `webseed: ...` on stderr when ready.
"""
import argparse
import hashlib
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from torrent_seed import bencode

ARGS = None
DATA = b""
PIECES = []
PIECE_LEN = 16384
TORRENT = b""
LOG_LOCK = threading.Lock()


def payload(size):
    out = bytearray()
    n = 0
    while len(out) < size:
        out += hashlib.sha256(b"baria2-webseed-%d" % n).digest()
        n += 1
    return bytes(out[:size])


def piece_range(index):
    start = index * PIECE_LEN
    return start, min(start + PIECE_LEN, len(DATA))


def build():
    global DATA, PIECES, PIECE_LEN, TORRENT
    DATA = payload(ARGS.size)
    PIECE_LEN = ARGS.piece
    PIECES = [hashlib.sha1(DATA[i:i + PIECE_LEN]).digest()
              for i in range(0, len(DATA), PIECE_LEN)]
    info = {"name": "ws.bin", "piece length": PIECE_LEN, "pieces": b"".join(PIECES)}
    if ARGS.multi:
        half = len(DATA) // 2
        info["files"] = [{"length": half, "path": ["a.bin"]},
                         {"length": len(DATA) - half, "path": ["b.bin"]}]
    else:
        info["length"] = len(DATA)
    base = "http://127.0.0.1:%d/" % ARGS.port
    url_list = "file.bin" if ARGS.relative else base + "file.bin"
    TORRENT = bencode({"announce": base + "announce", "info": info, "url-list": url_list})


def log_request(start, end):
    if not ARGS.request_log:
        return
    with LOG_LOCK:
        with open(ARGS.request_log, "a") as fh:
            fh.write("file.bin %d %d\n" % (start, end))


def corrupt(slice_bytes, start):
    if ARGS.corrupt_piece < 0:
        return slice_bytes
    p0, p1 = piece_range(ARGS.corrupt_piece)
    if start < p1 and start + len(slice_bytes) > p0:
        at = max(p0, start) - start
        buf = bytearray(slice_bytes)
        buf[at] ^= 0xFF
        return bytes(buf)
    return slice_bytes


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def do_HEAD(self):
        self.send_response(200)
        self.send_header("Content-Length", str(len(DATA)))
        self.send_header("Accept-Ranges", "bytes")
        self.end_headers()

    def do_GET(self):
        path = self.path.split("?")[0]
        if path in ("/announce", "/announce.php"):
            body = bencode({"interval": 1800, "peers": b"", "complete": 0, "incomplete": 0})
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if path == "/x.torrent":
            self.send_response(200)
            self.send_header("Content-Type", "application/x-bittorrent")
            self.send_header("Content-Length", str(len(TORRENT)))
            self.end_headers()
            self.wfile.write(TORRENT)
            return
        if path != "/file.bin":
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        total = len(DATA)
        header = self.headers.get("Range", "")
        if ARGS.no_range or not header.startswith("bytes="):
            body = DATA
            self.send_response(200)
            self.send_header("Content-Length", str(total))
            self.end_headers()
            log_request(0, total - 1)
            self.write_body(body)
            return
        spec = header[len("bytes="):].split(",")[0].strip()
        try:
            first, last = spec.split("-")
            start = int(first) if first else 0
            end = int(last) if last else total - 1
        except ValueError:
            self.send_response(416)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        start = max(0, min(start, total - 1))
        end = max(start, min(end, total - 1))
        body = corrupt(DATA[start:end + 1], start)
        log_request(start, end)
        self.send_response(206)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Range", "bytes %d-%d/%d" % (start, end, total))
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.write_body(body)

    def write_body(self, body):
        step = 8192
        i = 0
        while i < len(body):
            chunk = body[i:i + step]
            self.wfile.write(chunk)
            self.wfile.flush()
            i += step
            if ARGS.throttle_bps > 0:
                time.sleep(len(chunk) / float(ARGS.throttle_bps))


def main():
    global ARGS
    ap = argparse.ArgumentParser()
    ap.add_argument("--payload", required=True)
    ap.add_argument("--torrent", required=True)
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--size", type=int, default=262144)
    ap.add_argument("--piece", type=int, default=16384)
    ap.add_argument("--relative", action="store_true")
    ap.add_argument("--multi", action="store_true")
    ap.add_argument("--corrupt-piece", type=int, default=-1)
    ap.add_argument("--no-range", action="store_true")
    ap.add_argument("--throttle-bps", type=int, default=0)
    ap.add_argument("--request-log", default="")
    ARGS = ap.parse_args()
    build()
    with open(ARGS.payload, "wb") as fh:
        fh.write(DATA)
    with open(ARGS.torrent, "wb") as fh:
        fh.write(TORRENT)
    if ARGS.request_log:
        open(ARGS.request_log, "w").close()
    srv = ThreadingHTTPServer(("127.0.0.1", ARGS.port), Handler)
    sys.stderr.write("webseed: http://127.0.0.1:%d/x.torrent torrent=%s payload=%s "
                     "size=%d pieces=%d url-list=%s\n"
                     % (ARGS.port, ARGS.torrent, ARGS.payload, len(DATA), len(PIECES),
                        "relative" if ARGS.relative else "absolute"))
    sys.stderr.flush()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
