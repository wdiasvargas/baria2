#!/usr/bin/env python3
"""Minimal BitTorrent leecher used to verify that baria2 can seed.

Connects to a peer, handshakes, waits for unchoke, requests every block of every piece
advertised in the bitfield, reassembles the payload and checks it against the torrent's
piece hashes. Prints the SHA-256 of what it got.

Usage: torrent_leech.py --torrent f.torrent --port 6881 --out payload.bin
"""
import argparse
import hashlib
import socket
import struct
import sys

PEER_ID = b"-LE0001-012345678901"
BLOCK = 16384


def parse(b, i=0):
    c = b[i:i + 1]
    if c == b"i":
        j = b.index(b"e", i)
        return int(b[i + 1:j]), j + 1
    if c == b"l":
        i += 1
        out = []
        while b[i:i + 1] != b"e":
            v, i = parse(b, i)
            out.append(v)
        return out, i + 1
    if c == b"d":
        i += 1
        out = {}
        while b[i:i + 1] != b"e":
            k, i = parse(b, i)
            v, i = parse(b, i)
            out[k] = v
        return out, i + 1
    j = b.index(b":", i)
    n = int(b[i:j])
    return b[j + 1:j + 1 + n], j + 1 + n


def bencode(v):
    if isinstance(v, int):
        return b"i%de" % v
    if isinstance(v, bytes):
        return b"%d:%s" % (len(v), v)
    if isinstance(v, dict):
        return b"d" + b"".join(bencode(k) + bencode(v[k]) for k in sorted(v)) + b"e"
    if isinstance(v, list):
        return b"l" + b"".join(bencode(x) for x in v) + b"e"
    raise TypeError(type(v))


def recv_exact(sock, n):
    out = b""
    while len(out) < n:
        chunk = sock.recv(n - len(out))
        if not chunk:
            raise ConnectionError("peer closed")
        out += chunk
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--torrent", required=True)
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--out", required=True)
    ap.add_argument("--timeout", type=float, default=30.0)
    ap.add_argument("--limit-bytes", type=int, default=0,
                    help="stop once this many payload bytes arrived (0 = the whole torrent); "
                         "prints 'received=N' and exits 0, also when the peer closes first")
    a = ap.parse_args()

    raw = open(a.torrent, "rb").read()
    root, _ = parse(raw)
    info = root[b"info"]
    info_hash = hashlib.sha1(bencode(info)).digest()
    piece_len = info.get(b"piece length") or info.get(b"piece_length")
    pieces = info[b"pieces"]
    npieces = len(pieces) // 20
    length = info[b"length"] if b"length" in info else sum(f[b"length"] for f in info[b"files"])

    sock = socket.create_connection((a.host, a.port), timeout=a.timeout)
    sock.sendall(b"\x13BitTorrent protocol" + b"\x00" * 8 + info_hash + PEER_ID)
    hello = recv_exact(sock, 68)
    if hello[28:48] != info_hash:
        print("handshake returned the wrong info hash", file=sys.stderr)
        return 3

    data = bytearray(length)
    got_pieces = 0
    unchoked = False
    heard_bitfield = False
    msgs = 0

    sock.sendall(struct.pack(">I", 1) + b"\x02")  # interested

    while got_pieces < npieces and msgs < 20000:
        msgs += 1
        head = recv_exact(sock, 4)
        ln = struct.unpack(">I", head)[0]
        if ln == 0:
            continue
        body = recv_exact(sock, ln)
        mid = body[0]
        if mid == 5:  # bitfield
            heard_bitfield = True
            continue
        if mid == 1:  # unchoke
            unchoked = True
            break
        if mid == 0:
            print("peer choked us", file=sys.stderr)
            return 4

    if not unchoked:
        print("never unchoked (bitfield=%s)" % heard_bitfield, file=sys.stderr)
        return 5

    # Partial mode: pull until --limit-bytes arrived, or the seeder hangs up (a seeding policy
    # such as --seed-ratio may stop it mid-transfer). Reports what actually came through.
    if a.limit_bytes > 0:
        got = 0
        try:
            for index in range(npieces):
                plen = min(piece_len, length - index * piece_len)
                begin = 0
                while begin < plen:
                    want = min(BLOCK, plen - begin)
                    sock.sendall(struct.pack(">I", 13) + b"\x06" +
                                 struct.pack(">III", index, begin, want))
                    while True:
                        head = recv_exact(sock, 4)
                        ln = struct.unpack(">I", head)[0]
                        if ln == 0:
                            continue
                        body = recv_exact(sock, ln)
                        if body[0] != 7:
                            continue
                        idx, off = struct.unpack(">II", body[1:9])
                        block = body[9:]
                        if idx != index or off != begin:
                            continue
                        got += len(block)
                        break
                    begin += want
                    if got >= a.limit_bytes:
                        break
                if got >= a.limit_bytes:
                    break
        except OSError:
            pass
        try:
            sock.close()
        except OSError:
            pass
        print("received=%d" % got)
        return 0

    for index in range(npieces):
        plen = min(piece_len, length - index * piece_len)
        begin = 0
        while begin < plen:
            want = min(BLOCK, plen - begin)
            sock.sendall(struct.pack(">I", 13) + b"\x06" +
                         struct.pack(">III", index, begin, want))
            while True:
                head = recv_exact(sock, 4)
                ln = struct.unpack(">I", head)[0]
                if ln == 0:
                    continue
                body = recv_exact(sock, ln)
                if body[0] != 7:
                    continue
                idx, off = struct.unpack(">II", body[1:9])
                block = body[9:]
                if idx != index or off != begin:
                    continue
                data[index * piece_len + off:index * piece_len + off + len(block)] = block
                break
            begin += want
        piece = bytes(data[index * piece_len:index * piece_len + plen])
        if hashlib.sha1(piece).digest() != pieces[index * 20:index * 20 + 20]:
            print("piece %d failed its hash" % index, file=sys.stderr)
            return 6
        got_pieces += 1

    open(a.out, "wb").write(bytes(data))
    print(hashlib.sha256(bytes(data)).hexdigest())
    return 0 if got_pieces == npieces else 7


if __name__ == "__main__":
    sys.exit(main())
