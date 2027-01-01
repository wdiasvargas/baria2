# Changelog

All notable changes to baria2. The project follows a phase-per-milestone rhythm; each
phase lands with tests that prove the behaviour end to end.

## [0.19.1] — 2026-12-28

### Changed
- Blood 0.0.26 (was 0.0.25): `blood pkg update` moved the five dependencies from
  `427981f4d5a5` to `5e39bf1df33b` and the lock now pins `refs/tags/v0.0.26`. No source rewrite
  was needed — `blood rewrite --to 0.0.26 --from 0.0.25` reported 0 files, `blood check` and a
  full release build are clean, and the suite is `passed: 863   failed: 0` on the new compiler.
  `ci.yml` pins `BLOOD_VERSION=0.0.26`, `install.sh` pins `BLOOD_PIN=0.0.26`, and README,
  CONTRIBUTING and the install examples say 0.0.26.
- 0.0.26 changes nothing in `tls.ClientConfig` (still only `server_name`, `roots`, `alpn`,
  `sig_schemes`), so B-06 (session resumption) and B-33 (client certificates, explicit insecure
  switch) remain blocked on the toolchain, not on baria2 plumbing.

## [0.19.2] — 2026-12-31

### Changed
- Blood 0.0.29 (was 0.0.26): `blood pkg update` moved the five dependencies from
  `5e39bf1df33b` to `e81cbcb1b714` and the lock now pins `refs/tags/v0.0.29`. `Grant` now needs
  `source` (`package.blood` carries `source: .Blood`), and `blood rewrite --to 0.0.29 --from
  0.0.26` reported 0 files to change (two notes for the new defaulted `tls.ClientConfig.groups`).
  `http.Socket.*` and `tls.io.Handshake.*` now hold the `tls.Tls` service: `needs { tls.Tls }` is
  threaded through `src/*.blood` (98 definitions in 14 files), `main` provides `tls.Unaudited`
  beside `std.sys.Host`/`std.tasks.PoolTasks` (the root's own `needs` must not name a service it
  provides), and `tls.io.Handshake.client`'s new `fails { tls.Error }` is mapped in `net.open`
  (`OpenError.Certificate`) and `nntp.connect` (`oops(6, …)`). `blood check`, `make` and `make
  docs-check` are clean; `blood lint` reports 255 advisories; the suite is
  `passed: 883   failed: 0` on the new compiler. `ci.yml` (`BLOOD_VERSION` ×3), `install.sh`
  (`BLOOD_PIN`), README, CONTRIBUTING and the project page pin 0.0.29 in the same commit.

### Fixed
- A 0-byte body no longer aborts the process. `write_stream_state` and the three checkpoint
  blocks of the single-connection path computed `total - 1` (an unsigned trap) and
  `download_stream` waited for EOF on a keep-alive peer that had already sent its whole body, so
  `baria2 http://host/empty` exited 101 (or, after the arithmetic fix, 7) and left a `.part`
  behind. The inclusive last offset is now `download.last_byte` (empty body = `[0, 0)`), the four
  copies of the control-file writer are one `persist_single`, and the stream reads only up to the
  declared length.
- A chunked body that stops before its terminal `0` chunk is a failure, not a short success.
  `net.read_line` now separates "blank line" from "peer closed mid-line" (it returned 0 for
  both), the decoder refuses an unparseable size line instead of treating it as `0`, and
  `parse_hex` refuses a 17-digit size instead of trapping on the multiply.
- `HEAD` refused with 405/501 falls back to `Range: bytes=0-0`, and the size is read from
  `Content-Range` (`http.range_total`), not from the reply's `Content-Length` — the fallback used
  to finish a 1 MiB download at one byte and report success.
- A `206` that starts at the wrong offset is refused (`http.range_starts_at` in the ranged
  worker) instead of being written over the segment and counted as complete.
- `http.read_body_all` returns `None` when fewer bytes arrive than announced
  (`http.body_complete`), so a short tracker/NZB/S3 reply is an error rather than a truncated body.
- New fixture endpoints and checks: `/zero.bin`, `/chunked-trunc.bin`, `/chunked-badsize.bin`,
  `/head405.bin`, `/wrong-range.bin`, plus three unit tests for `body_complete`, `parse_hex` and
  the range helpers. Suite: `passed: 876   failed: 0`.

- A name that comes from outside the binary can no longer leave `-d`. Three rules used to
  disagree about what a filename is: `url.filename` percent-decoded the leaf *after* splitting
  the path (so `%2e%2e%2f` and `%2F` became separators), the `.torrent` layout joined `name` and
  every `path` component as-is (`["..","..","x"]` walked two levels up), and `-o` was checked
  with its own inline condition. Now `filename.sanitize` is the single rule and the three call
  sites use it: an unusable URL leaf falls back to `index.html`, an unusable `-o` falls back to
  the URL leaf, and a `.torrent` that names a component outside `-d` is refused with
  `file path component is not a usable name: <component>` (exit 3) instead of being repaired.
- `Content-Disposition` parameters are split on `;` only outside quotes, so
  `filename="a;b.txt"` yields `a;b.txt` instead of `"a` and a fallback name.
- Suite: `passed: 883   failed: 0` (+5 fixture checks and +3 unit tests: the URL leaf, the
  quoted semicolon and `output_name`). Fixture `/names/<leaf>` serves any leaf so the traversal
  reaches the naming rule instead of a 404.

### Added
- `tests/check_docs.py` (`make docs-check`, and a CI step): the README flag table, every flag on
  the project page, the version the page advertises and the backlog items the Roadmap names must
  agree with the binary and with `docs/backlog.md`. The documents drift silently otherwise — a
  renamed flag keeps its row and a shipped limitation keeps its bullet.
