# Backlog

Everything the project knows it should do but has not done. Each entry names the evidence that
put it here, so a future reader can judge whether it still matters. The living version is this
file; the GitHub issue `Backlog` is only a pointer to it.

Legend — **P0**: user-visible gap or measured regression; **P1**: real gain, no urgency;
**P2**: nice to have. Effort: **S** (hours), **M** (a day or two), **L** (a week or more).

Items B-22 onwards came from a parity audit against aria2's manual (197 documented options
against our 35 flags: 20 names identical, 5 semantic equivalents, 10 ours alone). Only what earns
its place is listed; the rest is in *Not planned* with the reason, so the question stops coming up.

## Performance

### B-01 — Keep the connection alive during upload (P0, M) — DONE

Every upload worker now keeps one HTTP/1.1 connection across its chunks: the reply body is drained
to its declared length before the next request, and `Connection: close`, errors and undelimited
bodies drop the socket. `make bench-upload` (32 MiB, 4 MiB chunks) went from 571/572/568 MiB/s to
561/801/798 MiB/s at concurrency 1/2/4; a suite case proves 4 chunks on 1 worker use 1 connection
(and 4 chunks over 2 workers use 2).

### B-02 — Reuse connections for downloads too (P0, M) — DONE

Each `bridge` worker holds one connection across all the segments it pulls; the 206 body is read to
its declared end (or chunked terminator) before the socket is reused, and anything ambiguous drops
it. The suite measures 8 ranges over 2 workers as 9 requests on 3 connections, honours a server
that answers `Connection: close` (9 requests / 9 connections), and proves TLS reuse. Tracker and
torrent peer loops now use `read_body_all` so a keep-alive peer cannot hang waiting for EOF.

### B-03 — Adaptive splitting (P1, M) — DONE

`segment.plan()` now plans work units instead of one segment per connection: about four units per
configured `-s` split, never below `--min-split-size`, capped at 256, with the remainder spread over
the first units. The fixed pool pulls from the shared counter, so a connection the server throttles
only holds its own unit while fast connections take more; `-s 1` keeps its one-request meaning. A
unit already complete from an earlier run is now counted as finished instead of leaving the
completion loop waiting. 14 suite cases cover the plan shape and an uneven/throttled server.

### B-04 — Stall detection with requeue (P0, M) — DONE
A connection that stops receiving holds its segment until the read deadline (`READ_TIMEOUT_MS`,
45 s). It should be dropped after a much shorter silence and the *remaining* range returned to the
queue. Implemented: the read deadline is 15 s (was 45 s), so a silent connection is dropped and the
remaining range retried on a fresh connection from its current offset. A suite case stalls the
first range for 30 s and asserts the download recovers in ~16 s with the full content.

### B-05 — Jittered exponential backoff for download retries (P1, S) — DONE

`src/backoff.blood` centralises the ladder: `window_ms(attempt)` is 100 ms doubling to a 2 s cap
and `delay_ms(attempt, draw)` is equal jitter inside `[window/2, window]`. Both `do_fetch` and
`download_segment` call `backoff.sleep`, so sixteen workers spread their retries instead of coming
back in lockstep. Attempt budgets and exit codes are unchanged; `blood test` cases prove the
doubling, the cap, the bounds and that the draws actually spread.

### B-06 — TLS session resumption (P2, L) — BLOCKED (std.tls session API)

`-x` connections pay `-x` handshakes; on a 100 ms link that is visible. But the installed Blood
0.0.25 cannot resume: `blood map --sig tls` exposes the record-layer `Session.seal`/`open` but no
session-ticket cache or resumption entry point, and `tls.ClientConfig` has no session input, so the
ClientHello cannot carry a ticket. Implement when the compiler adds a session cache/resumption API
(the same family of gap documented for B-33).

## Protocol coverage

### B-07 — Custom headers, cookies and User-Agent (P0, S) — DONE
`--header=<NAME: VALUE>` is repeatable (raw header line, first colon splits) and
`--user-agent=<UA>` sets the User-Agent. The effective UA (`--user-agent` > `User-Agent`
in `--header` > `baria2/0.1`) is sent on the probe HEAD, on every range request and on
every upload chunk; `tests/run_tests.sh` proves it through the servers' header logs for
both downloads (single and segmented) and uploads.

### B-08 — Config file (P1, S) — DONE
`~/.baria2.toml` is read at startup and layered under the CLI: `dir`, `split`,
`max-connection-per-server`, `max-concurrent-downloads`, the four rate limits, `user-agent` and
`socks` (`_` accepted for `-`; comments/blank lines ignored; missing file = defaults; unknown
key or invalid value exits 2). The suite runs the config at 4/4 (four range requests), overrides
every knob from the CLI (2/2, 8M over 2M, `-d`, `--user-agent`) and covers the rejection cases.

### B-09 — `--exec` hook after a successful transfer (P2, S) — DONE

`--exec=<COMMAND>` is repeatable (and has repeatable `exec` config keys); the finalized file path is
appended as the last argument, matching aria2. Commands are split on whitespace without a shell, so
quoted tokens keep their spaces. Hooks run only when a payload was actually produced — not on a
failed download, a checksum rejection, verify-only, metadata-only, a conditional-GET 304 or a
torrent that was already complete — and are waited for; a nonzero exit or spawn error prints
`baria2: warning: --exec ...` but leaves the download's exit code at 0. HTTP/batch downloads, RPC
jobs and torrent selected files share the same runner. `--exec=`/`--exec ""` exits 2.

### B-10 — Per-chunk digests in the resume sidecar (P1, M) — DONE

The sidecar now appends a `chunks N` block of `chunk <idx> <offset> <len> <sha256>` lines after the
segment table; a sidecar without the block (including one written by an older baria2) still parses
and falls back to the trust-but-size-check behaviour. On resume every sealed 1 MiB chunk is
re-hashed (only when all units overlapping it are complete); an unreadable or mismatched chunk
rewinds the download to that chunk's offset, keeping the intact prefix and re-fetching the rest.
The checkpoint thread seals new digests every 4 ticks and the failure path persists them. 15 suite
cases (corrupt chunk re-fetched at exactly 1 MiB, foreign .part replaced, digest-less fallback,
clean resume does not re-download) plus 10 `blood test` unit tests.

