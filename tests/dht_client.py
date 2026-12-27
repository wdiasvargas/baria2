#!/usr/bin/env python3
"""Talks to a DHT node the way a real client would: ping, find_node, get_peers, announce_peer.

Used by the suite to prove baria2 answers queries, keeps tokens honest and returns the peers it
was told about. Exits non-zero on the first protocol violation.
"""
import os
import socket
import struct
import sys


def bencode(value):
    if isinstance(value, int):
        return b"i" + str(value).encode() + b"e"
    if isinstance(value, bytes):
        return str(len(value)).encode() + b":" + value
    if isinstance(value, str):
        return bencode(value.encode())
    if isinstance(value, list):
        return b"l" + b"".join(bencode(v) for v in value) + b"e"
    if isinstance(value, dict):
        out = b"d"
        for key in sorted(value, key=lambda k: k if isinstance(k, bytes) else k.encode()):
            out += bencode(key) + bencode(value[key])
        return out + b"e"
    raise TypeError(type(value))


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


def query(sock, addr, q, args, expect_reply=True, expect_ok=True):
    tx = b"aa"
    payload = b"d1:ad" + b"".join(
        bencode(k) + bencode(v) for k, v in sorted(args.items(), key=lambda kv: kv[0])
    ) + b"e1:q" + bencode(q) + b"1:t" + bencode(tx) + b"1:y1:qe"
    sock.sendto(payload, addr)
    if not expect_reply:
        return None
    sock.settimeout(3.0)
    data, _ = sock.recvfrom(4096)
    reply, _ = bdecode(data)
    assert reply.get(b"t") == tx, "transaction id mismatch: %r" % (reply.get(b"t"),)
    if expect_ok:
        assert reply.get(b"y") == b"r", "not a reply: %r" % (reply,)
    return reply


def main():
    host = sys.argv[1] if len(sys.argv) > 1 else "127.0.0.1"
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 0
    addr = (host, port)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(("127.0.0.1", 0))
    failures = 0

    def check(name, cond, detail=""):
        nonlocal failures
        if cond:
            print("  ok   %s" % name)
        else:
            print("  FAIL %s %s" % (name, detail))
            failures += 1

    reply = query(sock, addr, "ping", {"id": b"\x33" * 20})
    assert b"r" in reply
    node_id = reply[b"r"].get(b"id", b"")
    print("  ok   ping answered (node id %d bytes)" % len(node_id))
    if len(node_id) != 20:
        print("  FAIL ping returned a node id that is not 20 bytes")
        failures += 1

    target = os.urandom(20)
    reply = query(sock, addr, "find_node", {"id": b"\x33" * 20, "target": target})
    nodes = reply[b"r"].get(b"nodes", b"")
    check("find_node returns compact nodes", len(nodes) % 26 == 0,
          "got %d bytes" % len(nodes))

    info_hash = os.urandom(20)
    reply = query(sock, addr, "get_peers", {"id": b"\x33" * 20, "info_hash": info_hash})
    token = reply[b"r"].get(b"token")
    check("get_peers hands out a token", isinstance(token, bytes) and len(token) > 0)
    check("get_peers with no peers returns nodes, not values",
          b"values" not in reply[b"r"] and len(reply[b"r"].get(b"nodes", b"")) % 26 == 0)

    query(sock, addr, "announce_peer",
          {"id": b"\x33" * 20, "info_hash": info_hash, "port": 45123, "token": token})
    print("  ok   announce_peer accepted")

    reply = query(sock, addr, "get_peers", {"id": b"\x33" * 20, "info_hash": info_hash})
    values = reply[b"r"].get(b"values", [])
    check("the announced peer comes back in values", len(values) == 1, "got %r" % (values,))
    if values:
        peer = values[0]
        got_port = struct.unpack(">H", peer[4:6])[0]
        check("the peer address is the one we announced",
              got_port == 45123 and peer[0:4] == socket.inet_aton("127.0.0.1"),
              "port=%d ip=%s" % (got_port, socket.inet_ntoa(peer[0:4])))

    # a wrong token must be refused, and must not add a peer
    bad_hash = os.urandom(20)
    refused = query(sock, addr, "announce_peer",
                    {"id": b"\x33" * 20, "info_hash": bad_hash, "port": 45999,
                     "token": b"\x00\x00\x00\x00"}, expect_ok=False)
    check("a forged token is refused with y=e", refused.get(b"y") == b"e", "%r" % (refused,))
    reply = query(sock, addr, "get_peers", {"id": b"\x33" * 20, "info_hash": bad_hash})
    check("a forged token stores nothing", b"values" not in reply[b"r"])

    # unknown queries get an error frame, per BEP 5
    sock.sendto(b"d1:ad2:id20:" + b"\x33" * 20 + b"e1:q4:vote1:t2:aa1:y1:qe", addr)
    sock.settimeout(3.0)
    data, _ = sock.recvfrom(4096)
    reply, _ = bdecode(data)
    check("unknown queries get y=e", reply.get(b"y") == b"e")

    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