- `docs/protocols.md` documents the BEP 19 webseed request/verify path; `docs/testing.md` lists
  `tests/webseed_server.py`.

### Fixed
- README: the Limitations section still said BitTorrent had no `ut_pex`, no endgame and no
  rarest-first picking (all shipped in 0.18.0), the Roadmap repeated work that was already done,
  and the flag table silently lost ten flags — `--http-user`/`--no-netrc` sat behind malformed
  rows (`||` instead of `|`), and `--header`, `--user-agent`, `--allow-overwrite`,
  `--auto-file-renaming`, `--remote-time`, `--conditional-get`,
  `--content-disposition-default-utf8`, `--follow-metalink`, `-Z/--parameterized-uri` and
  `--bt-load-saved-metadata` were documented only in prose.
- `docs/index.html`: advertised 0.18.0, called webseed unimplemented, and carried a stale test
  count (790) and module/line count.

## [0.19.0] — 2026-12-28

### Added
- B-39 (BitTorrent webseed, BEP 19): a `.torrent` whose `url-list` carries HTTP(S) mirrors now
  downloads from them. The list is read as one string or a list of strings (non-string entries
  ignored), and a relative entry resolves against the URL the `.torrent` came from — a local
  `.torrent` has no base, so its relative entries are dropped instead of guessed. Each mirror is
  one worker that claims pieces exactly like a peer and fetches that piece's byte range over HTTP;
  the piece is written only after its SHA-1 matches, so a mirror can never corrupt the payload, and
  a piece a mirror fails three times is left to the swarm. The mirror's bytes pay the shared
  download buckets (`--max-overall-download-limit`), obey `--select-file`, `--max-tries`,
  `--timeout`, `--connect-timeout`, the proxy rules and the resume scan. Measured on a 4 MiB
  single-source torrent: 2.3 s unthrottled against 5.1 s at `--max-overall-download-limit=1M`;
  16 pieces produced exactly 16 Range requests; a payload cut mid-piece resumed by fetching only
  the 5 missing pieces. A webseed-only torrent no longer exits 7 with "no peers". 26 new suite
  cases (863 total) and a new `tests/webseed_server.py` fixture.
- B-38 later phases (Usenet): `--nzb` and a positional argument accept `http(s)://` URLs (fetched
  with the normal HTTP plumbing; 404/401 exit 3, non-NZB body exit 2, TLS/DNS failure exit 6);
  `--nntp-starttls` dials plain TCP, requires 382 and handshakes on the same socket (default port
  119; 454/500 exit 6); `--nntp-pipeline=N` (default 1, max 8) keeps N `BODY` commands in flight per
  connection with replies matched in order and a 430 inside the pipeline leaving the other
  articles at their offsets; `--nntp-server=HOST[:PORT][#USER:PASS]` is repeatable up to 4 and
  tried in order — a 430 or a dead/auth-failing provider moves the article to the next one (all-430
  exit 3, all unreachable exit 6); `BARIA2_NNTP_SERVER` (comma list), `BARIA2_NNTP_USER` and
  `BARIA2_NNTP_PASS` fill in when neither flag nor `~/.baria2.toml` supplies them. Measured:
  `pipelined_max` 1 by default, 4 with `=4`; a 2-connection pool issues 2 STARTTLS upgrades. 44 new
  suite cases and a new `tests/nntp_pipelined_check.py` offset verifier.

### Fixed
- `tests/upload_server.py`: the multipart parser no longer `strip()`s a chunk body, so a body whose
  last byte is `0x0a` or `0x0d` is no longer shortened by one byte (a 300-byte body arrived as 299
  and the client failed its digest check with exit 32 — the intermittent `build-and-test
  (ubuntu-latest)` CI failure). The framing removes exactly one CRLF at each end of a part. Two
  regression cases pin a body ending in `0x0a` and `0x0d` (suite: 837 total).
- `src/upload.blood`: the post-upload `sha256_hex` advances by the bytes actually read, so a short
  read cannot skip a gap and report a false digest mismatch.

### Changed
- `install.sh` works on Ubuntu 20.04 (focal, the Kasm desktop image): the apt path now asks
  `apt-cache policy` which versioned clang has a candidate >= 16 (focal-updates ships `clang-18`;
  before, the script installed plain `clang`, which on focal is 10, and stopped), falls back to
  `apt.llvm.org` for a codename whose archive has none, and upgrades an old git through
  `ppa:git-core/ppa` because `blood pkg fetch` runs `git config --show-scope` (git 2.26+; focal
  ships 2.25). When `$SHELL` is unset (docker exec, cron) the PATH block now picks the login shell
  from `/etc/passwd` instead of writing no rc file. Verified end to end in `ubuntu:20.04` as root
  and as `kasm-user` with passwordless sudo: clang 18, git 2.50, built and installed
  `baria2 0.18.0 (Blood)`; Debian 12 (clang 16 path), Debian 13 and a clean macOS HOME still pass.
- `install.sh` is now a one-command, idempotent bootstrap. Run from anywhere (`sh` on the downloaded
  script) it fetches the source into `~/.cache/baria2/src` and re-executes itself there; it
  installs the missing build prerequisites (Clang >= 16, `lld`, `make`, `binutils`, `git`, `curl`)
  through the system package manager — apt/dnf/yum/pacman/zypper/brew, via `sudo` when not root —
  instead of stopping with instructions (`--no-deps` keeps the old behaviour of only printing the
  commands); running as root installs into `/usr/local/bin`; the installed binary is verified
  (`--version`) and `~/.local/bin` is added to `~/.profile` plus `~/.zshrc`/`~/.bashrc` when it is
  not on `PATH` (`--no-path` disables). Verified end to end on a fresh `HOME` on macOS arm64
  (clang 21) and on a Debian 13 x86_64 host with no compiler (apt installed clang 19); new CI job
  `installer-clean` runs the script inside a pristine `debian:12` container.

