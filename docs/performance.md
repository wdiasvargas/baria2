# Performance

Numbers below were measured on a Mac Studio (M4 Max, 36 GiB) over a home link, comparing
against `aria2c` and `curl` on the same URL with the same output directory. Treat them as
indicative: a single run per configuration, no warm-up, and WAN throughput moves.

## HTTP vs the alternatives

| Case | baria2 | aria2c `-x 8 -s 8` | curl (single stream) |
|---|---|---|---|
| kernel.org, 141 MB, HTTPS | 14.8 s | 16.3 s | 24.4 s |
| loopback, 100 MiB, HTTP | 10.5 s | — | — |

All three produced the same SHA-256 as the published checksum. The gap over `curl` is the
expected effect of eight range connections; the gap over `aria2c` comes from a smaller
bookkeeping path (no RPC, no segment file rewrite beyond checkpoints).

## BitTorrent

- Local swarm, 512 KiB payload, 32 KiB pieces: download plus SHA-1 verification is dominated
  by process start-up; not a meaningful throughput number.
- The interesting measurement is behavioural: seeding the same payload to a second peer served
  16/16 pieces with a SHA-256 identical to the source.
- DHT `get_peers` against the public network returned 103 peers for a popular torrent in a
  single lookup (24 queries), which is the number that matters for magnet resolution.

## Where the time goes

1. **TLS handshake per connection.** There is no session resumption, so `-x` connections pay
   `-x` handshakes. On a high-latency link `-x 4` often beats `-x 16`; on a low-latency LAN the
   opposite holds.
2. **One buffer per piece.** Pieces are assembled in memory before hashing, which keeps the
   code simple and costs one copy per piece (16 KiB blocks into a `piece_length` buffer).
3. **Startup verification** reads the whole payload once. It is what makes resume and
   seed-only runs correct; it is skipped when the payload file does not exist.

## Reproducing

```sh
./tests/bench.sh            # 100 MiB, baria2 vs aria2c vs curl
./bin/baria2 -x 8 -s 8 -d /tmp/x https://mirrors.edge.kernel.org/pub/linux/kernel/v6.x/linux-6.12.4.tar.xz
```
