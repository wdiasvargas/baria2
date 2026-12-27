# Performance

Two kinds of numbers live here: the WAN comparison that motivated the design, and the local
harness that can be repeated on any machine. The harness is the one to trust — the WAN table is
history, kept because it shows why parallel ranges help at all.

## How the harness measures

`tests/bench.py` (driven by `make bench`) runs every tool `--runs` times per configuration in
**interleaved rounds**, rotating the order each round so a first-run page-cache effect cannot
favour whichever tool happens to go first. One warm-up round is discarded. It reports:

- **median** wall time, with a **95% bootstrap interval** (2000 resamples, no distribution
  assumption);
- mean ± stdev, min/max, throughput in MiB/s and CPU seconds (user+sys of the child);
- **integrity**: every download is SHA-256 checked against a reference when one is available
  (the remote large-file cell is size-checked, no reference).

Two rules make the output meaningful:

1. A difference is called out **only when the 95% intervals do not overlap**; otherwise the run
   prints `inconclusive`. Replication is what turns a number into a claim.
2. A tool that produced the wrong bytes is reported as broken, never as fast.

```sh
./tests/bench.sh                                  # 256 MiB, 1 and 8 connections, 7 runs
./tests/bench.sh --size 512 --conns 1,4,16 --runs 10
./tests/bench.sh --url https://mirror/file.iso --conns 1,8   # against a real host
```

Results land in `bench.csv` and `bench.json` (`--out DIR`), with one row per run and per cell.
`make bench` is manual on purpose: a shared CI runner measures the runner. `.github/workflows/bench.yml`
can be dispatched by hand and keeps the CSV as an artifact so runs can be compared over time.

## Local baseline (loopback, 4 connections, 3 runs)

Same machine, local server, every download hash-checked.

| payload | baria2 | aria2c | verdict |
|---|---|---|---|
| 1 MiB | 0.027 s `[0.027, 0.029]` | 0.021 s `[0.021, 0.024]` | aria2c faster 1.27x |
| 8 MiB | 0.028 s `[0.027, 0.028]` | 0.024 s `[0.024, 0.025]` | aria2c faster 1.14x |
| 32 MiB | 0.042 s `[0.028, 0.045]` | 0.136 s `[0.058, 0.138]` | baria2 3.23x faster |
| 128 MiB | 0.102 s `[0.101, 0.105]` | 0.318 s `[0.313, 0.326]` | baria2 3.11x faster |

### What the first version of this table found

On the unmodified binary the curve was flat: **baria2 took ~0.134 s for 1 MiB and ~0.135 s for
128 MiB**. A fixed cost was dominating everything small, while aria2c scaled with size and won
every cell below ~16 MiB.

The cause was the progress loop: it rendered, then slept 120 ms per iteration, and completion was
only noticed on the next wake-up — so every download paid up to 120 ms of dead time. Splitting
detection (15 ms) from rendering (15 pulses = ~120 ms, so the on-screen cadence is unchanged)
dropped the floor to ~27 ms:

| payload | before | after |
|---|---|---|
| 1 MiB | 0.140 s | 0.027 s |
| 8 MiB | 0.132 s | 0.028 s |
| 32 MiB | 0.134 s | 0.042 s |
| 128 MiB | 0.135 s | 0.102 s |

A benchmark that only averaged one large payload would never have shown this: at 256 MiB the old
code was still "faster than aria2c", and the defect lived entirely in the cells nobody runs.

### Replication on a second machine (GitHub `ubuntu-latest`, 64 MiB, 5 runs)

The same harness, dispatched by hand, on a completely different box — the point is that the
ranking survives a change of hardware:

| connections | baria2 | aria2c | curl | verdict |
|---|---|---|---|---|
| 1 | 0.154 s | 0.344 s | 0.056 s | baria2 **2.23x** faster than aria2c |
| 8 | 0.083 s | 0.353 s | 0.057 s | baria2 **4.25x** faster than aria2c |

Every download in both cells passed the SHA-256 check. `curl` still wins on a cached loopback
file for the same reason as above: one sequential stream, no range bookkeeping.

## WAN, where the parallelism actually pays

Single run per cell, no warm-up, home link — indicative only, kept as the reason the engine
exists.

| Case | baria2 `-x 8 -s 8` | aria2c `-x 8 -s 8` | curl (single stream) |
|---|---|---|---|
| kernel.org, 141 MB, HTTPS | 14.8 s | 16.3 s | 24.4 s |

All three produced the published SHA-256. On a 100 ms link the eight connections hide the
round-trip cost that curl pays eight times in sequence.

### Large single file, remote (3.7 GiB, 1/8/16 connections)