## [0.18.0] - 2026-12-28

### Added
- B-22: HTTP authentication — `--http-user` / `--http-passwd` for Basic and Digest (MD5/SHA-256,
  `qop=auth`, `opaque`, stale-nonce retry), `.netrc` (`$NETRC`/`$HOME/.netrc`) with `--no-netrc`,
  CLI-over-file precedence, and exit 3 on failure. 12 new suite cases, including range-request
  downloads through the auth challenge.
- B-04: drop a stalled connection after 15 s of silence and retry the remaining range on a
  fresh connection (was a 45 s read deadline tying up the segment). 1 new suite case with a
  30 s first-range stall: the download recovers in ~16 s with the full content.
- B-15: `--socks` refuses a torrent or magnet with exit 2 and a clear message instead of
  letting DHT/`udp://` trackers and peer traffic bypass the proxy; HTTP(S) downloads keep using
  the proxy. 3 new suite cases.
- B-18: `.github/workflows/bench.yml` now also runs weekly (`0 6 * * 1`), falls back to the
  documented defaults when the dispatch inputs are empty, and keeps the CSV/JSON artifacts for
  90 days. Verified locally with `./tests/bench.sh --size 8 --conns 1 --runs 1`.
- B-01/B-02: HTTP/1.1 keep-alive. Upload workers keep one connection across chunks (drain the
  reply body first); download workers keep one connection across the segments they pull.
  `Connection: close` responses, 401 challenges, redirects, stalls and undelimited bodies drop the
  socket and reconnect. Upload benchmark: 571/572/568 -> 561/801/798 MiB/s at concurrency 1/2/4;
  downloads drop from 17 to 5 TCP connections for 8 ranges over 2 workers (plain and TLS).
  14 new suite cases (192 total).
- B-19: CI matrix now runs on `ubuntu-latest` and `ubuntu-24.04-arm`; both jobs are green
  (ARM64 2m56s, x86_64 3m05s). Windows is not possible yet: the Blood installer publishes only
  macos-arm64, linux-x86_64 and linux-arm64.
- B-33 (blocked): client certificates and `--check-certificate=false` need a Blood std-lib TLS
  client API that 0.0.25 does not have (`tls.ClientConfig` has no identity field, the handshake
  sends an empty Certificate, and verification cannot be disabled). Documented, not faked.
- B-05: jittered exponential backoff for download retries — `src/backoff.blood` exposes
  `window_ms(attempt)` (100 ms, doubling, capped at 2 s) and `delay_ms(attempt, draw)` (equal
  jitter in [window/2, window]); `do_fetch` and `download_segment` use it, so 16 workers no longer
  retry in lockstep. Attempt budgets and exit codes unchanged; 3 unit tests run through
  `blood test` (195 suite cases total).
- B-03: adaptive splitting — `segment.plan()` now cuts the file into ~4 work units per configured
  `-s` split (min-split floor, 256-unit cap, remainder spread over the first units); the fixed
  connection pool pulls from the shared queue, so a throttled connection only holds its own unit.
  `-s 1` keeps its one-request meaning; a unit completed by an earlier run now counts as finished
  instead of being silently skipped. 14 new suite cases (206 total).
- B-29: `--select-file=<1,3-5|all>` selects files inside a multi-file torrent. Unselected pieces
  are marked SKIP (never requested, verified, reported or advertised while seeding), progress and
  resume use the selected bytes, and selection works for magnet/ut_metadata downloads too. 19 new
  suite cases (214 total).
- B-10: per-chunk digests in the resume sidecar. The control file gains a trailing
  `chunks N` / `chunk <idx> <offset> <len> <sha256>` block (old sidecars still parse and fall back
  to the size check); a resume re-hashes sealed 1 MiB chunks, rewinds to the first bad chunk and
  re-fetches from there while keeping the intact prefix. Checkpoints seal new digests every 4
  ticks. 15 suite cases + 10 `blood test` units (224 total).
- B-11: `--upload-style=s3` (default `custom`) speaks S3/OpenStack multipart: CreateMultipartUpload
  (`?uploads`), UploadPart (`?partNumber=&uploadId=`, ETag captured), CompleteMultipartUpload
  (part list in order with the ETags) and AbortMultipartUpload on a fatal part/completion. 4xx is
  fatal, 5xx retries, no sidecar; the SigV4 insertion point is marked. S3 mock + 11 suite cases
  (4-part byte-exact upload, single completion, abort-on-refusal, custom contract still default),
  239 total.
- B-14: Kademlia DHT — new `src/dhttable.blood` (160-bit XOR, k = 8 buckets, insert/refresh,
  evict after three missed queries, closest-N across buckets) and an iterative `find_peers`
  (alpha = 3 in flight, 64-node shortlist, stops when the k closest answered or three rounds find
  nothing closer), replacing the bounded breadth-first walk. DHT-only magnet, announce while
  seeding and the local server are preserved. 16 `blood test` units plus a 40-hop chain integration
  case (the old lookup stops at depth 24; the new one reaches 39 and downloads byte-exact), 246
  suite cases total.
- B-23: retry/timeout knobs — `--max-tries`, `--retry-wait`, `--timeout`, `--connect-timeout` and
  `--lowest-speed-limit` plus the matching `~/.baria2.toml` keys. Defaults: 4 tries, 0 retry-wait,
  15 s read, 60 s connect, no speed floor. `TlsPolicy` carries `read_ms`/`connect_ms` so HTTP reads,
  uploads, trackers and dials inherit them; `Retry` threads through probe/do_fetch/download_segment/
  download_stream; retry-wait is a floor under the B-05 jitter; lowest-speed aborts on one-second
  windows with exit 7. 33 suite checks + 2 unit tests (287 total).
