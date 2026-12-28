#!/usr/bin/env python3
"""A synthetic chain of DHT nodes, for the iterative-lookup test (B-14).

Each node answers `find_node`/`get_peers` with exactly one node — the next link of the chain —
and every link's id is strictly closer to the info hash than the previous one's. Only the last
link knows the peer. A lookup that stops after a fixed number of queries never reaches the end;
one that keeps querying while the closest known node keeps getting closer does.

Usage:
  python3 dht_chain.py --base-port 49510 --depth 40 --info-hash <hex> \
      --peer-port 49501 --log chain.log [--ready chain.ready]
Prints one line when every node answers.
"""
import argparse
import os
import socket
import struct
import sys
import threading
import time

ARGS = None
INFO_HASH = b""
PEER = b""
LOG_LOCK = threading.Lock()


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


def bdecode(data, at=0):
    c = data[at:at + 1]
    if c == b"i":
        end = data.index(b"e", at)
        return int(data[at + 1:end]), end + 1
    if c == b"l":
        out, at = [], at + 1
        while data[at:at + 1] != b"e":
            item, at = bdecode(data, at)
            out.append(item)
        return out, at + 1
    if c == b"d":
        out, at = {}, at + 1
        while data[at:at + 1] != b"e":
            key, at = bdecode(data, at)
            value, at = bdecode(data, at)
            out[key] = value
        return out, at + 1
    colon = data.index(b":", at)
    size = int(data[at:colon])
    return data[colon + 1:colon + 1 + size], colon + 1 + size


def id_at_depth(depth):
    """Shares `depth` leading bits with INFO_HASH and differs at bit `depth`.

    The XOR distance from INFO_HASH therefore has its highest set bit at `depth`, so a deeper
    link is always strictly closer to the target than a shallower one.
    """
    b = bytearray(INFO_HASH)
    b[depth // 8] ^= 0x80 >> (depth % 8)
    return bytes(b)


def compact(host, port):
    return socket.inet_aton(host) + struct.pack(">H", port)


def is_v6(host):
    try:
        socket.inet_pton(socket.AF_INET6, host)
        return True
    except OSError:
        return False


def compact6(host, port):
    return socket.inet_pton(socket.AF_INET6, host) + struct.pack(">H", port)


def node_record(host, node_id, port):
    """`nodes` (26-byte v4) or BEP 32 `nodes6` (38-byte v6), keyed accordingly."""
    if is_v6(host):
        return b"6:nodes638:" + node_id + compact6(host, port)
    return b"5:nodes26:" + node_id + compact("127.0.0.1", port)


def log(line):
    with LOG_LOCK:
        with open(ARGS.log, "a") as fh:
            fh.write(line + "\n")


def reply(addr, tx, body):
    # `d1:rd` opens the outer dict and the `r` dict, the first `e` closes `r`, the last the outer.
    return b"d1:rd" + body + b"e1:t" + str(len(tx)).encode() + b":" + tx + b"1:y1:re"


def serve(depth, sock):
    """One chain link: answers every query, hands out the next link only."""
    node_id = id_at_depth(depth)
    last = depth == ARGS.depth - 1
    next_id = None if last else id_at_depth(depth + 1)
    next_port = None if last else ARGS.base_port + depth + 1
    while True:
        try:
            data, addr = sock.recvfrom(4096)
        except OSError:
            return
        try:
            req, _ = bdecode(data)
        except Exception:
            continue
        if req.get(b"y") != b"q":
            continue
        tx = req.get(b"t", b"aa")
        q = req.get(b"q", b"")
        log("node %d %s" % (depth, q.decode("latin-1")))
        r = b"2:id20:" + node_id
        if q == b"ping":
            pass
        elif q == b"find_node":
            if not last:
                r += node_record(ARGS.host, next_id, next_port)
        elif q == b"get_peers":
            if last:
                # The only node that knows the torrent: the seeder's peer address.
                r += b"5:token4:tokn6:valuesl6:" + PEER + b"e"
            else:
                r += node_record(ARGS.host, next_id, next_port) + b"5:token4:tokn"
        else:
            try:
                sock.sendto(b"d1:eli201e12:unsupportede1:t" + str(len(tx)).encode() + b":" + tx + b"1:y1:ee", addr)
            except OSError:
                pass
            continue
        try:
            sock.sendto(reply(addr, tx, r), addr)
        except OSError:
            pass


def main():
    global ARGS, INFO_HASH, PEER
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-port", type=int, required=True)
    ap.add_argument("--host", default="127.0.0.1", help="bind address; ::1 makes it an IPv6-only chain")
    ap.add_argument("--depth", type=int, default=40)
    ap.add_argument("--info-hash", required=True)
    ap.add_argument("--peer-port", type=int, required=True, help="the peer the last link announces")
    ap.add_argument("--log", required=True)
    ap.add_argument("--ready", default="")
    ARGS = ap.parse_args()
    INFO_HASH = bytes.fromhex(ARGS.info_hash)
    assert len(INFO_HASH) == 20, "info hash must be 20 bytes"
    assert ARGS.depth <= 160, "an id only has 160 bits to differ in"
    PEER = compact("127.0.0.1", ARGS.peer_port)

    open(ARGS.log, "w").close()
    family = socket.AF_INET6 if is_v6(ARGS.host) else socket.AF_INET
    socks = []
    for depth in range(ARGS.depth):
        sock = socket.socket(family, socket.SOCK_DGRAM)
        sock.bind((ARGS.host, ARGS.base_port + depth))
        threading.Thread(target=serve, args=(depth, sock), daemon=True).start()
        socks.append(sock)
    print("chain: %d nodes on udp/%s:%d.." % (ARGS.depth, ARGS.host, ARGS.base_port), flush=True)
    if ARGS.ready:
        with open(ARGS.ready, "w") as fh:
            fh.write("ready\n")
    while True:
        time.sleep(3600)


if __name__ == "__main__":
    main()
