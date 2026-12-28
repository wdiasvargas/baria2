#!/usr/bin/env python3
"""Multipart chunk receiver for the upload tests.

Reassembles chunks by (session, chunk_offset), hashes the result and returns it in the
`X-File-SHA256` header, which is what lets baria2 prove end-to-end integrity instead of trusting
its own counters.

Failure injection, for the retry/resume tests (query parameters):
  ?fail_once=<index>   answer 500 the first time that chunk is seen
  ?reject=<index>      answer 400 for that chunk, always
  ?reject_once=<index> answer 400 only the first time
  ?corrupt=1           report a digest that does not match the data received
"""
import argparse
import hashlib
import json
import os
import re
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOCK = threading.Lock()
HEADER_LOG = None
SESSIONS = {}          # session -> {"chunks": {offset: bytes}, "name": str, "count": int}
REQUESTS = {}          # session -> how many chunk POSTs arrived (resume assertions)
CONNS = {}             # session -> set of client ports that carried its POSTs (keep-alive, B-01)
SEEN_FAIL = set()


def parse_multipart(body, boundary):
    parts = body.split(b"--" + boundary)
    fields = {}
    for part in parts:
        if not part or part in (b"--\r\n", b"--"):
            continue
        part = part.strip(b"\r\n")
        if b"\r\n\r\n" not in part:
            continue
        head, data = part.split(b"\r\n\r\n", 1)
        name_match = re.search(rb'name="([^"]+)"', head)
        if not name_match:
            continue
        name = name_match.group(1).decode()
        fields[name] = data
    return fields


def assemble(session):
    entry = SESSIONS[session]
    blob = b"".join(entry["chunks"][k] for k in sorted(entry["chunks"]))
    return blob


def sha_of(blob):
    return hashlib.sha256(blob).hexdigest()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path.startswith("/reset"):
            with LOCK:
                SESSIONS.clear()
                REQUESTS.clear()
                CONNS.clear()
                SEEN_FAIL.clear()
            body = b"reset"
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path.startswith("/status"):
            session = self.path.split("session=")[-1].split("&")[0]
            with LOCK:
                entry = SESSIONS.get(session)
                if not entry:
                    payload = {"session": session, "chunks": 0, "complete": False,
                               "requests": REQUESTS.get(session, 0),
                               "connections": len(CONNS.get(session, set()))}
                else:
                    blob = assemble(session)
                    payload = {
                        "session": session,
                        "chunks": len(entry["chunks"]),
                        "expected": entry["count"],
                        "complete": len(entry["chunks"]) == entry["count"],
                        "bytes": len(blob),
                        "sha256": sha_of(blob),
                        "requests": REQUESTS.get(session, 0),
                        "connections": len(CONNS.get(session, set())),
                    }
            body = json.dumps(payload).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(404)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_headers(self):
        if HEADER_LOG:
            with open(HEADER_LOG, "a") as f:
                f.write(f"{self.command} {self.path}\n")
                for k, v in self.headers.items():
                    f.write(f"{k}: {v}\n")
                f.write("\n")

    def do_POST(self):
        self.log_headers()
        limit = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(limit)
        ctype = self.headers.get("Content-Type", "")
        match = re.search(r'boundary=([^;]+)', ctype)
        if not match:
            self.reply(400, b"no boundary")
            return
        fields = parse_multipart(body, match.group(1).strip('"').encode())
        if os.environ.get("UPLOAD_DEBUG"):
            print("body=%d fields=%r head=%r" % (len(body), list(fields), body[:120]), flush=True)
        session = fields.get("session", b"").decode()
        with LOCK:
            CONNS.setdefault(session, set()).add(self.client_address[1])
        try:
            index = int(fields.get("chunk_index", b"0"))
            count = int(fields.get("chunk_count", b"0"))
        except ValueError:
            self.reply(400, b"bad index")
            return
        data = fields.get("file", b"")

        query = self.path.split("?", 1)[1] if "?" in self.path else ""
        reject = re.search(r"(?<!_)reject=(\d+)", query)
        reject_once = re.search(r"reject_once=(\d+)", query)
        fail_once = re.search(r"fail_once=(\d+)", query)
        corrupt = "corrupt=1" in query

        if reject and int(reject.group(1)) == index:
            self.reply(400, b"refused by policy")
            return
        if reject_once and int(reject_once.group(1)) == index:
            key = ("reject", index)
            with LOCK:
                first = key not in SEEN_FAIL
                SEEN_FAIL.add(key)
            if first:
                self.reply(400, b"refused once")
                return
        if fail_once and int(fail_once.group(1)) == index:
            key = (session, index)
            with LOCK:
                first = key not in SEEN_FAIL
                SEEN_FAIL.add(key)
            if first:
                self.reply(500, b"transient")
                return

        with LOCK:
            entry = SESSIONS.setdefault(session, {"chunks": {}, "name": "", "count": count})
            entry["chunks"][index] = data
            entry["count"] = count or entry["count"]
            REQUESTS[session] = REQUESTS.get(session, 0) + 1
            entry["name"] = fields.get("filename", b"").decode()
            complete = len(entry["chunks"]) == entry["count"] and entry["count"] > 0
            digest = sha_of(assemble(session)) if complete else ""
            if os.environ.get("UPLOAD_DEBUG"):
                print("stored session=%r idx=%d have=%d/%d keys=%r" % (session, index, len(entry["chunks"]), entry["count"], list(SESSIONS)), flush=True)
        if corrupt and complete:
            digest = "0" * 64
        self.reply(200, b"ok", digest)

    def reply(self, code, body, digest=""):
        self.send_response(code)
        self.send_header("Content-Type", "text/plain")
        if digest:
            self.send_header("X-File-SHA256", digest)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--header-log", default=None)
    args = ap.parse_args()
    global HEADER_LOG
    HEADER_LOG = args.header_log
    srv = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    print("upload server on 127.0.0.1:%d" % args.port, flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