- B-24: file policy — `--allow-overwrite` (false), `--auto-file-renaming` (true), `--remote-time`,
  `--conditional-get` and `--content-disposition-default-utf8`, plus the config keys. The target is
  resolved before any write (replace in place, next `name.N.ext`, or refuse with exit 13 when both
  are off); a `-c` `.part`+`.baria2` pair keeps its name; `If-Modified-Since`/304 is a successful
  no-transfer; `Last-Modified` sets the local mtime; `filename*` decodes as ISO-8859-1 by default
  and UTF-8 with the flag, refusing `..`/separators. New `src/filename.blood` and `src/httptime.blood`.
  43 suite assertions + 7 unit tests (331 total).
- B-28 (metadata-only + save): `--bt-metadata-only` stops after the info dictionary and writes
  `<infohash>.torrent` (or `--out`) without requesting payload; `--bt-save-metadata` keeps
  downloading and also caches the .torrent. `torrent.to_torrent` rebuilds announce/announce-list
  plus the byte-identical info dict (same infohash). Tests cover .torrent validity, the saved
  torrent downloading byte-exact, and the payload being untouched. `--bt-load-saved-metadata`
  reuses a cached `<infohash>.torrent` (in `--dir`, then `~/.cache/baria2`) when the parsed infohash
  matches, skipping the tracker/DHT metadata walk; misses, I/O errors, corruption and infohash
  mismatches fall back to the network, and a metadata-only hit returns 0 without I/O. 23 new suite
  cases (370 total).
- B-27: verify-only — `--check-integrity` / `--hash-check-only` hash what is already on disk and
  exit without transferring. New `src/verify.blood` (no Net capability) resolves a URL target to
  its output/.part or uses a local path, checks `--checksum` and the sidecar size (0/32/18/9), and
  resolves a magnet only from B-28's saved .torrent (else 3). `torrent_engine.scan_pieces`/
  `verify_only` list corrupted/missing piece indexes (exit 7 incomplete, 0 complete) without
  announce/peer/seed or writing a .part. 21 suite checks + 1 unit test (401 total).
- B-34: proxy bypass and per-scheme proxies — `--http-proxy`, `--https-proxy`, `--all-proxy`
  (SOCKS5 endpoints; an `http://` spec exits 2), `--proxy-bypass` (names, `.domains`, IPv4/CIDR)
  and `--no-proxy`, with config keys. Selection per request: scheme-specific → all-proxy → legacy
  `--socks`; a bypass/no-proxy host dials directly; every redirect hop is re-evaluated. `.onion`
  always goes through the proxy (a bypass entry is ignored; `--no-proxy` + `.onion` exits 2), and a
  torrent over any proxy is still refused (B-15). New `src/proxy.blood`; 40 suite checks + 7 unit
  tests (433 total).
- B-35: JSON-RPC subset — `--enable-rpc`, `--rpc-listen-port` (6800), `--rpc-listen-all` and
  `--rpc-secret`; HTTP POST JSON-RPC 2.0 with `aria2.addUri`, `tellStatus`, `getGlobalStat`,
  `remove`, `forceRemove` and `getVersion` (token auth, 16-hex gids, aria2-style status strings).
  A shared job board plus `download.run_tracked` publish progress and cancellation on a worker
  pool, so accept/tellStatus never blocks a transfer. Subset limits: HTTP downloads only; no
  XML-RPC, `system.*`, pause/seek, notifications or BitTorrent gids. 13 suite checks (438 total).
- B-06 (blocked): TLS session resumption needs a std-lib API that Blood 0.0.25 does not have —
  `blood map --sig tls` shows the record-layer `Session.seal/open` but no resumption ticket/cache,
  and `tls.ClientConfig` has no session input, so the ClientHello cannot resume. Documented, not
  faked (same family of gap as B-33).
- B-30: seeding policy — `--seed-ratio=<R>` (0 = no limit; compared as thousandths) and
  `--bt-stop-timeout=<SEC>` (0 = off), with config keys and defaults. Payload is the selected bytes
  (the whole torrent unless `--select-file` narrows it), ratio = uploaded/payload; the seeder
  shares an `Activity` (bytes served + last sign) and the seed loop runs when any of `--seed-time`,
  ratio or stop-timeout is active, polling every 100 ms and stopping on the first that fires; a
  policy ending mid-transfer hangs up after paying the upload bucket. Tests: ratio exits after
  ~49 KiB served (5 s vs a 30 min seed-time), ratio=0 keeps seeding, stop-timeout=1 ends 1.35 s
  after completion, config keys and six invalid values (481 total).
- B-09: `--exec=<COMMAND>` (repeatable, plus config keys) runs after a successful transfer with
  the finalized file path appended as the last argument; commands are split on whitespace without
  a shell (quoted tokens keep spaces). Hooks run only when a payload was produced (not on failure,
  checksum rejection, verify-only, metadata-only, a 304 or an already-complete torrent), are waited
  for, and a nonzero exit prints a warning without changing the download exit; HTTP/batch/RPC and
  torrent selected files share the runner. An empty value exits 2 (491 total).
- B-12: upload from stdin — `--file=-` spools stdin to `<dir>/baria2-stdin.bin` with a 1 MiB
  loop, then runs the normal chunk planner (custom and S3 paths, rate limits and concurrency
  unchanged); the session derives from the body SHA-256, the name from `--out` or `stdin.bin`, an
  empty stdin exits 2 before any I/O, and the spool is removed on success / kept with its sidecar on
  failure for replay-resume. Chunk hashing now reads each chunk from disk through one 1 MiB buffer
  and computes SHA-256 while appending (custom `X-Chunk-SHA256` and S3 parts use the same bytes);
  retries rebuild from disk, so an 8 MiB chunk is never held twice. 12 suite checks (507 total).