### B-11 — Standard multipart upload (S3/OpenStack style) (P1, L) — DONE

`--upload-style=s3` (the default stays `custom`) implements the S3/OpenStack multipart protocol:
CreateMultipartUpload (`POST <object>?uploads`, UploadId from the XML), UploadPart
(`PUT <object>?partNumber=N&uploadId=…`, ETag captured), CompleteMultipartUpload (part list in
order with those ETags) and AbortMultipartUpload (`DELETE <object>?uploadId=…`) after a fatal part
or failed completion. It reuses `--file`/`--chunk-size`/`--upload-concurrency`/rate limits; 4xx is
fatal, 5xx is retried, and the SigV4 signing insertion point is marked in `upload.send_body`. The
mock server covers the four endpoints (ETag validation, reassembly, upload id/part/complete/abort
counters) and 11 suite cases prove a 4-part byte-exact upload with exactly one completion, a
refused part aborting cleanly, a transient part retrying, and the custom contract remaining the
default.

### B-12 — Upload from stdin, and chunk hashing on disk (P2, M) — DONE

`--file=-` spools stdin to `<dir>/baria2-stdin.bin` through a 1 MiB read/write loop and then uses
the normal chunk planner, so the custom contract, S3 path, rate limits, upload-concurrency and
resume semantics are unchanged. The spool costs the body's size on disk (memory stays flat);
`--chunk-size` still bounds each request. The session is derived from the body SHA-256 (a pipe of
equal length but different bytes starts a new session), the server name comes from `--out` or
`stdin.bin`, an empty stdin exits 2 before network I/O, and the spool is removed on success or kept
with its sidecar after a transfer failure for replay-resume. Chunk hashing moved to disk: a single
1 MiB buffer reads each chunk, computes SHA-256 and appends into the destination body, so the custom
`X-Chunk-SHA256` and the S3 parts use the same on-disk bytes and an 8 MiB chunk is never allocated
twice; retries rebuild from disk. 12 suite checks cover byte-exact custom and S3 stdin uploads,
two-worker stdin, empty stdin and spool cleanup.

### B-13 — BitTorrent: `ut_pex`, endgame, rarest-first, MSE/PE (P2, L) — DONE (MSE/PE blocked)

`src/pex.blood` encodes and decodes BEP 11 `ut_pex` (added, added.f, dropped; at most 50 entries per
message, overfull lists truncated, mismatched flag counts rejected). Every connection sends the BEP
10 handshake after the wire handshake, learns the id the peer wants used, answers with the addresses
it knows (after the handshake and once a minute while pieces arrive), and received peers join a
bounded roster (200 entries, no duplicates, never ourselves) that workers pull from, so a peer named
over pex is dialled mid-download. `--no-ut-pex` / `ut-pex = false` / `bt-ut-pex = false` sends
nothing and ignores received messages. Pieces track availability (a peer unchoking adds, leaving
drops); `claim_next` picks the free piece the fewest peers advertise, the cursor ring breaking ties,
with B-31 head/tail priority still first and B-29 SKIP unchanged. Endgame (≤4 pieces left and more
than one peer) allows a CLAIMED piece to be claimed again and the loser sends CANCEL for its
outstanding blocks as soon as the piece reads DONE. 8 pex unit tests, 8 scheduler/handshake unit
tests and 31 suite checks (a pex-only peer serving the payload byte-exact, handshake/pex emission,
`--no-ut-pex` and the config key, bad config exit 2).

MSE/PE remains blocked: `std.crypto` exposes no RC4 and no DH/modpow primitive (only X25519, SHA-1
and AEADs), and the TLS 1.3-only stack cannot stand in for a raw obfuscation layer; it would need RC4
and a 768-bit modexp written from scratch.

### B-14 — DHT: real routing table and iterative `find_node` (P1, M) — DONE

`src/dhttable.blood` is a 160-bit XOR routing table: k = 8 buckets named by the first differing
bit, `insert`/`touch` (refresh instead of duplicating), `mark_fail`/`remove` (a full bucket only
evicts a node after three missed queries) and `closest(target, want)` across every bucket. The flat
node list in `src/dht.blood` was replaced by the table and the bounded breadth-first walk by an
iterative `find_peers`: alpha = 3 queries in flight per round, each round asks the closest not-yet-
asked nodes, folds answers into a 64-node shortlist, and stops when the k closest have answered or
three rounds surface nothing closer. `dht-nodes.txt` persistence, DHT-only magnet, announce while
seeding and the local server are unchanged. 16 `blood test` units cover bucket insert/refusal/
eviction/refresh/closest; `tests/dht_chain.py` builds a 40-link chain where only the last link has
the peer — the old lookup stops at depth 24, the new one reaches 39 and the payload is byte-exact.

### B-15 — SOCKS5: cover UDP or refuse BitTorrent (P0, M) — DONE

`--socks` tunnels HTTP(S) only. Implemented the refuse path: a torrent or magnet over `--socks`
exits 2 with a message instead of letting DHT, `udp://` trackers and peer connections bypass the
proxy on the direct network. HTTP(S) downloads keep using the proxy. UDP ASSOCIATE (the full
coverage) remains future work; B-16 covers peer connections through the proxy.

### B-16 — SOCKS5: peer connections through the proxy (P2, M) — DONE (opt-in)

`--allow-torrent-over-socks` (default false, config key) keeps the B-15 refusal unless explicitly
enabled. With it and a configured proxy, `peer.connect` tunnels every TCP peer connection through
the proxy selected by `proxy.torrent_route` (`--all-proxy` → `--https-proxy` → `--http-proxy` →
`--socks`; `.onion` peers always proxied, bypass honoured), magnets fetch metadata through the same
route, and the run is TCP-only: DHT serving/announce/lookup and `udp://` trackers are skipped with
the warning "no UDP over SOCKS; one circuit per peer is slow on Tor". UDP ASSOCIATE is deliberately
not implemented. Tests with the local seeder and `tests/proxy.py` prove a byte-exact torrent
download through the proxy (CONNECT logged for the peer and tracker), no DHT query, a udp-only
tracker exiting 7, the refusal and exit 2 without the flag, the config key and invalid values.

