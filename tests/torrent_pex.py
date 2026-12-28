#!/usr/bin/env python3
"""BitTorrent peer exchange fixture (BEP 11 `ut_pex`).

The tracker announces one peer ("A") that has no piece at all but speaks `ut_pex`: its
extended handshake declares the extension and its first `ut_pex` message names a second
peer ("B") which does hold the payload. A downloader that honours the extension reaches B
and finishes byte-exactly; one that does not (or runs with `--no-ut-pex`) is stuck at A and
never fetches a byte.

Every extended message either peer receives is appended to `--log`, one line each, so the
suite can assert what actually crossed the wire:

    A ext-handshake        A received our BEP 10 handshake
    A pex added=N          A received a ut_pex message naming N peers
    B ext-handshake        B received our BEP 10 handshake
    B pex added=N          B received a ut_pex message naming N peers

Usage:
  python3 torrent_pex.py --payload out.bin --torrent out.torrent \
      [--size 262144] [--piece 16384] --tracker-port N --pex-port N --data-port N \
      --log file [--announce pex|data]
Prints the tracker URL when ready.
"""
import argparse
import hashlib
import os
import socket
import struct
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ARGS = None
PAYLOAD = b""
PIECES = []
PIECE_LEN = 0
PEER_ID = b"-PY0002-012345678901"
INFO_HASH = b""
LOG_LOCK = threading.Lock()
# The message id we declare for ut_pex; the downloader must send us its own roster under it.
UT_PEX_ID = 3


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
    raise TypeError(type(v))


def parse_bencode(b, i=0):
    c = b[i:i + 1]
    if c == b"i":
        j = b.index(b"e", i)
        return int(b[i + 1:j]), j + 1
    if c == b"l":
        i += 1
        out = []
        while b[i:i + 1] != b"e":
            v, i = parse_bencode(b, i)
            out.append(v)
        return out, i + 1
    if c == b"d":
        i += 1
        out = {}
        while b[i:i + 1] != b"e":
            k, i = parse_bencode(b, i)
            v, i = parse_bencode(b, i)
            out[k] = v
        return out, i + 1
    j = b.index(b":", i)
    n = int(b[i:j])
    return b[j + 1:j + 1 + n], j + 1 + n


def log(line):
    with LOG_LOCK:
        with open(ARGS.log, "a") as f:
            f.write(line + "\n")
            f.flush()


def make_torrent(name, data, piece_len, announce):
    global PIECES
    PIECES = [hashlib.sha1(data[i:i + piece_len]).digest()
              for i in range(0, len(data), piece_len)]
    info = {"name": name, "piece length": piece_len, "pieces": b"".join(PIECES),
            "length": len(data)}
    blob = bencode({"announce": announce, "info": info})
    return blob, hashlib.sha1(bencode(info)).digest()


def announce_port():
    return ARGS.data_port if ARGS.announce == "data" else ARGS.pex_port