- B-32 (HTTP/DNS IPv6; DHT6 pending): bracket-aware URL parsing validated with `Ipv6Addr`, the
  `Host` header re-bracketed through redirects, dial strips brackets and tries every resolver
  address (A and AAAA sequentially — no Happy Eyeballs), and an IP literal becomes
  `ServerName.Ip4/Ip6` so it is never sent as SNI. `tests/server.py --host ::1/--ipv6`; 14 suite
  checks (single/segmented `[::1]`, redirect, Host assertion, bad brackets → exit 3, localhost
  AAAA/A fallback) + 5 unit tests (534 total). `--enable-dht6`/`--dht-entry-point6`/
  `--disable-ipv6` and UDP-over-IPv6 remain.
- B-20: friendly SIGINT and per-connection progress. New `src/sigint.blood`: the first Ctrl-C latches
  a stop flag honoured at chunk/work-unit boundaries, checkpoints the `.part`+`.baria2`, prints
  `interrupted; … rerun with -c to resume`, stops an `-i` queue and exits 7 (the `--log` final
  record carries error 7); a second Ctrl-C exits at once with 130 (documented: this runtime's
  `Signals.close` leaves SIGINT ignored). The RPC path arms no watcher. Each worker registers
  `{id,bytes,speed}` (~500 ms); the human line appends `#0=…/s` only when 2+ connections moved, and
  the `--log` record gains a `workers` array with 2+ rows, keeping the B-25 shape otherwise. 14
  checks (527 total).
- B-31: priority pieces for streaming — `--bt-prioritize-piece=<head[=SIZE],tail[=SIZE]>` (bare
  keyword = 1M, K/M 1024-based, either order; converted to piece indexes with ceil and a cap, head
  wins overlaps) and `--stream-piece-selector=default|head` (other selectors refused), both config
  keys. `claim_next` asks for head then tail pieces before the per-peer cursor ring, passing over
  DONE/CLAIMED/B-29-SKIP pieces so completion accounting is unchanged. Tests use a seeder request
  log: head=64K requests pieces 0-3 before the middle, head+tail gives 0-3,30,31 then the middle,
  tail gives 28-31, resume never re-requests pre-verified head pieces, --select-file never requests
  SKIPped pieces, the flagless order is unchanged and nine invalid values exit 2; 8 unit tests (580
  total). Documented caveats: priority is payload-wide rather than per-file, and with the default
  cursor `head=` alone matches the ascending default on a single peer.
- B-36: follow a URL that is a torrent — `--follow-torrent` (default true, config key) decides on
  the response `Content-Type: application/x-bittorrent` (media type only), else the `.torrent` URL
  suffix, else a body starting with `d8:announce`; the finalized body is parsed as metainfo before
  being handed to the engine (a mislabeled file stays on disk), the followed `.torrent` is removed
  on success and kept on a failed payload run, `--exec` runs per payload file and `--checksum` is
  skipped. `--follow-torrent=false` saves the `.torrent` like any download (including .torrent URLs;
  proxy refusal is gated by the flag), while a torrent detected by Content-Type over a proxy is
  refused. The download reports `Outcome.follow` and `run_entry` (which owns Env) follows it; an
  RPC job refuses with the file saved. `--follow-metalink=true` exits 2, `=false` is accepted. 24
  suite checks (577 total).
- B-21: streaming md5 — new `src/md5.blood` implements RFC 1321 incrementally (`State` with
  a,b,c,d,total,fill,buf[64], update/finish/hex, 32-bit wrap arithmetic, correct 0x80+length
  padding across two blocks); unit tests match `std.crypto.md5` for every length 0..255 and a 3 MiB
  body fed at cuts of 1..1048576 bytes, plus the RFC vectors. `checksum.blood` hashes md5 through it
  in the same 1 MiB loop as sha-1/sha-256, so the 512 MiB refusal and read-whole path are gone; a
  600 MiB sparse file verifies (and a wrong digest exits 32). 11 suite checks (609 total).
- B-32 (DHT/IPv6, completing the item): `--enable-dht6` opens an IPv6 DHT socket with BEP 32
  `nodes6`/`values6`, `--dht-entry-point6` supplies v6 routers (bracketed, bare or names), the
  routing table stays family-agnostic with `closest_in` filtering, `dht-nodes6.txt` persists
  bracketed v6 literals (old v4 lines parse; cross-family lines are skipped), the seeder opens a
  parallel v6 acceptor on `--listen-port`, and `--disable-ipv6` forces IPv4 (refuses v6 literal
  URLs — including `.torrent` — with exit 3, skips AAAA and overrides `--enable-dht6`). 24 suite
  checks + 4 unit tests (654 total).