### B-17 — Tor for realistic file sizes (P2, M) — DONE (documentation)

Verified end to end (512 KiB through a hidden service, byte-identical to `curl --socks5-hostname`),
and throughput is ~30 KB/s here: a 5 MiB transfer did not finish in 90 s even with curl, so the
circuit is the bottleneck, not baria2. The README's Tor section now documents the knobs that move
that number — a dedicated entry guard (`UseEntryGuards`/`EntryNodes`), `MaxCircuitDirtiness 1800`
against mid-transfer circuit rebuilds, a non-bottlenecked `obfs4`/`snowflake` bridge, and `-x 1`
because every connection is another circuit — plus the B-16 note that torrent-over-SOCKS is
TCP-only with one circuit per peer. No code change: the numbers and the parity with curl are the
finding.

## Quality and operations

### B-18 — Scheduled benchmark runs (P1, S) — DONE

`.github/workflows/bench.yml` now runs weekly (`cron: 0 6 * * 1`) in addition to
`workflow_dispatch`; the dispatch inputs fall back to the documented defaults on a scheduled run
(`256` MiB, `1,8` connections, `7` runs) and the CSV/JSON artifacts are retained for 90 days, so
each run can be compared with the previous one. The bench command itself was verified locally.

### B-19 — Windows and ARM Linux in CI (P2, M) — PARTIAL (ARM done; Windows blocked)
CI is `ubuntu-latest` x86-64 only; the toolchain claims other targets and nobody checks them.

Status: the CI matrix now includes `ubuntu-24.04-arm` next to `ubuntu-latest`; both jobs pass
(ARM64 2m56s, x86_64 3m05s on the same suite). Windows is blocked by the toolchain, not by the
workflow: the official Blood installer supports only macos-arm64, linux-x86_64 and linux-arm64
and exits for any other platform. The Windows job can be added when Blood ships a Windows build.

B-40 note (0.0.29): Blood 0.0.29's `Grant` needs `source`, `http.Socket`/`tls.io` hold the
`tls.Tls` service (`needs { tls.Tls }` threaded through the net/peer/nntp/upload/worker chain,
`main` provides `tls.Unaudited`), and `tls.io.Handshake.client` fails `tls.Error`; the suite is
`passed: 883   failed: 0` on the new compiler. `ci.yml`, `install.sh`, README, CONTRIBUTING and the
project page pin 0.0.29.

B-40 note (0.19.1): Blood 0.0.26 publishes a `windows-x86_64.zip` release asset, where 0.0.25
published none. The baria2 installer is a POSIX shell script and the Blood installer still
targets POSIX shells, so a Windows CI job means running them under Git Bash or shipping a
PowerShell path — now possible to attempt, not yet tried.

### B-20 — Per-connection progress and a friendly SIGINT (P2, S) — DONE

`src/sigint.blood` installs a watcher around the transfer's poll loop: the first Ctrl-C latches a
stop flag that workers honour at their next chunk/work-unit boundary, the `.part` and `.baria2` are
checkpointed, the run prints `interrupted; … rerun with -c to resume`, an `-i` queue stops too, and
the exit code is 7 (the `--log` final record carries `"error":7`). A second Ctrl-C exits at once with
130 — this runtime's `Signals.close` leaves SIGINT ignored instead of restoring `SIG_DFL`, which is
documented in the README and the code. The RPC path arms no watcher. For progress, each worker
registers `{id,bytes,speed}` sampled every ~500 ms: the human line appends `#0=…/s #1=…/s` only when
two or more connections moved bytes (aggregate kept, single connection unchanged), and the `--log`
record gains a `workers` array with 2+ rows, keeping the exact B-25 shape otherwise.

### B-21 — Streaming `md5` (P2, M) — DONE

`src/md5.blood` is an incremental RFC 1321 implementation: `State` holds a,b,c,d, the total length,
the fill and a 64-byte buffer; `update`/`finish`/`hex` use 32-bit wrap arithmetic, the standard K/ROT
tables and correct 0x80+length padding, including the two-block case when the message lands at
56..63 mod 64. Unit tests match `std.crypto.md5` for every length 0..255 and for a 3 MiB+37 body fed
at cuts of 1, 63, 64, 65, 1000, 65537 and 1048576 bytes, plus the RFC vectors. `checksum.blood`
hashes md5 through this state in the same 1 MiB `read_chunk` loop as sha-1/sha-256; the
`MD5_MAX_BYTES`/`read_whole` 512 MiB refusal is gone. The suite verifies a 600 MiB sparse file in
about a second (wrong digest → exit 32), plus sha-256/sha-1 regressions.

## Portable from aria2

The audit found roughly thirty behaviours worth having that we do not have. They are grouped by
theme, with the aria2 option names that would be honoured, so a port keeps the contract instead of
inventing a second vocabulary.

### B-22 — HTTP authentication (P0, S) — DONE
`--http-user` / `--http-passwd` (Basic and Digest challenge), plus `.netrc` support with
`--no-netrc` to opt out. Today the client can send neither credentials nor cookies, so every
authenticated endpoint is closed to it. Pairs with B-07 (headers) and B-33 (client certificates);
together they are the difference between a public-mirror downloader and a tool that works against
private infrastructure.

Implemented and tested: Basic and Digest (MD5/SHA-256, `qop=auth`, `opaque`), a 401 round-trip that rebuilds `Authorization`, `stale` nonce retry, CLI-over-netrc precedence, and exit 3 when authentication fails. 12 new suite cases (Basic, Digest MD5, Digest SHA-256, stale retry, `.netrc`, opt-out, wrong password) against `tests/server.py`, which serves the auth endpoints with `Accept-Ranges`.

### B-23 — Retry and timeout knobs (P1, S) — DONE

