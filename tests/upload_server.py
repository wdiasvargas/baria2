#!/usr/bin/env python3
"""Upload receiver for the upload tests: the custom chunk contract and S3 multipart.

Custom contract (default): chunks are multipart/form-data carrying `session`, `chunk_index`,
`chunk_offset`, `chunk_count`, `filename` and the bytes in `file`. Chunks are reassembled by
index, hashed and the digest is returned in the `X-File-SHA256` header, which is what lets
baria2 prove end-to-end integrity instead of trusting its own counters.

S3/OpenStack style multipart (`--upload-style=s3`):
  POST <object>?uploads                     CreateMultipartUpload  -> XML with <UploadId>
  PUT  <object>?partNumber=N&uploadId=ID    UploadPart             -> ETag header
  POST <object>?uploadId=ID                 CompleteMultipartUpload (XML part list + ETags)
  DELETE <object>?uploadId=ID               AbortMultipartUpload
The server checks every ETag in the completion list against the part it stored, assembles the
parts in the order of that list, and reports the result (plus complete/abort call counts) under
`/status?key=<object>` or `/status?upload=<id>`.

Failure injection, for the retry/resume tests (query parameters):
  ?fail_once=<index>   answer 500 the first time that chunk is seen
  ?reject=<index>      answer 400 for that chunk, always
  ?reject_once=<index> answer 400 only the first time
  ?corrupt=1           report a digest that does not match the data received
S3 part injection (part numbers are 1-based):
  ?fail_part=<n>       answer 500 the first time that part is seen
  ?reject_part=<n>     answer 400 for that part, always
"""
import argparse
import hashlib
import json
import os
import re
import threading
import urllib.parse
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOCK = threading.Lock()
HEADER_LOG = None
SESSIONS = {}          # session -> {"chunks": {offset: bytes}, "name": str, "count": int}
REQUESTS = {}          # session -> how many chunk POSTs arrived (resume assertions)
CONNS = {}             # session -> set of client ports that carried its POSTs (keep-alive, B-01)
SEEN_FAIL = set()
S3_UPLOADS = {}        # upload_id -> {"key", "parts": {}, "etags": {}, ...counters}
S3_BY_KEY = {}         # object path -> most recent upload_id (status lookups by key)


def parse_multipart(body, boundary):
    parts = body.split(b"--" + boundary)
    fields = {}
    for part in parts:
        if not part or part in (b"--\r\n", b"--"):
            continue
        # The delimiter is surrounded by CRLF on both sides, so exactly one CRLF belongs to the
        # framing. Never part.strip(b"\r\n"): a binary body may legitimately end in \r or \n,
        # and strip() ate that byte (a 300-byte body became 299 on a 2/256 roll).
        if part.startswith(b"\r\n"):
            part = part[2:]
        if part.endswith(b"\r\n"):
            part = part[:-2]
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


def s3_query(path):
    """Query parameters, percent-decoded, first value wins."""
    raw = path.split("?", 1)[1] if "?" in path else ""
    params = {}
    for pair in raw.split("&"):
        if not pair:
            continue
        key, _, value = pair.partition("=")
        key = urllib.parse.unquote(key)
        if key not in params:
            params[key] = urllib.parse.unquote(value)
    return params


