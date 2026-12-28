#!/usr/bin/env python3
"""Minimal BitTorrent seeder + HTTP tracker, for testing baria2 end to end.

Creates a synthetic payload, publishes it as a single-file torrent, announces the
seeder through a tiny HTTP tracker, and speaks the peer wire protocol (handshake,
bitfield, unchoke, request/piece). Everything is deterministic: the test compares the
downloaded file's SHA-256 with the source.

Usage:
  python3 torrent_seed.py --payload out.bin --torrent out.torrent \
      [--size 1048576] [--piece 32768] [--tracker-port 49100] [--peer-port 49101]
Prints the two URLs when ready.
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
PEER_ID = b"-PY0001-012345678901"
INFO_BYTES = b""
INFO_HASH = b""
# B-36: the metainfo this process also serves over HTTP, so a downloader can fetch and follow
# it exactly as it would arrive from a mirror.
TORRENT_BYTES = b""
DHT_ID = b"\x11" * 20
PROTOCOL_ID = 0x41727101980
CONNECTION_ID = 0x1122334455667788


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
        out = b"d"
        for k in sorted(v):
            out += bencode(k) + bencode(v[k])
        return out + b"e"
    raise TypeError(type(v))


def parse_bencode(b, i=0):
    c = b[i:i+1]
    if c == b"i":
        j = b.index(b"e", i)
        return int(b[i+1:j]), j + 1
    if c == b"l":
        i += 1
        out = []
        while b[i:i+1] != b"e":
            v, i = parse(b, i)
            out.append(v)
        return out, i + 1
    if c == b"d":
        i += 1
        out = {}
        while b[i:i+1] != b"e":
            k, i = parse_bencode(b, i)
            v, i = parse_bencode(b, i)
            out[k] = v
        return out, i + 1
    j = b.index(b":", i)
    n = int(b[i:j])
    return b[j+1:j+1+n], j+1+n


def parse(b, i=0):
    return parse_bencode(b, i)


def dht_responder(sock):
    """Answers get_peers/find_node with the seeder's own peer address."""
    compact_peer = socket.inet_aton("127.0.0.1") + struct.pack(">H", ARGS.peer_port)
    compact_node = DHT_ID + socket.inet_aton("127.0.0.1") + struct.pack(">H", ARGS.dht_port)
    while True:
        try:
            data, addr = sock.recvfrom(4096)
        except OSError:
            return
        try:
            req, _ = parse_bencode(data)
        except Exception:
            continue
        if req.get(b"y") != b"q":
            continue
        tx = req.get(b"t", b"aa")
        q = req.get(b"q")
        sys.stderr.write("dht query: %s\n" % (q,))
        sys.stderr.flush()
        if q == b"get_peers":
            # a token is what lets the client announce itself back to us
            body = (b"d1:rd2:id20:" + DHT_ID + b"5:nodes26:" + compact_node +
                    b"5:token4:tokn" + b"6:valuesl6:" + compact_peer + b"e" +
                    b"e1:t" + str(len(tx)).encode() + b":" + tx + b"1:y1:re")
        elif q == b"announce_peer":
            args = req.get(b"a", {})
            ih = args.get(b"info_hash", b"")
            prt = args.get(b"port", 0)
            tok = args.get(b"token", b"")
            if tok == b"tokn":
                sys.stderr.write("announce_peer accepted: %s port=%d\n" % (ih.hex(), prt))
                sys.stderr.flush()
                body = (b"d1:rd2:id20:" + DHT_ID + b"e1:t" + str(len(tx)).encode() +
                        b":" + tx + b"1:y1:re")
            else:
                body = (b"d1:ed2:t" + str(len(tx)).encode() + b":" + tx +
                        b"1:y1:ee")
        elif q == b"find_node":
            body = (b"d1:rd2:id20:" + DHT_ID + b"5:nodes26:" + compact_node + b"e1:t" +
                    str(len(tx)).encode() + b":" + tx + b"1:y1:re")
        else:
            body = b"d1:rd2:id20:" + DHT_ID + b"e1:t" + str(len(tx)).encode() + b":" + tx + b"1:y1:re"
        try:
            sock.sendto(body, addr)
        except OSError:
            pass


def udp_tracker_responder(sock):
    """BEP 15: answer connect with a connection id, then announce with the seeder's address."""
    compact_peer = socket.inet_aton("127.0.0.1") + struct.pack(">H", ARGS.peer_port)
    while True:
        try:
            data, addr = sock.recvfrom(2048)
        except OSError:
            return
        if len(data) >= 16 and struct.unpack(">Q", data[0:8])[0] == PROTOCOL_ID:
            action, tx = struct.unpack(">II", data[8:16])
            if action == 0:
                sock.sendto(struct.pack(">IIQ", 0, tx, CONNECTION_ID), addr)
            continue
        if len(data) >= 98:
            conn, action, tx = struct.unpack(">QII", data[0:16])
            if action == 1 and conn == CONNECTION_ID:
                body = struct.pack(">IIIII", 1, tx, 60, 0, 1) + compact_peer
                sock.sendto(body, addr)