All five are flags and `~/.baria2.toml` keys: `--max-tries` (default 4), `--retry-wait` (0),
`--timeout` (15 s read/idle), `--connect-timeout` (60 s) and `--lowest-speed-limit` (0). A new
`worker.Retry` is threaded through `probe` → `do_fetch` → `download_segment`/`transfer_range` and
`download_stream`; `TlsPolicy` carries `read_ms`/`connect_ms`, so every HTTP read (including uploads
and trackers) and every dial inherits the limits. `--retry-wait` is a floor under the B-05 jitter
and `--lowest-speed-limit` measures bytes over one-second windows, aborting with exit 7 that names
the flag. Invalid values exit 2. 33 suite checks (counted attempts on both the plain and range
paths, measured retry-wait/timeout/connect-timeout, trickle abort) plus two unit tests.

### B-24 — File policy (P1, S) — DONE

`--allow-overwrite` (default false), `--auto-file-renaming` (default true), `--remote-time`,
`--conditional-get` and `--content-disposition-default-utf8`, with the matching config keys. The
target name is resolved before any write: replace in place with allow-overwrite, otherwise the next
free `name.N.ext`, otherwise refuse with exit 13 when both knobs are off; a `-c` `.part`+`.baria2`
pair keeps its name so a resume never renames away downloaded bytes. `If-Modified-Since` is derived
from the local mtime and a 304 is a successful no-transfer; `Last-Modified` sets the mtime after the
rename; `Content-Disposition` `filename*` is percent-decoded as ISO-8859-1 by default and UTF-8 with
the flag, refusing `..`/separator names. New `src/filename.blood` and `src/httptime.blood` (IMF-
fixdate parse/format). 43 suite assertions and 7 unit tests cover rename/replace/refuse, checksum
of a renamed copy, 304, mtime, UTF-8 vs Latin-1 and the resume interaction.

### B-25 — Machine-readable output (P1, S) — DONE

`--log=<FILE>` appends the run's human/progress/error messages to a file and always ends a download
with a one-line JSON record; `--summary-interval=<SEC>` adds a record every SEC seconds (0 = final
record only). Each record carries `{"status","bytes","total","speed","connections","percent"}` and,
on failure, `"error":CODE`; it is preceded by a human line so `tail -n 1` is parseable. A `--log`
path that cannot be created/opened exits 9 before any transfer; an empty `--log` or a non-numeric
interval exits 2; both are `~/.baria2.toml` keys. The human progress display is unchanged when the
flags are off. New `src/runlog.blood`, 23 suite checks and 5 unit tests.

### B-26 — File allocation and cache policy (P2, S) — DONE

