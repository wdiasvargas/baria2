#!/usr/bin/env python3
"""Minimal SOCKS5 (RFC 1928/1929) CONNECT proxy for the test suite.

Logs what the client actually asked for — crucially the ATYP — so the suite can assert that the
hostname travelled inside the SOCKS request instead of being resolved locally.
"""
import argparse
import socket
import struct
import sys
import threading

LOG = []


def log(line):
    LOG.append(line)
    sys.stderr.write(line + "\n")
    sys.stderr.flush()


def read_exact(sock, n):
    out = b""
    while len(out) < n:
        chunk = sock.recv(n - len(out))
        if not chunk:
            raise ConnectionError("eof")
        out += chunk
    return out


def pump(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def handle(conn, auth):
    try:
        ver, nmethods = read_exact(conn, 2)
        if ver != 5:
            return
        methods = read_exact(conn, nmethods)
        if auth:
            if 2 not in methods:
                conn.sendall(b"\x05\xff")
                return
            conn.sendall(b"\x05\x02")
            aver, ulen = read_exact(conn, 2)
            user = read_exact(conn, ulen).decode()
            plen = read_exact(conn, 1)[0]
            password = read_exact(conn, plen).decode()
            if (user, password) != auth:
                log("AUTH-FAIL user=%s" % user)
                conn.sendall(b"\x01\x01")
                return
            conn.sendall(b"\x01\x00")
        else:
            if 0 not in methods:
                conn.sendall(b"\x05\xff")
                return
            conn.sendall(b"\x05\x00")

        ver, cmd, rsv, atyp = read_exact(conn, 4)
        if cmd != 1:
            conn.sendall(b"\x05\x07\x00\x01" + b"\x00" * 6)
            return
        if atyp == 1:
            host = socket.inet_ntoa(read_exact(conn, 4))
            kind = "ipv4"
        elif atyp == 3:
            size = read_exact(conn, 1)[0]
            host = read_exact(conn, size).decode()
            kind = "domain"
        elif atyp == 4:
            host = socket.inet_ntop(socket.AF_INET6, read_exact(conn, 16))
            kind = "ipv6"
        else:
            conn.sendall(b"\x05\x08\x00\x01" + b"\x00" * 6)
            return
        port = struct.unpack(">H", read_exact(conn, 2))[0]
        log("CONNECT atyp=%d(%s) host=%s port=%d" % (atyp, kind, host, port))

        try:
            upstream = socket.create_connection((host, port), timeout=10)
        except OSError as exc:
            log("UPSTREAM-FAIL %s" % exc)
            conn.sendall(b"\x05\x05\x00\x01" + b"\x00" * 6)
            return
        conn.sendall(b"\x05\x00\x00\x01" + b"\x00" * 6)

        threading.Thread(target=pump, args=(conn, upstream), daemon=True).start()
        pump(upstream, conn)
    except (ConnectionError, OSError):
        pass
    finally:
        try:
            conn.close()
        except OSError:
            pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--auth", default="", help="user:pass to require")
    args = ap.parse_args()
    auth = tuple(args.auth.split(":", 1)) if args.auth else None

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", args.port))
    srv.listen(64)
    log("proxy listening on 127.0.0.1:%d auth=%s" % (args.port, "yes" if auth else "no"))
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=handle, args=(conn, auth), daemon=True).start()


if __name__ == "__main__":
    main()