- B-26: file allocation and digest cache — `--file-allocation=none|prealloc|trunc` (default
  prealloc zero-fills the announced length in 1 MiB steps; trunc uses `std.sys.Fs.truncate`
  (ftruncate) for a sparse file; `falloc` exits 2 with "fallocate is not available in this
  toolchain"). `--disk-cache=<SIZE>` is a byte-bounded FIFO digest cache keyed by algorithm, path,
  size+mtime and range, wired into resume verification, checkpoint digests and torrent scans; 0
  disables it; hit/miss/entries/bytes counters via `baria2.cache.stats`, five unit tests. The suite
  proves allocation shapes on a 32 MiB fixture (trunc 4.1 MiB vs prealloc 32 MiB) and a 100 MiB
  sparse part at 0 blocks/16 KiB, plus byte-exact normal/resume under each mode (665 total).
- B-13 (ut_pex/rarest-first/endgame; MSE/PE blocked): `src/pex.blood` encodes/decodes BEP 11
  `ut_pex` (added, added.f, dropped; ≤50 per message, overfull truncated, mismatched flags
  rejected); every connection sends the BEP 10 handshake after the wire handshake, answers with the
  addresses it knows (after handshake, then once a minute) and received peers join a bounded roster
  (200, no duplicates/self) that workers dial mid-download; `--no-ut-pex`/`ut-pex=false` silences it.
  Pieces track per-piece availability (unchoke adds, leaving drops); `claim_next` picks the free
  piece the fewest peers advertise (cursor breaks ties), keeping B-31 head/tail first and B-29 SKIP;
  endgame (≤4 pieces, >1 peer) lets a CLAIMED piece be claimed again and the loser cancels its
  outstanding blocks when the winner lands. 8 pex unit tests + 8 scheduler/handshake units + 31
  suite checks (663 total). MSE/PE is blocked: std.crypto has no RC4 and no DH/modpow primitive, and
  the TLS 1.3-only stack cannot stand in for a raw obfuscation layer.
- B-16: opt-in SOCKS5 peer connections — `--allow-torrent-over-socks` (default false, config
  key). With it and a configured proxy, `peer.connect` tunnels every TCP peer connection through
  the proxy chosen by `proxy.torrent_route` (`--all-proxy` → `--https-proxy` → `--http-proxy` →
  `--socks`; `.onion` always proxied, bypass honoured), magnets fetch metadata through the same
  route, and the run is TCP-only: DHT serving/announce/lookup and `udp://` trackers are skipped with
  a stderr warning ("no UDP over SOCKS; one circuit per peer is slow on Tor"). Without the flag the
  B-15 refusal (exit 2, same message) is unchanged and a direct torrent is untouched. Tests with
  the local seeder and `tests/proxy.py`: byte-exact download through the proxy with CONNECT logged
  to the peer and tracker, no DHT query, a udp-only tracker exits 7, the refusal without the flag,
  the config key and invalid values (676 total).
- B-17: documented Tor throughput and knobs in the README — measured ~30 KB/s on this path
  (5 MiB did not finish in 90 s even with curl, so the circuit is the bottleneck), with a dedicated
  entry guard (`UseEntryGuards`/`EntryNodes`), `MaxCircuitDirtiness 1800`, a non-bottlenecked
  obfs4/snowflake bridge and `-x 1`; plus the B-16 note that torrent-over-SOCKS is TCP-only and
  one circuit per peer. No code change.
- B-38 (MVP): Usenet/NNTP downloads — `--nzb=FILE` or a positional `.nzb`, `--nntp-server`
  (implicit TLS, default 563), `--nntp-user`/`--nntp-pass` (AUTHINFO USER/PASS) and
  `--nntp-connections` (default 4, capped). `src/nntp.blood`: minimal NZB parser (file, segment and
  group tags, attributes, entities), RFC 3977 client with dot-unstuffing and persistent `BODY`,
  streaming yEnc decoder with an in-project CRC32, positional `.part` writes and a segment-format
  resume sidecar; raw TLS through `tls.io.Handshake.client` + `http.Socket.handshake` (no HTTP
  ALPN), honouring `--disable-ipv6`. 15 checks: byte-exact assembly, 186 escapes and 105 dot-stuffed
  lines in the fixture, a 2-connection pool over 8 articles, a positional NZB, rejected AUTHINFO,
  430 retried then exit 3, truncation exit 7 and a `-c` resume (752 total). MVP limits documented:
  one provider, implicit TLS only, local NZB only, one article per `BODY`, no PAR2/RAR.
- B-37: parameterized URIs — `-Z` / `--parameterized-uri` (default false, config key) expands
  `[START-END]` (zero-padded to START's width), `[a-z]`/`[A-Z]` and `{a,b,...}` groups as a
  left-to-right cartesian product before the batch planner, for command-line URLs and every `-i`
  entry (per-entry dir/out/limits preserved; duplicates keep order; unpatterned lines unchanged).
  `src/param.blood` rejects unbalanced, nested, reversed or mixed patterns with exit 2 and names
  the whole URI. `tests/server.py` gains `/seq/<name>.bin`; checks cover numeric, alphabetic, set
  and two-group cartesian expansions, padded ranges, a plain+parameterized mix, `-i`, the config
  key, literal behaviour without `-Z` (404, exit 3) and four invalid patterns (790 total).
- B-25: machine-readable output — `--log=<FILE>` appends the run's messages and always ends with
  a one-line JSON record; `--summary-interval=<SEC>` emits a record every SEC seconds (0 = final
  only). Records carry `{status,bytes,total,speed,connections,percent}` plus `error` on failure and
  are preceded by a human line, so `tail -n 1` parses. An unwritable `--log` exits 9 before any
  transfer; invalid values exit 2; both are config keys. New `src/runlog.blood`; 23 suite checks +
  5 unit tests (370 total).
- `install.sh`: one-command setup that checks the platform and the x86-64-v3 CPU baseline, requires
  Clang >= 16 (printing the exact package command per distro, with the bookworm `clang`-is-14 trap
  called out), installs the pinned Blood toolchain, runs `blood pkg fetch`, builds and copies the
  binary into `PREFIX/bin`. `--check` reports without touching anything, `--prefix`/`--system` pick
  the destination, and every step is skipped when already satisfied.
- `make install` / `make uninstall` (`PREFIX`, `DESTDIR`) and a `STRIP=`/`BLOOD=` knob for systems
  without `binutils`. `make lint` now prints the advisories without failing; `make lint-strict`
  keeps the exit status as the gate.

## [0.17.0] - 2026-12-27

### Added
- `tests/bench_upload.py` and `make bench-upload`: the upload path measured against `curl -F`
  with the same protocol as the download benchmark (interleaved rounds, warm-up, medians with
  bootstrap intervals, server-reassembled SHA-256 checked every run).
- `--header=<NAME: VALUE>` (repeatable) and `--user-agent=<UA>`: custom request headers
  (Cookies, Authorization, anything) reach the probe HEAD, every range request and every
  upload chunk. Precedence: `--user-agent` > `User-Agent` in `--header` > `baria2/0.1`.
  The suite asserts the headers arrive on `/echo` and on a segmented download via the
  server's header log, and on the upload POSTs.
- `~/.baria2.toml`: defaults file layered under the CLI (`dir`, `split`,
  `max-connection-per-server`, `max-concurrent-downloads`, the four rate limits, `user-agent`,
  `socks`; `_` accepted for `-`). Precedence: built-in defaults < config file < CLI. Missing
  file = defaults; unknown key or invalid value exits 2. 24 new suite cases, including range
  request counts that prove the configured split/connections and the CLI override.

### Notes
- `aria2c` is deliberately absent from that comparison: it has no HTTP upload at all, only
  BitTorrent seeding (`--upload-file` is an unrecognised flag), which the docs now state with the
  command that shows it.
- Measured on loopback (32 MiB, in-memory receiver): curl's single POST is 1.2–1.7x faster than
  the chunked path, and concurrency 2–4 beats both 1 and 8. The gap is per-chunk connections and
  body buffering — the cost of resume, per-chunk retry and rejection isolation.

## [0.16.0] - 2026-12-27

### Added
- **Chunked upload**: `--upload=<URL> --file=<PATH>` splits the file and POSTs each piece as
  multipart/form-data (`session`, `chunk_index`, `chunk_offset`, `chunk_count`, `filename`, `file`)
  with `--chunk-size`, `--upload-concurrency` chunks in flight and `--upload-retries`.
- **Resume**: `<file>.baria2-upload` records the finished chunks; a rerun with the same command
  sends only the missing ones. 4xx is treated as permanent (exit 3, no retry burn), 5xx is retried
  with backoff, and the sidecar is removed once every chunk is accepted, so a completed upload
  reruns as a no-op.
- **Integrity**: a server that reports `X-File-SHA256` is trusted only after the local file hashes
  to the same value; a mismatch is exit 32.
- `tests/upload_server.py` reassembles chunks, hashes the result and can inject failures
  (`fail_once`, `reject`, `reject_once`, `corrupt`). Suite: 13 new cases, including "the rerun
  sent exactly one chunk".

## [0.15.0] - 2026-12-27

### Changed
- **A download no longer pays for the progress refresh.** The loop rendered and then slept 120 ms,
  noticing completion only on the next wake-up, which put a ~134 ms floor under every download
  regardless of size (1 MiB and 128 MiB both took ~0.135 s). Detection now polls every 15 ms while
  the on-screen cadence and the checkpoint interval stay the same: the floor dropped to ~27 ms,
  and baria2 went from losing to aria2c below 16 MiB to winning from 32 MiB up.

### Added
- `tests/bench.py` + `tests/bench.sh`: a parametrized, interleaved benchmark against `aria2c`
  (and `curl`) with a warm-up round, medians, bootstrap confidence intervals, CPU time and a
  SHA-256 check on every run. A difference is only reported when the intervals do not overlap;
  a tool that produces the wrong bytes is reported as broken, not as fast.
- `.github/workflows/bench.yml` (manual dispatch) so a run can be repeated on a stable runner and
  the CSV kept as an artifact.

## [0.14.0] - 2026-12-27

### Added
- **SOCKS5 transport** (`--socks=host:port`, `--socks-user`, `--socks-password`): every HTTP(S)
  connection is tunnelled, with the hostname sent as `ATYP=domain` so the proxy resolves it.
  TLS is layered on top of the tunnel unchanged.
- Username/password authentication (RFC 1929), and IPv4 literals sent as `ATYP=ipv4`.
- Failures are explicit: a proxy that refuses or dies yields exit 6, and never a direct
  connection behind the user's back.
- A startup warning when `--socks` is combined with BitTorrent: the proxy carries TCP only, so
  DHT and `udp://` trackers still use the direct network.

### Fixed
- The handshake keeps surplus bytes from `recv`: the CONNECT reply arrives in one write and
  discarding the tail made the next read wait for bytes that had already come.

## [0.13.0] - 2026-12-27

### Added
- **The DHT node now serves**: `ping`, `find_node` (8 closest nodes), `get_peers` (token plus
  `values` when peers are known, `nodes` otherwise) and `announce_peer`, on `--dht-listen-port`
  (defaults to `--listen-port`). Unknown methods get a `y:e` error frame.
- Tokens are `sha1(process secret + caller IP)[0..4]`, so a forged token is refused and stores
  nothing; announcements expire after 30 minutes and are memory-only.
- `tests/dht_client.py` speaks the protocol from scratch, and the suite runs it against a live
  node: ping, find_node, token, announce, retrieval by lookup, forged token, unknown method.

### Fixed
- `recv_from` fills a buffer that starts *empty*; pre-sizing it with `resize` left every datagram
  invisible, which looked exactly like "the packet never arrived".

## [0.12.0] - 2026-12-27

### Added
- **`announce_peer` (BEP 5)**: `get_peers` replies carry a write token, and while seeding those
  tokens are spent announcing the torrent at the listening port, so other clients can find the
  seed. `--no-dht-announce` turns it off.
- **Persisted node table**: `~/.cache/baria2/dht-nodes.txt` keeps up to 200 `id host:port` lines
  and is loaded before bootstrapping, so successive runs start warm.
- The test seeder hands out tokens and records accepted announcements; the suite asserts the
  announcement reached it, that the table round-trips, and that the flag suppresses it.

### Fixed
- `--seed-time=0` was rejected ("expected a positive integer") even though 0 is its default.

## [0.11.0] - 2026-12-27

### Added
- **UDP trackers (BEP 15)**: the 16-byte connect handshake, the 98-byte announce, and compact
  peer replies. `tracker.discover` now dispatches by scheme, so a `udp://` entry in a torrent or
  in a magnet works exactly like an HTTP one.
- The community tracker list keeps `udp://` entries now: the merged set went from 55 to 139
  usable trackers.
- The test seeder speaks the protocol (connect/announce responder), and the suite covers a
  torrent and a magnet that only have a `udp://` tracker.

### Changed
- `udp://` is a tracker scheme, not a download scheme: passing one as a URL still fails with
  exit 3.

## [0.10.0] - 2026-12-27

### Added
- **Per-entry rate limits in batch mode**: `max-download-limit`, `max-overall-download-limit`,
  `max-upload-limit` and `max-overall-upload-limit` on an indented line override the matching
  command-line flag for that download only, so one file can be throttled while the rest of the
  list runs at full speed.
- A bad speed in the input file is rejected with the key and value named.

### Changed
- `batch.Entry` carries the four rates; `run_entry` builds the gate set from entry-then-flag
  precedence instead of flags alone.

## [0.9.0] - 2026-12-27

### Added
- **Rate limits**, aria2's four flags with `5M` / `800K` / `0` (off) syntax:
  `--max-overall-download-limit`, `--max-download-limit`, `--max-overall-upload-limit`,
  `--max-upload-limit`.
- One token bucket per limit, shared by every connection and by the BitTorrent peers, so the
  cap is aggregate rather than per socket. Downloads pay as bytes arrive, seeds pay before a
  piece is sent.
- Malformed speeds (`abc`, `1Z`) are rejected at parse time with the flag named.

### Changed
- Workers carry an optional gate pair (overall + local) through the HTTP and torrent paths;
  `Limits` is closed per entry so a batch entry does not leak another's budget.

## [0.8.0] - 2026-12-27

### Added
- **`--checksum=<TYPE=HEX>`**: verify the finished file with `sha-1`, `sha-256` or `md5`,
  aria2 syntax. The digest is computed over the file in 1 MiB chunks (constant memory);
  `md5` is read-whole and refused above 512 MiB.
- Per-entry `checksum=` in the input file, so a batch can carry a digest per download.
- Exit code **32** on mismatch, matching aria2, and the bad payload is removed from disk.
- Malformed specs are rejected at parse time: unknown type, wrong hex length, non-hex byte.

### Changed
- The exit-code table in `--help` now lists 32.

## [0.7.0] - 2026-12-27

### Added
- **Batch mode**: `-i, --input-file=<FILE|->` reads URIs in aria2's input-file dialect — one
  download per line, TAB-separated mirrors, indented `key=value` options per entry
  (`dir`, `out`, `split`, `max-connection-per-server`, `min-split-size`, `continue`), `#`
  comments, blank lines, and `-` for stdin.
- Mirror fallback: when the first URI of an entry fails before writing anything, the next one
  is tried, so a dead host no longer costs the download.
- One failing entry does not abort the batch; the exit code reports the first failure.
- Unknown options in the input file are rejected with the offending key named.

### Changed
- The download queue works on entries (`download.run_batch`) instead of a bare URL list, which
  is what makes per-entry output directories possible; `run_all` is now a thin adapter.

## [0.6.0] - 2026-12-27

### Added
- **Seeding**: inbound listener (`--listen-port`), unchoke slots (`--max-uploads`), `request`
  served straight from disk across file boundaries, `have` broadcasts on keep-alive, and a
  `--seed-time` window that keeps the process serving after the download finishes.
- Piece hash check on startup: a restart resumes, and a torrent already on disk can be seeded
  without downloading it again.
- `src/pieces.blood`: per-piece state shared by the downloader and the uploader.

### Fixed
- Peers are no longer asked for blocks before they unchoke us, and pieces are only claimed
  when the peer's bitfield has them.
- Inbound listeners are set non-blocking so the accept loop can observe the shutdown flag.

## [0.5.0] - 2026-12-27

### Added
- **Community tracker list**: every torrent and magnet is widened with
  `cf.trackerslist.com/all_aria2.txt` (aria2 `bt-tracker=` form), cached for a day in
  `~/.cache/baria2/trackers.txt`, with `--tracker-list` and `--no-default-trackers`.
- Tracker discovery skips `udp://` and `wss://` entries instead of spending its deadline on
  schemes the client does not speak.

## [0.4.0] - 2026-12-27

### Added
- **Magnet links**: `magnet:?xt=urn:btih:` with 40-hex or 32-base32 info hashes.
- **DHT (BEP 5)**: KRPC over UDP, bootstrap, closest-first `get_peers` lookups, and
  `--dht-bootstrap` to override the public routers.
- **Metadata exchange (BEP 9/10)**: `ut_metadata` transfer, verified against the magnet hash,
  fetched in parallel across up to 24 peers.

## [0.3.0] - 2026-12-27

### Added
- **BitTorrent v1**: `.torrent` files from disk or HTTP(S), HTTP(S) trackers, peer wire
  protocol, SHA-1 piece verification, multi-file layouts, parallel peers (`--max-peers`).

## [0.2.0] - 2026-12-27

### Added
- **HTTPS**: TLS 1.3 through `pkg/tls`, system roots or `--ca-certificate`, ALPN limited to
  `http/1.1`, hostname verification by SAN.
- One transport type (`http.Socket`) for plain and TLS connections.

## [0.1.0] - 2026-12-27

### Added
- **HTTP/1.1 range engine**: `HEAD` pre-flight, segmentation with `Range`, parallel
  connections (`-x`), resume with a `.baria2` control file (`-c`), redirects, chunked bodies,
  per-segment retry, aria2c-compatible exit codes, and a throttled progress display.