`--file-allocation=none|prealloc|trunc` (and the config key): `none` creates the file and lets
writes extend it; `prealloc` (default, aria2's) zero-fills the announced length in bounded 1 MiB
`write_at` steps; `trunc` uses `std.sys.Fs.truncate` (ftruncate) to make a sparse file. `falloc`
exits 2 with "fallocate is not available in this toolchain"; other values exit 2. On APFS a
ftruncate-sparse file below ~20 MiB materialises full blocks after the first write, so the suite
proves the difference on a 32 MiB fixture (trunc 4.1 MiB of blocks vs prealloc 32 MiB) and a
100 MiB part stays at 0 blocks/16 KiB; normal and resumed downloads are byte-exact under each mode.
`--disk-cache=<SIZE>` is a byte-bounded FIFO digest cache keyed by algorithm, path, size+mtime and
range, wired into resume verification, checkpoint digests and torrent scans; 0 disables it and
`baria2.cache.stats` exposes hit/miss/entries/bytes, with five unit tests for bounds/eviction/hits.

### B-27 — Verify-only mode (P1, S) — DONE

`--check-integrity=true|false` and `--hash-check-only=true|false` (flags + config keys) are
dispatched before every mode that transfers. `src/verify.blood` has no Net capability: a URL target
is resolved to its output file or `.part` under `--dir` (a local path is used as given), checked
against `--checksum` and the size recorded in the resume sidecar — 0 match, 32 mismatch (file kept),
18 size/sidecar mismatch or nothing to validate, 9 unreadable — and a magnet resolves only from
B-28's saved `<infohash>.torrent` (otherwise exit 3, never fetching metadata). For torrents,
`torrent_engine.scan_pieces`/`verify_only` reuse the downloader's SHA-1 path to list corrupted and
missing piece indexes: exit 7 while incomplete, 0 when complete, with no announce, peer, seed,
`.part` or sidecar write. 21 suite checks (a counters listener proves the tracker connection count
does not move) plus one unit test.

### B-28 — Magnet metadata without the payload (P1, S) — DONE

`--bt-metadata-only` fetches the info dictionary, writes `<infohash>.torrent` (or `--out`) and exits
0 without requesting payload; `--bt-save-metadata` keeps downloading and also caches the .torrent.
`torrent.to_torrent` rebuilds announce/announce-list plus the byte-identical info dict, so the info
hash is unchanged; the saved file can be downloaded normally. `--bt-load-saved-metadata` reuses a cached `<infohash>.torrent` (`--dir`, then
`~/.cache/baria2`) when its parsed infohash matches, going straight to the engine and merging the
link's trackers, so a magnet with a dead tracker still reaches the swarm; misses, I/O errors,
corruption and infohash mismatches fall back to the network, and a metadata-only hit returns 0
without I/O. 23 suite cases cover the cache, the fallbacks, the config key and the invalid values.

### B-29 — Selecting files inside a torrent (P1, M) — DONE

`--select-file=<1,3-5|all>` parses aria2-style 1-based indexes, comma lists and ranges and maps the
selected files to pieces/bytes. Unselected pieces get a SKIP state so they are never requested,
verified, counted or advertised while seeding; `write_piece`/`prepare_dirs` skip unselected files,
progress and completion use the selected bytes, and `verify_existing` resumes against the same
selection. Magnet/ut_metadata selection and single-file torrents work; malformed or out-of-range
indexes exit 2 before any network I/O. The three-file fixture covers file-2-only (12/32 pieces),
`1,3`, `2-3`, `all`, magnet selection and the invalid cases.

### B-30 — Seeding policy (P2, S) — DONE

`--seed-ratio=<R>` (default 0 = no limit; parsed as thousandths so `1.5` is 1500) and
`--bt-stop-timeout=<SEC>` (default 0 = off) are flags and config keys. Payload is the selected bytes
— the whole torrent unless `--select-file` narrows it — so ratio = uploaded/payload. The seeder
shares an `Activity` (payload bytes served plus the last life sign); the seed loop runs when any of
`--seed-time`, `--seed-ratio` or `--bt-stop-timeout` is active, polls every 100 ms and stops on the
first that fires, and a policy ending mid-transfer hangs up after paying the upload bucket.
`--seed-time`, announce-while-seeding and upload rate limits are untouched. Tests: a paced leecher
proves a small ratio exits after ~49 KiB (5 s vs a 30 min seed-time), ratio=0 keeps seeding,
stop-timeout=1 ends 1.35 s after a real download with no leecher, the config keys apply and six
invalid values exit 2.

### B-31 — Priority pieces for streaming (P2, M) — DONE

`src/priority.blood` parses aria2's grammar for `--bt-prioritize-piece=<head[=SIZE],tail[=SIZE]>`
(bare keyword = 1M, K/M 1024-based, either order, at least one keyword) and converts the byte counts
to piece indexes with `ceil(bytes/piece_length)`, capped, with head winning overlaps. `claim_next`
asks for that head-then-tail list before the per-peer cursor ring, passing over DONE/CLAIMED and
B-29 SKIP pieces, so completion, `need` accounting and end-of-download checks are unchanged.
`--stream-piece-selector=default|head` picks the lowest free piece instead of the cursor ring;
other aria2 selectors are refused with exit 2. Both have config keys and `--help` text. Tests use a
seeder request log: head=64K requests 0-3 before the middle, head+tail gives 0-3,30,31 then the
middle, tail gives 28-31, resume never re-requests pre-verified head pieces, `--select-file` never
requests SKIPped pieces, the flagless order is unchanged, nine invalid values exit 2; 8 unit tests.
Documented caveats: priority is payload-wide rather than per-file, and with the default cursor
`head=` alone reproduces the ascending default on a single peer.

### B-32 — IPv6 (P2, M) — DONE

HTTP and DNS now speak IPv6: URLs like `http://[::1]:PORT/` parse with `Ipv6Addr` validation, the
`Host` header keeps its brackets (including through redirects), `dial` strips brackets for a literal
and tries every resolver address (A and AAAA sequentially, no Happy Eyeballs), and an IP literal is
never sent as SNI. 14 suite checks (single/segmented `[::1]` downloads, redirect, Host assertion,
bad brackets → exit 3, localhost AAAA/A fallback) plus 5 unit tests. Completing the item: `--enable-dht6` opens a real IPv6 DHT socket with BEP 32 `nodes6`/`values6`;
`--dht-entry-point6` supplies v6 routers (bracketed, bare or names); the routing table is
family-agnostic with `closest_in` filtering; `dht-nodes6.txt` persists bracketed v6 literals while
old v4 lines parse and cross-family lines are skipped; the seeder opens a parallel v6 acceptor on
`--listen-port`; and `--disable-ipv6` forces IPv4 (v6 literal URLs, including `.torrent`, exit 3;
AAAA answers are skipped; it overrides `--enable-dht6`). 24 suite checks (v6-only DHT lookup and
byte-exact payload, announce_peer to the ::1 node, bracketed persistence, dual-stack seeder
listener, --disable-ipv6) plus 4 unit tests. The UDP tracker over IPv6 remains out of scope
(HTTP/HTTPS trackers over v6 work through the URL path).

### B-33 — Client certificates, and an explicit insecure switch (P1, M) — BLOCKED (std.tls client API)

`--certificate` / `--private-key` (mTLS) and `--check-certificate=false` cannot be implemented with
the installed Blood 0.0.25: `tls.ClientConfig` exposes only `server_name`, `roots`, `alpn` and
`sig_schemes`; the client handshake answers a `CertificateRequest` with an empty Certificate list;
and server-chain verification is unconditional (`TrustStore` is the only trust input, with no
`insecure`/`skip_verify` option). This needs new std-lib TLS client API (client identity plus a
verification policy). No baria2 code was changed; revisit when the compiler exposes those knobs.

### B-34 — Proxy bypass and per-scheme proxies (P1, S) — DONE

`src/proxy.blood` picks the transport per request: `--https-proxy`/`--http-proxy` for the target
scheme, else `--all-proxy`, else the legacy `--socks`; a host matching `--proxy-bypass` (names,
`.domains`, IPv4/CIDR, comma/space separated) or any host under `--no-proxy` dials directly.
`net.open` and `worker.open_conn` ask it, so every redirect hop is re-evaluated. All proxies are
SOCKS5 endpoints (`host:port` or `socks5://…`; `http://…` exits 2); bad ports, an empty bypass list
and bad CIDRs exit 2 at parse time and for the config keys. `.onion` always goes through the proxy
(a bypass entry is ignored; `--no-proxy` + `.onion` exits 2), and a torrent over any configured
proxy is still refused (B-15). 40 suite checks (including a CONNECT log proving a bypassed host
never reaches the proxy) plus 7 unit tests.

### B-35 — A JSON-RPC subset for interoperability (P1, L) — DONE (documented subset)

`--enable-rpc` (default false), `--rpc-listen-port` (6800), `--rpc-listen-all` and `--rpc-secret`
expose an HTTP POST JSON-RPC 2.0 endpoint. Implemented: `aria2.addUri` (16-hex gid, `dir`/`out`
options, HTTP URIs), `aria2.tellStatus` (`status`, `totalLength`, `completedLength`,
`downloadSpeed`, `connections`, `errorCode` as aria2 strings), `aria2.getGlobalStat`,
`aria2.remove`/`forceRemove` and `aria2.getVersion`; the aria2 `token:<secret>` convention and
JSON-RPC error codes (-32601 unknown method, -32700 malformed JSON, code 1 unauthorized) are
honoured. A shared job board and `download.run_tracked` publish progress and cancellation on a
worker pool, so accepting and answering status never blocks a transfer; a normal CLI run is
unchanged. Out of scope in this subset, and documented in the README: XML-RPC, `system.*`,
pause/seek/resume, notifications and BitTorrent gids. 13 suite checks.

### B-36 — Follow a URL that is a torrent (P2, S) — DONE

`--follow-torrent` (default true, config key) follows a response whose `Content-Type` is
`application/x-bittorrent` (media type only, parameters ignored), else a `.torrent` URL suffix when
the type is absent, else a body opening with `d8:announce`. The finalized body is parsed as metainfo
before it is handed over, so a mislabeled file stays on disk with a note; a followed `.torrent` is
removed on success and kept after a failed payload run for resume; `--exec` runs from the engine on
each payload file, never on the `.torrent`, and `--checksum` is skipped for a followed torrent.
`--follow-torrent=false` saves the `.torrent` like any download (including `.torrent` URLs; the
proxy refusal is gated by the flag), while a torrent detected by Content-Type over a configured
proxy is refused. Because `torrent_engine.run_meta` needs `std.sys.Env`, the download only reports
`Outcome.follow` and `run_entry` (which owns Env) follows it; a JSON-RPC job refuses and keeps the
file. `--follow-metalink=true` exits 2 with a clear message, `=false` is accepted. 24 suite checks.

### B-37 — Parameterized URIs (P2, S) — DONE

`-Z` / `--parameterized-uri` (default false, config key `parameterized-uri`) expands `[START-END]`
(zero-padded to START's width: `[001-003]`, `[1-10]`), `[a-z]`/`[A-Z]` (inclusive single chars of
one case) and `{a,b,...}` groups (multiple groups fold left-to-right as a cartesian product) before
the batch planner. It applies to command-line URL arguments and to every `-i` entry, preserving
per-entry `dir`/`out`/limits and order; URIs without a pattern pass through unchanged. Unbalanced,
nested, reversed or mixed patterns are a usage error (exit 2) naming the whole URI, raised at the
top of `run()` so nothing is fetched first. `tests/server.py` gains `/seq/<name>.bin` (404 while a
`[`/`{` delimiter remains, proving literal behaviour without `-Z`); the suite covers numeric,
alphabetic, set-list and two-group cartesian expansions, padded ranges, a plain+parameterized mix,
an `-i` pattern, the config key and four invalid patterns.

### B-38 — Usenet/NNTP downloads: NZB + yEnc (P2, L) — DONE

Usenet is a new protocol family, not aria2 parity: aria2 has no NNTP client. The download model
fits the existing engine — articles are fetched independently by Message-ID from a provider's
NNTP server (RFC 3977) and written at their yEnc byte offsets — so the range planner's work-unit
queue, fixed connection pool, positional writes, sidecar resume, retries/backoff and rate limits
all carry over, and `net.open` already supplies TLS, certificate checks, IPv6 and SOCKS5.

MVP scope: local `.nzb` (minimal XML parser; std has none) → one provider over implicit TLS
(port 563) with AUTHINFO USER/PASS (RFC 4643) → `BODY <message-id>` with dot-unstuffing and
persistent connections → streaming yEnc decoder with CRC32 per part (CRC32 is not in std) →
positioned writes assembled into the output file with a resume sidecar → a connection pool
(`--nntp-connections`, separate from `-x`; provider plans cap concurrent connections) →
deterministic fixture in tests (TLS, auth, 430 missing article, dot-stuffing, connection count).

Later phases: NZB over HTTP URL, STARTTLS on port 119, command pipelining, backup/multi-provider
failover on 430, credentials via `.baria2.toml`/env. Out of scope for now: PAR2 verify/repair,
RAR/7z extraction, Newznab/indexer APIs, posting, XOVER browsing, COMPRESS DEFLATE.

Later phases — shipped (second pass, 44 new checks): `--nzb=` and a positional argument accept an
`http(s)://` URL, fetched through the normal HTTP plumbing (`--http-user`/`--http-passwd`, proxies,
`--ca-certificate`, `--disable-ipv6`, `--max-tries`; a 404/401 is exit 3, a TLS/DNS failure keeps
exit 6, a non-NZB body is exit 2); `--nntp-starttls` dials plain TCP, sends STARTTLS, requires 382
and handshakes on the same socket (default port 119 for a provider without one; 454/500 → exit 6);
`--nntp-pipeline=N` (default 1, max 8) keeps N `BODY` commands in flight per connection, replies
matched by Message-ID in order, and a 430 inside a pipeline leaves the other articles at their
own offsets (proved with `tests/nntp_pipelined_check.py`; `pipelined_max` 1 by default, 4 with
`=4`); `--nntp-server` is repeatable up to 4 with optional per-provider `#USER:PASS`, tried
strictly in order — a 430 or a dead/auth-failing provider moves the article to the next provider,
all-430 is exit 3, all-unreachable exit 6, more than 4 providers exit 2; `BARIA2_NNTP_SERVER`
(comma list), `BARIA2_NNTP_USER` and `BARIA2_NNTP_PASS` fill in when neither flag nor
`~/.baria2.toml` supplies them (flag > config > env; env is resolved only in `nntp.resolve_pool`,
never behind a fork). Fixture additions: `--starttls`, an HTTP(S) NZB server with auth, a
`--hide-id` list and the `pipelined_max` counter. Still out of scope: PAR2/RAR, Newznab, posting,
XOVER, COMPRESS DEFLATE.

What shipped: `src/nntp.blood` with a minimal NZB parser (file/segment/group tags, attributes and
entities), an RFC 3977 client over implicit TLS with AUTHINFO USER/PASS, persistent `BODY` with
dot-unstuffing, a streaming yEnc decoder with an in-project CRC32, positional `.part` writes with a
segment-format resume sidecar, and a `--nntp-connections` pool (default 4). CLI/config: `--nzb=FILE`
or a positional `.nzb`, `--nntp-server` (host and optional :port, default 563), `--nntp-user`,
`--nntp-pass`, `--nntp-connections`. Raw TLS is available in this toolchain through
`tls.io.Handshake.client` + `http.Socket.handshake` (no HTTP ALPN), so there was no capability
blocker; the dial honours `--disable-ipv6`. The deterministic fixture (`tests/nntp_server.py`, TLS,
AUTHINFO, a 430 article, dot-stuffing, yEnc escapes, a connection counter) backs 15 checks:
byte-exact assembly, a 2-connection pool over 8 articles, rejected AUTHINFO, 430 retried then exit 3,
truncation exit 7 followed by a byte-exact `-c` resume. The later phases listed above shipped in a
second pass; PAR2/RAR, Newznab, posting, XOVER and COMPRESS DEFLATE remain out of scope.

Risks: Blood's TLS is 1.3-only with RSA anchors (B-06/B-33) — a TLS 1.2-only or ECDSA-only
provider will not connect; yEnc is byte-exact (escapes, CRLF, dot-stuffing, partial last part)
and needs deterministic test vectors; no GC means streaming decode/assembly with bounded
buffers.

### B-39 — BitTorrent webseed (BEP 19 `url-list`) (P1, M) — DONE

A `.torrent` whose `url-list` carries HTTP mirror URLs is ignored today: a distro torrent that
relies on its webseed sits at 0 bytes while aria2c fetches the same payload at link speed
(measured 2026-12-28 against Debian DVD-1). The work is plumbing on top of what exists — treat the
`url-list` entries as extra HTTP ranges for pieces the swarm does not serve, with the range engine,
piece verification and sidecar resume already in place — plus the `--follow-torrent` interaction
and a fixture that serves a torrent over HTTP only.

What shipped (0.19.0): `src/webseed.blood` (`entries` filters the list to http(s) and resolves a
relative entry against the `.torrent` URL; `fetch` reads exactly one piece's byte range, requires
206 and a matching `Content-Range`, and refuses a mirror that ignores ranges) plus
`torrent_engine.webseed_worker` — one worker per mirror (max 4), claiming pieces through the same
shared state a peer uses (`claim_webseed` skips SKIP pieces and anything the mirror already failed
three times), writing only after the SHA-1 matches, paying both download buckets per chunk, obeying
`--select-file`, `--max-tries`/`--timeout`/`--connect-timeout`, the proxy rules and the resume scan.
`torrent_engine.run`/`run_with_base` resolve the base (`--follow-torrent` passes the URL the
`.torrent` came from); a webseed-only torrent no longer exits 7 with "no peers". Measured: 4 MiB
single-source torrent 2.3 s unthrottled vs 5.1 s at `--max-overall-download-limit=1M`; 16 pieces =
16 Range requests; a payload cut mid-piece resumed with exactly 5 requests and a byte-exact result;
`--select-file=1` on a 2-file torrent requested 4 of 8 pieces. 26 new checks (863 total) and a new
`tests/webseed_server.py` fixture (range/relative/corrupt/no-range/throttle/multi/request log).
Out of scope and unchanged: BEP 17 (`httpseeding`), multiple connections per mirror, UDP trackers
over the webseed, MSE/PE.

### B-40 — Move to Blood 0.0.26 and refresh `package.lock` (P1, S) — DONE

The 0.19.0 CI run installed Blood 0.0.26 (the installer resolves "latest") and `blood pkg fetch`
refused the lock: `package.lock: 'http' exceeds its package.blood edge: the ref pin (expected
refs/tags/v0.0.26 for toolchain 0.0.26; run blood pkg update)`. Every dependency is pinned to
`refs/tags/v0.0.25`, the compiler the suite was validated on, so `ci.yml` now pins exactly that
version instead of following HEAD. Moving forward: install 0.0.26, `blood pkg update`, read the
shipped `UPGRADE.md` and `api-diff.txt`, rebuild, run the full suite on it, then bump the pin in
`ci.yml` and `BLOOD_PIN` in `install.sh` in one commit, so a bisect lands on a tree that builds
with the compiler it declares.

What shipped (0.19.1): `blood pkg update` on 0.0.26 rewrote the lock (five deps from
`427981f4d5a5` to `5e39bf1df33b`, `refs/tags/v0.0.26`); `blood rewrite --to 0.0.26 --from
0.0.25` found 0 files to change, `blood check` and `make` are clean and the suite is
`passed: 863   failed: 0` on the new compiler. `ci.yml` (`BLOOD_VERSION`), `install.sh`
(`BLOOD_PIN`), README, CONTRIBUTING and the install examples all pin 0.0.26 in the same commit.
0.0.26's `UPGRADE.md` breaking list (silent `{ CONST }` patterns, `bytes.Writer` removal,
`MmapAdvice` -> `AccessAdvice`, `ClientReactorCore` signature changes) touches nothing this tree
uses. Verified that `tls.ClientConfig` is unchanged (no client identity, no insecure switch, no
session-ticket input), so B-06 and B-33 stay blocked on the toolchain rather than on this project.

