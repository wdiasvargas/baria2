# Protocols

What baria2 speaks, what it deliberately does not, and the parts that are easy to get wrong.

## HTTP/1.1 (download path)

1. `HEAD` (or a `Range: bytes=0-0` GET when `HEAD` is refused) to learn `Content-Length`,
   `Accept-Ranges` and `ETag`/`Last-Modified`.
2. If ranges are supported and the file is at least `--min-split-size`, plan `-s` segments and
   open `-x` connections per file, each sending `Range: bytes=start-end` and expecting `206`.
3. Each connection writes at its absolute offset. A dropped connection reconnects on a fresh
   socket for the remaining bytes of that segment.
4. No ranges, or unknown length: one sequential stream, decoded from `chunked` when present.
5. `-c` reads `<file>.baria2` (size, validator, completed ranges, and a SHA-256 per 1 MiB chunk)
   and requests only the gaps. Completed chunks are re-hashed before any byte is trusted: the
   first chunk that no longer matches rewinds the resume to its first byte, so a torn write, a
   truncated `.part` or a different file at that path is fetched again instead of kept. A sidecar
   with no chunk block — an older baria2's — falls back to trusting the recorded ranges.

Redirects `301/302/303/307/308` are followed up to 10 hops; every hop re-validates the URL.

## BitTorrent v1

### Metainfo
`bencode` → `info` span → SHA-1 = `info_hash`. `piece length` (BEP 3 spells it with a space;
`piece_length` also exists in the wild) drives the piece map. Pieces are 20-byte SHA-1 digests,
and the file table is flattened into absolute offsets so a piece can be written across files.

### Trackers

Two transports: `http(s)://` (query string in, bencoded body out) and `udp://` (BEP 15: a
16-byte connect carrying `0x41727101980`, a connection id that lasts two minutes, then a
98-byte announce whose reply lists peers from byte 20 onward).
`GET <announce>?info_hash=…&peer_id=…&port=…&uploaded=0&downloaded=0&left=…&compact=1`
Answer parsed as bencode; `5:failure reason` is surfaced as an error, `peers` is read as
compact 6-byte records. `announce-list` tiers are tried in order. `udp://`, `wss://` and
`dns://` entries are skipped by design.

### Webseed (BEP 19 `url-list`)

A torrent may name HTTP(S) mirrors for its own payload. `url-list` is one string or a list; a
relative entry resolves against the URL the `.torrent` came from (BEP 19), and a local
`.torrent` — which has no base — drops it instead of guessing. Each mirror is one worker that
claims pieces through the same shared state a peer uses and asks for the piece's byte range:

```
GET /file.bin  Range: bytes=<start>-<end>
206 Partial Content, Content-Range: bytes <start>-<end>/<total>
```

206 plus a `Content-Range` that starts where we asked is mandatory: a mirror that answers 200
(the whole file) is refused rather than sliced, because writing those bytes at the piece offset
would corrupt the payload under a valid-looking hash. The piece is hashed (SHA-1) before it is
written, so a bad mirror costs a retry, never a corrupted file; after three failures the piece
goes back to the swarm and the worker moves on. Mirrors pay the same download buckets as the
swarm and inherit `--select-file`, `--max-tries`/`--timeout`/`--connect-timeout` and the proxy
rules.

### Peer wire
68-byte handshake, then `u32 length | u8 id | payload`, where **length counts the id byte**.
Sequence for a leeching peer:

```
→ handshake, interested
← bitfield, unchoke        (a peer may choke us first; requests sent now are ignored)
→ request ×4 (pipelined blocks of 16 KiB)
← piece …                  verify SHA-1 of the whole piece, then write
```

We only claim pieces the peer's bitfield advertises, and a `choke` mid-piece returns the piece
to the queue.

### Seeding
On connect we send our bitfield, then for each `interested` we take an unchoke slot
(`--max-uploads`) and answer `request` messages by reading the requested range from disk. New
pieces are announced with `have` during keep-alive handling.

### Magnet links + metadata (BEP 9/10)
`xt=urn:btih:` accepts 40 hex or 32 base32 characters. Peers are found through `tr=` trackers
and, when those fail, through the DHT. Metadata is fetched with the `ut_metadata` extension in
16 KiB pieces; the assembled dictionary is accepted only if its SHA-1 equals the link's hash.
`--bt-metadata-only` stops there: the info dictionary is written back as a bencoded `.torrent`
(embedded byte-for-byte, so the info hash is unchanged) and no payload piece is requested.
`--bt-save-metadata` writes the same file and lets the download continue.