class Tracker(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def do_GET(self):
        peers = socket.inet_aton("127.0.0.1") + struct.pack(">H", announce_port())
        body = bencode({"interval": 60, "peers": peers, "complete": 1, "incomplete": 0})
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def recv_exact(sock, n):
    out = b""
    while len(out) < n:
        chunk = sock.recv(n - len(out))
        if not chunk:
            raise ConnectionError("closed")
        out += chunk
    return out


def send_msg(sock, payload):
    sock.sendall(struct.pack(">I", len(payload)) + payload)


def bitfield(full):
    bits = bytearray((len(PIECES) + 7) // 8)
    if full:
        for i in range(len(PIECES)):
            bits[i // 8] |= 0x80 >> (i % 8)
    return bytes(bits)


def ext_handshake():
    """`d1:md13:ut_pexi3ee13:metadata_sizei0ee` — declares ut_pex with our message id."""
    return b"d1:md6:ut_pexi%deee" % UT_PEX_ID


def pex_message(tag, port):
    """A ut_pex body: our message id, then one added peer with its flags byte."""
    compact = socket.inet_aton("127.0.0.1") + struct.pack(">H", port)
    return bytes([UT_PEX_ID]) + b"d5:added6:" + compact + b"7:added.f1:\x00e"


def serve(tag, conn, full, name_peer_port=0):
    try:
        hello = recv_exact(conn, 68)
        info_hash = hello[28:48]
        conn.sendall(b"\x13BitTorrent protocol" + b"\x00" * 8 + info_hash + PEER_ID)
        # The extended handshake and the roster come before the unchoke, like libtorrent,
        # so a downloader that stops reading at the unchoke still sees them.
        send_msg(conn, b"\x05" + bitfield(full))
        send_msg(conn, b"\x14\x00" + ext_handshake())
        if name_peer_port:
            send_msg(conn, b"\x14" + pex_message("A", name_peer_port))
        send_msg(conn, b"\x01")  # unchoke
        while True:
            head = recv_exact(conn, 4)
            ln = struct.unpack(">I", head)[0]
            if ln == 0:
                continue
            msg = recv_exact(conn, ln)
            mid = msg[0]
            if mid == 6:  # request
                index, begin, length = struct.unpack(">III", msg[1:13])
                if not full:
                    continue
                start = index * PIECE_LEN + begin
                block = PAYLOAD[start:start + length]
                send_msg(conn, b"\x07" + struct.pack(">II", index, begin) + block)
            elif mid == 20:  # BEP 10
                if len(msg) < 2:
                    continue
                sub = msg[1]
                if sub == 0:
                    log("%s ext-handshake" % tag)
                elif sub == UT_PEX_ID:
                    try:
                        req, _ = parse_bencode(msg[2:])
                        added = req.get(b"added", b"")
                        log("%s pex added=%d" % (tag, len(added) // 6))
                    except Exception:
                        log("%s pex unparseable" % tag)
            elif mid == 8:  # cancel
                continue
    except (ConnectionError, OSError):
        pass
    finally:
        try:
            conn.close()
        except OSError:
            pass


def listener(srv, tag, full, name_peer_port=0):
    while True:
        try:
            conn, _ = srv.accept()
        except OSError:
            return
        threading.Thread(target=serve, args=(tag, conn, full, name_peer_port),
                         daemon=True).start()


def bind(port):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", port))
    s.listen(16)
    return s


def main():
    global ARGS, PAYLOAD, PIECE_LEN, INFO_HASH
    ap = argparse.ArgumentParser()
    ap.add_argument("--payload", required=True)
    ap.add_argument("--torrent", required=True)
    ap.add_argument("--size", type=int, default=262144)
    ap.add_argument("--piece", type=int, default=16384)
    ap.add_argument("--tracker-port", type=int, required=True)
    ap.add_argument("--pex-port", type=int, required=True)
    ap.add_argument("--data-port", type=int, required=True)
    ap.add_argument("--log", required=True)
    ap.add_argument("--announce", choices=["pex", "data"], default="pex",
                    help="which peer the tracker announces (pex = the one that only names data)")
    ARGS = ap.parse_args()
    PIECE_LEN = ARGS.piece

    seed = b"baria2-pex-payload"
    out = bytearray()
    while len(out) < ARGS.size:
        out += hashlib.sha256(seed + len(out).to_bytes(8, "big")).digest() * 8
    PAYLOAD = bytes(out[:ARGS.size])
    with open(ARGS.payload, "wb") as f:
        f.write(PAYLOAD)

    announce = "http://127.0.0.1:%d/announce" % ARGS.tracker_port
    blob, INFO_HASH = make_torrent(os.path.basename(ARGS.payload), PAYLOAD, PIECE_LEN,
                                    announce)
    with open(ARGS.torrent, "wb") as f:
        f.write(blob)
    with open(ARGS.log, "w") as f:
        f.write("")

    tracker = ThreadingHTTPServer(("127.0.0.1", ARGS.tracker_port), Tracker)
    tracker.daemon_threads = True
    threading.Thread(target=tracker.serve_forever, daemon=True).start()

    pex_srv = bind(ARGS.pex_port)
    threading.Thread(target=listener, args=(pex_srv, "A", False, ARGS.data_port),
                     daemon=True).start()
    data_srv = bind(ARGS.data_port)
    threading.Thread(target=listener, args=(data_srv, "B", True), daemon=True).start()

    sys.stderr.write("pex: tracker=%s announce=%s pex=127.0.0.1:%d data=127.0.0.1:%d "
                     "infohash=%s\n" % (announce, ARGS.announce, ARGS.pex_port,
                                        ARGS.data_port, INFO_HASH.hex()))
    sys.stderr.flush()
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