## Refatoração pós-revisão (2026-12-28)

A revisão completa (6 shards, 90 findings consolidados: 6 P0, 21 P1, 39 P2, 36 P3) está em
[`review-2026-12-28.md`](review-2026-12-28.md) e a proposta executável em
[`refactor-proposal.md`](refactor-proposal.md). Seis dos P0/P1 foram provados com o binário
0.19.1 (truncamento em chunked e no fallback de HEAD, escrita fora do `-d` por URL e por
`.torrent`, trap em download de 0 byte e em `limit.refill`). As fases abaixo são os itens; cada
uma é comportamento-preservante exceto pelo bug que ela conserta, com critério de aceite
executável no documento.

### B-41 — F1: comprimento, fim de corpo e escrita (P0, M) — DONE
Fechou R-01/R-02/R-03/R-09/R-28 (revisão 2026-12-28). O que mudou:
- `net.read_line` distingue linha vazia legítima de EOF no meio da linha; o decodificador
  chunked recusa linha de tamanho ilegível e `parse_hex` recusa 17 dígitos (era trap de
  overflow, agora é `None`).
- `http.range_total` (tamanho real de um 206, lido de `Content-Range`) e `http.range_starts_at`
  (o 206 começa onde pedimos) são a regra única usada pelo probe de HEAD 405 e pelo worker de
  range; `http.body_complete` é a regra de "chegou o que foi anunciado" usada por `read_body_all`.