def make_torrent(name, data, piece_len, announce, multi=False):
    global PIECES
    PIECES = [hashlib.sha1(data[i:i + piece_len]).digest()
              for i in range(0, len(data), piece_len)]
    info = {
        "name": name,
        "piece length": piece_len,
        "pieces": b"".join(PIECES),
    }
    if multi:
        # three files whose boundaries deliberately straddle piece edges
        cut1 = len(data) // 3
        cut2 = 2 * len(data) // 3
        info["files"] = [
            {"length": cut1, "path": ["part1.bin"]},
            {"length": cut2 - cut1, "path": ["sub", "part2.bin"]},
            {"length": len(data) - cut2, "path": ["part3.bin"]},
        ]
    else:
        info["length"] = len(data)
    meta = {"announce": announce, "info": info}
    return bencode(meta), hashlib.sha1(bencode(info)).digest()


class Tracker(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def torrent_reply(self, content_type, with_type):
        body = TORRENT_BYTES
        self.send_response(200)
        if with_type:
            self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        return body

    def announce_body(self):
        # compact peers: 4 bytes IP + 2 bytes port
        peers = socket.inet_aton("127.0.0.1") + struct.pack(">H", ARGS.peer_port)
        return bencode({"interval": 60, "peers": peers, "complete": 1, "incomplete": 0})

    def do_HEAD(self):
        # B-36: the downloader probes with HEAD, and no Accept-Ranges is announced, so the body
        # is fetched over a single connection.
        path = self.path
        if path.startswith("/x.torrent") or path.startswith("/served/"):
            body = TORRENT_BYTES
            self.send_response(200)
            self.send_header("Content-Type", "application/x-bittorrent")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            return
        if path.startswith("/bare/"):
            body = TORRENT_BYTES
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            return
        body = self.announce_body()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()

    def do_GET(self):
        # B-36: the metainfo a `baria2 http://…` run must follow. /x.torrent names the file in
        # the URL, /served/ relies on Content-Type alone and /bare/ sends no Content-Type at all,
        # so the body's own `d8:announce` is the only hint.
        path = self.path
        if path.startswith("/x.torrent") or path.startswith("/served/"):
            body = self.torrent_reply("application/x-bittorrent", True)
            self.wfile.write(body)
            return
        if path.startswith("/bare/"):
            body = self.torrent_reply("", False)
            self.wfile.write(body)
            return
        body = self.announce_body()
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


def serve_peer(conn):
    try:
        hello = recv_exact(conn, 68)
        info_hash = hello[28:48]
        conn.sendall(b"\x13BitTorrent protocol" + b"\x00" * 8 + info_hash + PEER_ID)
        npieces = len(PIECES)
        bits = bytearray((npieces + 7) // 8)
        for i in range(npieces):
            bits[i // 8] |= 0x80 >> (i % 8)
        conn.sendall(struct.pack(">I", len(bits) + 1) + b"\x05" + bytes(bits))
        conn.sendall(struct.pack(">I", 1) + b"\x01")  # unchoke
        while True:
            head = recv_exact(conn, 4)
            ln = struct.unpack(">I", head)[0]
            if ln == 0:
                continue
            msg = recv_exact(conn, ln)
            mid = msg[0]
            if mid == 6:  # request
                index, begin, length = struct.unpack(">III", msg[1:13])
                if ARGS.request_log:
                    # One line per request, in arrival order: the suite reads this to prove
                    # which pieces a leecher asked for first (B-31).
                    with open(ARGS.request_log, "a") as log:
                        log.write("%d\n" % index)
                start = index * PIECE_LEN + begin
                block = bytearray(PAYLOAD[start:start + length])
                if ARGS.corrupt >= 0 and index == ARGS.corrupt and len(block) > 0:
                    block[0] ^= 0xFF   # one flipped byte: SHA-1 must reject the piece
                block = bytes(block)
                conn.sendall(struct.pack(">I", 9 + len(block)) + b"\x07" +
                             struct.pack(">II", index, begin) + block)
            elif mid == 20:  # extended (BEP 10)
                if len(msg) < 2:
                    continue
                ext = msg[1]
                if ext == 0:  # extended handshake: announce ut_metadata
                    body = b"d1:md11:ut_metadatai1ee13:metadata_sizei%dee" % len(INFO_BYTES)
                    out = b"\x00" + body
                    conn.sendall(struct.pack(">I", 1 + len(out)) + b"\x14" + out)
                elif ext == 1:  # ut_metadata
                    req, _ = parse_bencode(msg[2:])
                    if req.get(b"msg_type") == 0:
                        piece = req.get(b"piece", 0)
                        chunk = INFO_BYTES[piece * 16384:(piece + 1) * 16384]
                        body = (b"d8:msg_typei1e5:piecei%de10:total_sizei%dee"
                                % (piece, len(INFO_BYTES))) + chunk
                        out = b"\x01" + body
                        conn.sendall(struct.pack(">I", 1 + len(out)) + b"\x14" + out)
            elif mid == 2:  # interested: already unchoked
                conn.sendall(struct.pack(">I", 1) + b"\x01")
            elif mid == 8:  # cancel
                pass
    except (ConnectionError, OSError):
        pass
    finally:
        try:
            conn.close()
        except OSError:
            pass


def peer_listener(srv):
    while True:
        try:
            conn, _ = srv.accept()
        except OSError:
            return
        threading.Thread(target=serve_peer, args=(conn,), daemon=True).start()


def main():
    global ARGS, PAYLOAD, PIECE_LEN
    ap = argparse.ArgumentParser()
    ap.add_argument("--payload", required=True)
    ap.add_argument("--torrent", required=True)
    ap.add_argument("--size", type=int, default=1048576)
    ap.add_argument("--piece", type=int, default=32768)
    ap.add_argument("--tracker-port", type=int, default=49100)
    ap.add_argument("--peer-port", type=int, default=49101)
    ap.add_argument("--multi", action="store_true", help="publish a 3-file torrent")
    ap.add_argument("--corrupt", type=int, default=-1, help="serve this piece index corrupted")
    ap.add_argument("--dht-port", type=int, default=0, help="answer DHT get_peers on this UDP port")
    ap.add_argument("--udp-tracker-port", type=int, default=0, help="answer BEP 15 announces on this UDP port")
    ap.add_argument("--announce-udp", action="store_true", help="publish a udp:// announce URL")
    ap.add_argument("--request-log", default="", help="append every requested piece index to this file")
    ARGS = ap.parse_args()
    PIECE_LEN = ARGS.piece

    # deterministic payload
    seed = b"baria2-torrent-payload"
    out = bytearray()
    while len(out) < ARGS.size:
        out += hashlib.sha256(seed + len(out).to_bytes(8, "big")).digest() * 8
    PAYLOAD = bytes(out[:ARGS.size])
    with open(ARGS.payload, "wb") as f:
        f.write(PAYLOAD)

    if ARGS.announce_udp:
        announce = f"udp://127.0.0.1:{ARGS.udp_tracker_port}"
    else:
        announce = f"http://127.0.0.1:{ARGS.tracker_port}/announce"
    blob, info_hash = make_torrent(os.path.basename(ARGS.payload), PAYLOAD, PIECE_LEN,
                                    announce, ARGS.multi)
    global INFO_BYTES, INFO_HASH, TORRENT_BYTES
    INFO_HASH = info_hash
    TORRENT_BYTES = blob
    # keep the info dict bytes so ut_metadata can serve them
    root, _ = parse_bencode(blob)
    INFO_BYTES = bencode(root[b"info"])
    with open(ARGS.torrent, "wb") as f:
        f.write(blob)

    tracker = ThreadingHTTPServer(("127.0.0.1", ARGS.tracker_port), Tracker)
    tracker.daemon_threads = True
    threading.Thread(target=tracker.serve_forever, daemon=True).start()

    psock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    psock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    psock.bind(("127.0.0.1", ARGS.peer_port))
    psock.listen(16)
    threading.Thread(target=peer_listener, args=(psock,), daemon=True).start()

    if ARGS.udp_tracker_port:
        usock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        usock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        usock.bind(("127.0.0.1", ARGS.udp_tracker_port))
        threading.Thread(target=udp_tracker_responder, args=(usock,), daemon=True).start()

    if ARGS.dht_port:
        dsock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        dsock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        dsock.bind(("127.0.0.1", ARGS.dht_port))
        threading.Thread(target=dht_responder, args=(dsock,), daemon=True).start()

    sys.stderr.write(f"magnet: magnet:?xt=urn:btih:{info_hash.hex()}&dn={os.path.basename(ARGS.payload)}&tr={announce}\n")
    sys.stderr.write(f"seed: tracker={announce} peer=127.0.0.1:{ARGS.peer_port} "
                     f"size={len(PAYLOAD)} pieces={len(PIECES)} "
                     f"infohash={info_hash.hex()}\n")
    sys.stderr.flush()
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