def s3_key(path):
    return path.split("?", 1)[0]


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
                S3_UPLOADS.clear()
                S3_BY_KEY.clear()
            body = b"reset"
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path.startswith("/status"):
            if "upload=" in self.path or "key=" in self.path:
                self.s3_status(s3_query(self.path))
                return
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
            self.json(payload)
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
        body = self.rfile.read(limit) if limit else b""
        params = s3_query(self.path)
        if "uploads" in params:
            self.s3_initiate()
            return
        if "uploadId" in params:
            self.s3_complete(params, body)
            return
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

    # -- S3 multipart -------------------------------------------------------------------------

    def s3_initiate(self):
        key = s3_key(self.path)
        upload_id = uuid.uuid4().hex
        with LOCK:
            S3_UPLOADS[upload_id] = {"key": key, "parts": {}, "etags": {}, "complete": False,
                                     "aborted": False, "complete_calls": 0, "abort_calls": 0,
                                     "assembled": None, "complete_parts": []}
            S3_BY_KEY[key] = upload_id
        body = ('<?xml version="1.0" encoding="UTF-8"?>\n'
                "<InitiateMultipartUploadResult><Bucket>baria2</Bucket><Key>%s</Key>"
                "<UploadId>%s</UploadId></InitiateMultipartUploadResult>" % (key, upload_id))
        self.reply(200, body.encode(), ctype="application/xml")

    def do_PUT(self):
        self.log_headers()
        limit = int(self.headers.get("Content-Length", "0"))
        data = self.rfile.read(limit) if limit else b""
        params = s3_query(self.path)
        if "uploadId" not in params or "partNumber" not in params:
            self.reply(400, b"not a part upload")
            return
        try:
            number = int(params["partNumber"])
        except ValueError:
            self.reply(400, b"bad part number")
            return
        query = self.path.split("?", 1)[1] if "?" in self.path else ""
        reject = re.search(r"reject_part=(\d+)", query)
        fail = re.search(r"fail_part=(\d+)", query)
        if reject and int(reject.group(1)) == number:
            self.reply(400, b"part refused by policy")
            return
        if fail and int(fail.group(1)) == number:
            key = ("part", params["uploadId"], number)
            with LOCK:
                first = key not in SEEN_FAIL
                SEEN_FAIL.add(key)
            if first:
                self.reply(500, b"transient part failure")
                return
        etag = '"%s"' % hashlib.md5(data).hexdigest()
        with LOCK:
            entry = S3_UPLOADS.get(params["uploadId"])
            if not entry:
                found = False
            else:
                found = True
                if entry["aborted"]:
                    self.reply(409, b"upload aborted")
                    return
                entry["parts"][number] = data
                entry["etags"][number] = etag
        if not found:
            self.reply(404, b"no such upload")
            return
        self.reply(200, b"", etag=etag)

    def do_DELETE(self):
        self.log_headers()
        params = s3_query(self.path)
        upload_id = params.get("uploadId", "")
        with LOCK:
            entry = S3_UPLOADS.get(upload_id)
            if entry:
                entry["aborted"] = True
                entry["abort_calls"] += 1
            found = entry is not None
        if not found:
            self.reply(404, b"no such upload")
            return
        self.send_response(204)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def s3_complete(self, params, data):
        upload_id = params["uploadId"]
        with LOCK:
            entry = S3_UPLOADS.get(upload_id)
            if not entry:
                self.reply(404, b"no such upload")
                return
            if entry["aborted"]:
                self.reply(409, b"upload aborted")
                return
            entry["complete_calls"] += 1
            calls = entry["complete_calls"]
            etags = dict(entry["etags"])
            parts = dict(entry["parts"])
        if calls > 1:
            self.reply(409, b"already completed")
            return
        text = data.decode("utf-8", "replace")
        if os.environ.get("UPLOAD_DEBUG"):
            print("complete body=%r" % text, flush=True)
        listed = re.findall(r"<Part>\s*<PartNumber>(\d+)</PartNumber>\s*<ETag>(.*?)</ETag>\s*</Part>", text, re.S)
        if not listed:
            self.reply(400, b"no parts in the completion list")
            return
        order = []
        blob = b""
        for number_text, tag in listed:
            number = int(number_text)
            if number not in parts:
                self.reply(400, b"part %d was never uploaded" % number)
                return
            if tag.strip().strip('"') != etags.get(number, "").strip('"'):
                self.reply(400, b"etag mismatch for part %d" % number)
                return
            order.append(number)
            blob += parts[number]
        with LOCK:
            entry = S3_UPLOADS[upload_id]
            entry["complete"] = True
            entry["assembled"] = blob
            entry["complete_parts"] = order
        body = ('<?xml version="1.0" encoding="UTF-8"?>\n'
                "<CompleteMultipartUploadResult><Bucket>baria2</Bucket><Key>%s</Key>"
                "<ETag>\"%s-%d\"</ETag></CompleteMultipartUploadResult>"
                % (entry["key"], hashlib.md5(blob).hexdigest(), len(order)))
        self.reply(200, body.encode(), digest=sha_of(blob), ctype="application/xml")

    def s3_status(self, params):
        upload_id = params.get("upload", "")
        if not upload_id:
            upload_id = S3_BY_KEY.get(params.get("key", ""), "")
        with LOCK:
            entry = S3_UPLOADS.get(upload_id)
            if not entry:
                payload = {"upload_id": "", "key": params.get("key", ""), "parts": 0,
                           "etag_count": 0, "etags": [], "complete": False, "aborted": False,
                           "complete_calls": 0, "abort_calls": 0, "bytes": 0, "sha256": ""}
            else:
                etags = [entry["etags"][n] for n in sorted(entry["etags"])]
                if entry["assembled"] is not None:
                    blob = entry["assembled"]
                else:
                    blob = b"".join(entry["parts"][n] for n in sorted(entry["parts"]))
                payload = {"upload_id": upload_id, "key": entry["key"],
                           "parts": len(entry["parts"]), "etag_count": len(etags),
                           "etags": etags, "complete": entry["complete"],
                           "aborted": entry["aborted"], "complete_calls": entry["complete_calls"],
                           "abort_calls": entry["abort_calls"], "bytes": len(blob),
                           "sha256": sha_of(blob)}
        self.json(payload)

    def json(self, payload):
        body = json.dumps(payload).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def reply(self, code, body, digest="", ctype="text/plain", etag=""):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        if digest:
            self.send_header("X-File-SHA256", digest)
        if etag:
            self.send_header("ETag", etag)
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