- `download.last_byte` + `persist_single`: um corpo de 0 byte grava um segmento `[0, 0)` em vez
  de trapar em `total - 1`; `download_stream` lê só até o comprimento declarado (um par
  keep-alive não fecha a conexão, então "ler até EOF" travava).
Provas: 5 checks novos de fixture (`/zero.bin`, `/chunked-trunc.bin`, `/chunked-badsize.bin`,
`/head405.bin`, `/wrong-range.bin`) + 3 testes unitários (`baria2.http.*`), suíte
`passed: 876   failed: 0` neste commit. Medido antes/depois com o binário 0.19.1: 0 byte
101 → 0; chunked cortado 0 → 7; HEAD 405 1 B → 1 MiB byte-exato.

### B-42 — F2: nomes que vêm de fora (P0, S) — DONE
Fechou R-06/R-11/R-55 (revisão 2026-12-28). O que mudou:
- `filename.sanitize` é a regra única (vazio, `.`, `..`, `/`, `\`, NUL) e passou a ser usada
  nos três lugares onde ela faltava: `url.filename` (o leaf é percent-decodificado depois do
  split, então `%2e%2e%2f` só aparecia no nome), `worker.output_name` (o `-o` inline tinha a sua
  própria condição) e `torrent.layout` (`name` e cada componente de `path`).
- Um `.torrent` que nomeia componente fora do `-d` é recusado com erro que diz qual componente
  (exit 3), não reparado silenciosamente.
- `filename.param` divide parámetros respeitando aspas: `filename="a;b.txt"` devolve
  `a;b.txt` (antes devolvia `"a` e caía no nome da URL).
Provas: URL `…/names/%2e%2e%2fescape.bin` → `index.html` dentro do `-d`, nada fora;
`.torrent` com `path: ["..","escape.bin"]` → exit 3, nada escrito; 5 checks de fixture + 3
unitários (`baria2.filename`, `baria2.url`, `baria2.worker`), suíte `passed: 883 failed: 0`.

### B-43 — F3: nada aborta o processo (P1, M) — OPEN
Fecha R-04/R-05/R-15/R-16/R-24/R-41/R-49/R-56/R-59 com `src/safe.blood` (mul/add/last_byte/
parse_port em `Option`) e um `limit.parse_size` único. Aceite: `tests/probes_traps.sh` sem
nenhum 101 (CLI, RPC, peer e datagrama DHT hostis).

### B-44 — F4: motor BitTorrent — prazo, posse e contabilidade (P1, M) — OPEN
Fecha R-07/R-08/R-25/R-26/R-29/R-42/R-43/R-44/R-62: deadline por operação, `Failures` por peça,
`claim_next -> (idx, owned)`, `mark_done -> bool`, `pieces.bit_at` único. Aceite: seeder lento
(>60 s) completa; peça corrompida não trava; contagem não duplica no endgame.

### B-45 — F5: transporte HTTP — prazos, head e proxies (P2, M) — OPEN
Fecha R-30..R-36, R-71, R-72: `send_all` de verdade no SOCKS, EOF ≠ WouldBlock, `write_all` e
handshakes com `--timeout`, `head_end` sobre o head concatenado, bypass `*`/`*.x`, `parse_spec`
case-insensitive, 416 terminal.

### B-46 — F6: identidade, credenciais e cache (P2, M) — OPEN
Fecha R-10/R-14/R-21/R-22/R-23/R-38/R-39/R-40/R-37: sem `Authorization` em redirect cross-host,
netrc `default`, BEP 10 com o id certo, cache de trackers em wall clock, `private=1` sem DHT/PEX,
announce com `left`/`event` reais, `action=3`, profundidade do bencode.

### B-47 — F7: NNTP e RPC — parar, retomar, não travar (P2, M) — OPEN
Fecha R-45/R-46/R-47/R-48/R-54/R-58/R-86: `parse_tag` sem laço infinito, sidecar inválido
reinicia com mensagem, dot-unstuffing na ordem certa, SIGINT no NNTP, accept/recv com deadline no
RPC.

### B-48 — F8: CLI, fila e limites agregados (P1, M) — OPEN
Fecha R-17/R-18/R-50/R-51/R-52/R-74..R-79/R-81..R-85: `-j` paraleliza de verdade, um
`limits_for` que respeita o agregado, `--listen-port=0`, `-Z` com mirrors, URL posicional com `-i`,
mensagem real de proxy. Aceite medido: `-j 1` vs `-j 2` ≈ 4 s vs 2,2 s; 10×1 MiB a 1M ≥ 8 s.

### B-49 — F9: higiene (DRY residual e código morto) (P3, S) — OPEN
Apaga `cache.age/tick`, `has_any`, `contains_head_end`, `write_all_at` duplicado, unifica
`progress.percent` e os nomes `put_u32`/`put_be32`. Sem mudança de comportamento; suíte verde.

## Not planned, and why

- **Metalink** (9 options): the format is moribund and nobody in this workflow publishes `.meta4`.
  Mirrors are already handled by the input file, which is one line per URL.
- **FTP / SFTP** (8 options): an entire second protocol with its own control channel, for a
  transport that HTTP plus BitTorrent plus SOCKS already covers.
- **XML-RPC** (half of the `--rpc-*` surface): JSON-RPC covers the same clients with a fraction of
  the code.
- **`--event-poll`, `--max-mmap-limit`, `--show-console-readout`, `--truncate-console-readout`,
  `--auto-save-interval`, `--optimize-concurrent-downloads`**: runtime or output plumbing whose
  absence is not felt. The last one is B-03 under another name.
- **`--piece-length` and `--bt-piece-length`**: the torrent dictates piece length; overriding it is
  how you end up unable to seed.

## Fixed, kept here as context

- A 134 ms floor per download, caused by the progress loop sleeping 120 ms and noticing completion
  only on the next wake-up (0.15.0).
- `recv_from` filling only a buffer that starts empty, which made every DHT datagram invisible (0.13.0).
- A 20 s SOCKS5 handshake stall from discarding the surplus bytes of the CONNECT reply (0.14.0).
- `--seed-time=0` rejected despite being the default (0.12.0).
- CI hiding a failed toolchain download because `curl | sh` exits 0 (0.9.0).
