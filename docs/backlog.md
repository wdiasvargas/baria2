# Backlog

Everything the project knows it should do but has not done. Each entry names the evidence that
put it here, so a future reader can judge whether it still matters. The living version is this
file; the GitHub issue `Backlog` is only a pointer to it.

Legend — **P0**: user-visible gap or measured regression; **P1**: real gain, no urgency;
**P2**: nice to have. Effort: **S** (hours), **M** (a day or two), **L** (a week or more).

## Performance

### B-01 — Keep the connection alive during upload (P0, M)
Every chunk opens its own TCP connection (`Connection: close`), builds its multipart body in
memory and waits for a separate response. Measured consequence: on loopback, `curl -F` moves 32 MiB
at 905 MiB/s while the chunked uploader does 556–905 MiB/s depending on `--upload-concurrency`.
Cutting the chunk size in half did not change the number, so the cost is per connection, not per
chunk. Reuse one connection per worker (HTTP/1.1 keep-alive, read the response body length before
the next request) and re-run `make bench-upload` to see how much of the 1.1–1.6x returns.

### B-02 — Reuse connections for downloads too (P0, M)
The same `Connection: close` applies to every range request. In the download benchmark, plain
`curl` (one connection, one stream) beats both downloaders on loopback: 0.148 s against 0.261 s at
one connection and 0.378 s at eight. Part of that is the range machinery being overhead on a
zero-latency link, but a per-connection reuse would show up on any keep-alive-capable server.

### B-03 — Adaptive splitting (P1, M)
Segments are planned once, statically, and a connection owns its segment until the end. A server
that throttles per connection therefore caps throughput at the slowest worker. Plan many small
work units and let a fixed pool pull from a shared queue, so a fast connection takes more. The
segment queue in `download.blood` already is a shared counter, so this is a scheduling change, not
an architectural one. Source: the onionRush review.

### B-04 — Stall detection with requeue (P0, M)
A connection that stops receiving holds its segment until the read deadline (`READ_TIMEOUT_MS`,
45 s). It should be dropped after a much shorter silence and the *remaining* range returned to the
queue. Today one stuck peer costs the whole download up to 45 s.

### B-05 — Jittered exponential backoff for download retries (P1, S)
`worker.blood` retries with `25 + attempt * 50` ms, identical for every worker. With `-x 16` a
server hiccup makes sixteen connections retry in lockstep. Exponential with jitter, as the
BitTorrent peer path already does.

### B-06 — TLS session resumption (P2, L)
`-x` connections pay `-x` handshakes; on a 100 ms link that is visible. The TLS library would need
to support resumption tickets before this is even implementable.

## Protocol coverage

### B-07 — Custom headers, cookies and User-Agent (P0, S)
`User-Agent: baria2/0.1` is hardcoded in `http.request_text` and there is no way to send
`Authorization` or a cookie. Without this, nothing authenticated can be downloaded or uploaded —
the single cheapest feature with the largest reach.

### B-08 — Config file (P1, S)
Defaults live only on the command line. `~/.baria2.toml` with CLI taking precedence, covering
dir, split, connections, rate limits, user agent and socks.

### B-09 — `--exec` hook after a successful transfer (P2, S)
Run a command with `{file}` substituted, as aria2 and onionRush both offer. Small, but it is what
turns the tool into a pipeline stage.

### B-10 — Per-chunk digests in the resume sidecar (P1, M)
The download sidecar records which ranges are complete but not what they contain, so a torn write
or a truncated file is only caught by the whole-file checksum at the end. Storing a digest per
segment (or per chunk on upload) would catch corruption at resume time instead of after a full
re-download.

### B-11 — Standard multipart upload (S3/OpenStack style) (P1, L)
The current field contract (`session`, `chunk_index`, `chunk_offset`, `chunk_count`, `filename`,
`file`) is ours; a server must be written against it. S3-style multipart (`CreateMultipartUpload`,
`UploadPart` with part numbers, ETags, `CompleteMultipartUpload`) would let baria2 talk to object
storage unchanged.

### B-12 — Upload from stdin, and chunk hashing on disk (P2, M)
`--file` requires a path and the size up front. Streaming from a pipe needs a different chunk
planner (unknown total, `chunk_count` discovered at the end).

### B-13 — BitTorrent: `ut_pex`, endgame, rarest-first, MSE/PE (P2, L)
Documented as out of scope in the README. Peer exchange alone would noticeably improve magnet
resolution on well-seeded torrents; encryption would matter on networks that throttle BitTorrent.

### B-14 — DHT: real routing table and iterative `find_node` (P1, M)
The node answers queries, but with the nodes it learned *this run* and only via a bounded
breadth-first `get_peers`. k-buckets plus iterative lookups would make it a proper citizen: better
peer discovery and fewer wasted queries, especially now that the table persists to
`~/.cache/baria2/dht-nodes.txt`.

### B-15 — SOCKS5: cover UDP or refuse BitTorrent (P0, M)
`--socks` tunnels HTTP(S) only. DHT and `udp://` trackers still go out on the direct network while
the process prints a warning. Tor has no UDP at all, so for Tor the only correct behaviour is to
disable those paths; for a general SOCKS5 proxy, `UDP ASSOCIATE` would cover them.

### B-16 — SOCKS5: peer connections through the proxy (P2, M)
`peer.blood` dials peers directly, so BitTorrent traffic bypasses `--socks` entirely. It needs the
same treatment `net.open` got, with the caveat that one circuit per peer is hostile to Tor.

### B-17 — Tor for realistic file sizes (P2, M)
Verified end to end (512 KiB through a hidden service, byte-identical to `curl --socks5-hostname`),
but throughput is ~30 KB/s here and a 5 MiB transfer did not finish in 90 s even with curl. Worth
documenting the knobs (dedicated entry guard, `MaxCircuitDirtiness`, a non-bottlenecked bridge)
instead of leaving "Tor is slow" as the whole story.

## Quality and operations

### B-18 — Scheduled benchmark runs (P1, S)
`.github/workflows/bench.yml` is dispatch-only. A weekly run that stores the CSV would turn the
benchmark into a regression detector instead of a one-off measurement.

### B-19 — Windows and ARM Linux in CI (P2, M)
CI is `ubuntu-latest` x86-64 only; the toolchain claims other targets and nobody checks them.

### B-20 — Per-connection progress and a friendly SIGINT (P2, S)
One aggregate line today, and Ctrl-C kills the process without saying whether the state on disk is
resumable. The sidecars make it resumable; saying so costs one handler.

### B-21 — Streaming `md5` (P2, M)
`--checksum=md5` reads the file whole and refuses anything over 512 MiB. `sha-1`/`sha-256` already
stream in 1 MiB chunks; md5 needs the same treatment or should be dropped honestly.

## Fixed, kept here as context

- A 134 ms floor per download, caused by the progress loop sleeping 120 ms and noticing completion
  only on the next wake-up (0.15.0).
- `recv_from` filling only a buffer that starts empty, which made every DHT datagram invisible (0.13.0).
- A 20 s SOCKS5 handshake stall from discarding the surplus bytes of the CONNECT reply (0.14.0).
- `--seed-time=0` rejected despite being the default (0.12.0).
- CI hiding a failed toolchain download because `curl | sh` exits 0 (0.9.0).
