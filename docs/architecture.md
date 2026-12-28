# Architecture

baria2 is one binary with two acquisition engines that share a shell: an HTTP range
downloader and a BitTorrent client. The split exists so the HTTP path stays small and the
torrent path can reuse the same transport, progress and exit-code rules.

```
                     ┌──────────────┐
   argv ───────────► │  main.blood  │  dispatch: .torrent / magnet: / plain URL
                     └──────┬───────┘
                ┌───────────┴────────────┐
                ▼                        ▼
        ┌───────────────┐        ┌──────────────────┐
        │ download.blood│        │ torrent_engine   │
        │  queue (-j)   │        │  (+ magnet)      │
        └───┬───────┬───┘        └───┬────────┬─────┘
            │       │                │        │
   segment.blood  http.blood    tracker/dht  peer / seeder
            │       │                │        │
         net.blood (TCP+UDP) ────────┴────────┘
```

## Layers

| Module | Responsibility |
|---|---|
| `main.blood` | Parse argv, dispatch to the HTTP or torrent path, map results to exit codes |
| `cli.blood` | `Config`, flag parsing (`--flag=v`, `--flag v`, `-x8`), clamping, usage text |
| `url.blood` | `scheme://host[:port]/path` parsing, percent-decoding |
| `net.blood` | DNS, TCP dial with retry, buffered reader, `net.open` (plain or TLS) |
| `proxy.blood` | Per-request proxy selection (scheme, `--all-proxy`, `--socks`) and `--proxy-bypass` matching |
| `http.blood` | HTTP/1.1: request building, header parsing, chunked decode, redirects |
| `segment.blood` | Split planning (`-s`, `--min-split-size`), `.baria2` control file |
| `worker.blood` | One HTTP segment/stream downloader, `pwrite` at the right offset |
| `progress.blood` | Shared counters, throttled single-line progress renderer |
| `batch.blood` | Input-file dialect: entries, mirrors, per-entry options |
| `udptracker.blood` | BEP 15: connect handshake, announce, peer decoding |
| `checksum.blood` | `--checksum` spec parsing and chunked digest verification |
| `md5.blood` | Incremental RFC 1321 MD5 state (the std only ships a one-shot `md5`) |
| `limit.blood` | Token buckets for the four aria2 rate-limit flags |
| `download.blood` | Queue with `-j` concurrency over entries, checkpointing, rename and cleanup |
| `bencode.blood` | Bencode decoder that keeps byte spans, plus a minimal encoder |
| `torrent.blood` | Metainfo: info hash, piece hashes, file layout with absolute offsets |
| `tracker.blood` | Tracker dispatch (HTTP/S and UDP), compact peer lists, tiers |
| `peer.blood` | Peer wire protocol: handshake, framing, request/piece, bitfield |
| `torrent_engine.blood` | Piece claiming, SHA-1 verification, writes across files, orchestration |
| `magnet.blood` | `magnet:` URI parsing (hex and base32) |
| `dht.blood` | BEP 5 KRPC over UDP: bootstrap, closest-first `get_peers` |
| `metadata.blood` | BEP 10 extended handshake and BEP 9 `ut_metadata` transfer |
| `trackers.blood` | Community tracker list, day-long cache, merge |
| `pieces.blood` | Per-piece state shared by downloader and uploader |
| `seeder.blood` | Inbound listener fan-out, unchoke slots, `request` serving from disk |

## Design decisions

**One transport type.** `net.open` returns an `http.Socket` whether the connection is plain
or TLS, so the HTTP parser, the range engine, the tracker client and the peer wire never
branch on transport. `--ca-certificate` only changes how the trust store is built.

**The proxy is chosen per request.** `net.open` asks `baria2.proxy.select` which transport
*this* URL needs — the proxy naming its scheme, then `--all-proxy`, then `--socks`, minus any
host in `--proxy-bypass` — so a redirect is judged on its own host and scheme instead of
inheriting the tunnel the first URL happened to use. `.onion` hosts ignore the bypass list:
there is no direct route to one.

**Spans instead of re-encoding.** `info_hash` is the SHA-1 of the *published* bytes of the
`info` dictionary. The bencode decoder therefore records `(start, len)` for every value and
the hash is taken over the original buffer; re-encoding would silently change the hash.

**Offsets, not buffers.** HTTP segments and BitTorrent pieces are written with `pwrite`-style
positioned writes into the final file, so a piece that spans two files of a multi-file
torrent is written by walking the file table and splitting the write. Nothing is buffered in
memory beyond one piece.

**Entries, not URLs.** The queue schedules *entries*; a plain command line is just one entry
per URL with no overrides. That is what lets a batch file give each download its own directory,
name and segment count without a second code path.

**Workers own their peers.** Every peer is a task that claims a piece, requests its blocks,
verifies the SHA-1 and only then writes. A piece that fails verification is put back on the
queue rather than written to disk.

**State is shared, not duplicated.** The downloader and the uploader see the same
`Shared<Mutex<State>>` (`src/pieces.blood`), which is what makes "pieces finished while a peer
is connected" visible to `have` broadcasts and lets a restart skip what is already on disk.

**Linear sockets stay in one task.** A `fork` cannot capture an `os.Fd`, so seeding does not
hand accepted sockets to tasks: each acceptor opens its own `SO_REUSEPORT` listener and serves
one peer at a time, and N acceptors give N concurrent uploads.

## Concurrency model

Blood tasks (`fork` inside `scope`) are the unit of parallelism, and `Shared<Mutex<T>>` is the
unit of shared state. Counts are always read through a mutex; no lock is held across I/O.
`scope` is also the join point: the download scope joins workers, the seeding scope joins
acceptors after the stop flag flips.

## Exit codes

Compatible with aria2c: `0` success, `2` bad CLI, `3` bad URL/404, `6` network/DNS/TLS,
`7` incomplete download, `9` write/disk error, `18` file size validation (HTTP path).