### DHT (BEP 5)
KRPC queries over UDP: `find_node` against the routers, then closest-first `get_peers` (nodes
sorted by XOR distance to the target, ~24 queries). Replies are correlated with the query by
the `t` transaction id, because `DatagramInfo` does not expose the sender address.

The client also contributes: `get_peers` replies carry a `token`, and while seeding those tokens
are used to `announce_peer` the torrent at the listening port, so other clients can find us. The
node table is saved to `~/.cache/baria2/dht-nodes.txt` (`id host:port` per line, 200 entries) and
loaded on the next run, which is what turns the first lookup from a cold bootstrap into a warm
walk. We also answer queries on `--dht-listen-port`: `ping`, `find_node`, `get_peers` (with a token and
either `nodes` or `values`) and `announce_peer` (token checked against a per-process secret keyed
to the caller's address). Announcements are held in memory for 30 minutes. Anything else gets an
`y:e` error frame, as BEP 5 requires.

## Deliberately out of scope

| Feature | Why |
|---|---|
| BitTorrent v2 / hybrid torrents | v1 covers the fixtures and the public swarms used for testing |
| WebSocket trackers | needs a WebSocket client; HTTP(S) and UDP cover the same job |
| DHT persistence, `announce_peer` | the node is read-only and per-run by design |
| PEX, endgame, rarest-first | quality-of-service features; the piece picker is intentionally simple |
| TLS 1.2 | the stdlib TLS implementation is TLS 1.3 only |
| Encryption (MSE/PE) | out of scope for a lab client |

## Compatibility notes worth knowing

- `--max-connection-per-server` is clamped to 16; above that the server is the bottleneck long
  before the client is.
- TLS verification is by SAN only — a CN-only certificate is rejected, by design.
- Blood's TLS stack is pre-alpha and unaudited; this is a laboratory client, not a
  production downloader.

## Chunked upload

`--upload` posts each chunk as `multipart/form-data` over the same HTTP/1.1 client the downloader
uses (so TLS, redirects and the proxy settings all apply). The server contract is six fields:

| field | meaning |
|---|---|
| `session` | stable id, derived from the target plus the file's name and size, or set with `--upload-session` |
| `chunk_index` | zero-based chunk number |
| `chunk_offset` | byte offset of this chunk in the file |
| `chunk_count` | total number of chunks, so the server knows when it is complete |
| `filename` | original name |
| `file` | the bytes |

Anything `2xx` counts as accepted. A `4xx` is treated as permanent (exit 3, no retries) because
re-sending the same bytes will not change the server's mind; `5xx` and connection failures are
retried with a quadratic backoff up to `--upload-retries`. If the response carries
`X-File-SHA256`, that digest of the reassembled file is compared with the local file: a mismatch
is exit 32.

Resume state lives in `<file>.baria2-upload` and records the URL, size, chunk size and the list of
finished indices. It is only honoured when the layout matches exactly, and it is deleted once every
chunk is accepted, so rerunning a completed upload is a no-op rather than a second transfer.

### S3 / OpenStack multipart (`--upload-style=s3`)

The same planner (file, `--chunk-size`, `--upload-concurrency`, the upload rate limit) speaks the
S3 multipart API instead of the six-field contract, so an object can be put into bucket storage
unchanged. Four requests, `<object>` being the `--upload` URL's path:

| request | meaning |
|---|---|
| `POST <object>?uploads` | CreateMultipartUpload; the reply's `<UploadId>` names the upload |
| `PUT <object>?partNumber=N&uploadId=…` | UploadPart, part numbers are 1-based in chunk order; the `ETag` response header is kept |
| `POST <object>?uploadId=…` | CompleteMultipartUpload, body `<CompleteMultipartUpload><Part><PartNumber>…</PartNumber><ETag>…</ETag></Part>…</CompleteMultipartUpload>` |
| `DELETE <object>?uploadId=…` | AbortMultipartUpload, sent after a fatal part failure (and after a failed completion) |

UploadPart follows the same status rules as the custom contract: `2xx` needs an `ETag` (a part
without one cannot be completed), `4xx` is permanently fatal and triggers the abort, `5xx` and
connection errors are retried with `--upload-retries`. Completion lists the parts in ascending part
number, so a server that reassembles in list order produces the original file even when the parts
were uploaded out of order. If the completion reply carries `X-File-SHA256`, it is compared with
the local file exactly as in the custom mode.

There is no local resume state in this mode: the `UploadId` is per-run and an interrupted upload is
aborted rather than continued. Requests are unsigned (no SigV4); the signing step would live in
`upload.send_body`, which is where the request head is assembled.