One Debian DVD-1 ISO (3,964,551,168 bytes), downloaded from a remote mirror. Two runs at
1 connection, one run at 8/16, no warm-up; the cells are sequential, so the 8/16 rows are
single-run readings, not replicated intervals.

| connections | baria2 | aria2c | verdict |
|---|---|---|---|
| 1  | 201.237 s — 18.8 MiB/s | 200.308 s — 18.9 MiB/s | parity (aria2c 1.005×) |
| 8  | 90.902 s — 41.6 MiB/s | 84.426 s — 44.8 MiB/s | aria2c 1.077× faster |
| 16 | 88.033 s — 42.9 MiB/s | 84.204 s — 44.9 MiB/s | aria2c 1.046× faster |

Every run matched the expected size (`size_ok`); there was no reference SHA for this remote
cell, so integrity here is size-based, not hash-based — the local suite is byte-exact.
Both tools scale ~2.3× from 1 to 8 connections and then plateau near 45 MiB/s, which is the
link/mirror rather than either client. The 5–8% edge for aria2c at 8/16 is small and comes
from single runs; at 1 connection the difference is within noise.

## Upload (chunked) vs curl

**aria2c is not in this comparison because it cannot upload over HTTP.** Every "upload" option it
documents is BitTorrent seeding, and `--upload-file` is an unrecognised flag:

```
$ aria2c --upload-file=/tmp/demo.bin http://127.0.0.1:9/up
aria2c: unrecognized option `--upload-file=/tmp/demo.bin'
```

The honest baseline for an HTTP upload is `curl -F` (one multipart POST, no chunking), plus baria2
against itself across concurrency. `make bench-upload` runs it with the same protocol as the
download benchmark: interleaved rounds, discarded warm-up, medians with 95% bootstrap intervals,
and the server's reassembled SHA-256 checked on every run.

32 MiB, loopback, in-memory receiver, 5 runs per cell:

| config | median | 95% interval | throughput |
|---|---|---|---|
| baria2, chunk 4 MiB, concurrency 1 | 0.059 s | [0.059, 0.059] | 543 MiB/s |
| baria2, chunk 4 MiB, concurrency 2 | 0.041 s | [0.041, 0.041] | 774 MiB/s |
| baria2, chunk 4 MiB, concurrency 4 | 0.041 s | [0.040, 0.059] | 774 MiB/s |
| baria2, chunk 4 MiB, concurrency 8 | 0.058 s | [0.041, 0.059] | 550 MiB/s |
| baria2, chunk 1 MiB, concurrency 4 | 0.058 s | [0.041, 0.058] | 556 MiB/s |
| **curl, one POST** | **0.035 s** | [0.035, 0.036] | **905 MiB/s** |

**curl wins by 1.2–1.7x and the intervals say so.** That is the price of the features: every chunk
opens its own connection (`Connection: close`), builds its multipart body in memory and waits for
a separate HTTP response, while curl streams the whole file down one connection. Chunking buys
resumability, per-chunk retry and the ability to isolate a rejected chunk; on a loopback with an
in-memory receiver there is nothing to resume, so only the cost shows.

Two things worth noting from the run:

- concurrency 2–4 is genuinely better than 1 (543 → 774 MiB/s) and better than 8, which overshoots
  the receiver's thread-per-request handling. A second run put concurrency 4 at 793 MiB/s against
  curl's 900 (1.13× gap), so the ordering of 2 and 4 wobbles while both stay well ahead of 1;
- shrinking the chunk from 4 MiB to 1 MiB (8 → 32 requests) changed nothing, so the per-request
  overhead is small next to the per-byte cost. The gap against curl is buffering and connection
  reuse, not request count.

The obvious next optimisation is keeping the connection alive per worker instead of closing it
after every chunk; it is not done because correctness here (resume, digest) was the priority.

## BitTorrent

- Local swarm, 512 KiB payload, 32 KiB pieces: download plus SHA-1 verification is dominated by
  process start-up; not a meaningful throughput number.
- The interesting measurement is behavioural: seeding the same payload to a second peer served
  16/16 pieces with a SHA-256 identical to the source.
- DHT `get_peers` against the public network returned 103 peers for a popular torrent in a single
  lookup (24 queries), which is the number that matters for magnet resolution.

## Where the time goes

1. **TLS handshake per connection.** There is no session resumption, so `-x` connections pay `-x`
   handshakes. On a high-latency link `-x 4` often beats `-x 16`; on a low-latency LAN the
   opposite holds — the harness is how you find out which side you are on.
2. **One buffer per piece** (BitTorrent): pieces are assembled in memory before hashing, one copy
   per piece.
3. **Startup verification** reads the whole payload once. It is what makes resume and seed-only
   runs correct; it is skipped when the payload file does not exist.
