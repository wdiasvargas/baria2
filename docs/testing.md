# Testing

The suite is black-box: it starts real servers and checks bytes, exit codes and process
behaviour. Nothing is mocked, and every fixture is local so a run needs no internet.

```sh
make            # release build
make test       # ./tests/run_tests.sh  -> "passed: N failed: 0"
```

## What the fixtures do

| File | Role |
|---|---|
| `tests/server.py` | HTTP/1.1 server with ranged, non-ranged, chunked, redirect and flaky paths, a per-path TCP connection counter (`/stats`) and a `Connection: close` path; the length edges of B-41 (`/zero.bin`, `/chunked-trunc.bin`, `/chunked-badsize.bin`, `/head405.bin`, `/wrong-range.bin`) and `/names/…` for any leaf a traversal test needs (B-42); optional TLS 1.3 |
| `tests/torrent_seed.py` | Builds a synthetic payload, publishes a `.torrent`, answers announces, speaks the peer wire, `ut_metadata` and DHT `get_peers` |
| `tests/torrent_leech.py` | Independent leecher: connects to a peer, requests every piece, verifies each SHA-1 — used to prove baria2 seeds |
| `tests/run_tests.sh` | Orchestrates servers, runs the binary, asserts exit codes and SHA-256 equality |
| `tests/webseed_server.py` | Publishes a payload as a `.torrent` with a `url-list`, answers `/announce` with no peers, serves the metainfo and the payload by byte range, and counts every request; switches corrupt a piece, ignore `Range`, publish a relative `url-list`, pace the body or publish two files |
| `tests/bench.sh` | 100 MiB comparison against `aria2c` and `curl` |

Batch mode is covered by feeding the suite a generated input file (comments, per-entry
options, a dead first mirror, stdin) and asserting the same hashes as a single-URL download;
one entry deliberately 404s to prove the batch continues and the exit code still reports it.

Checksum cases compare against digests computed by `shasum`/`hashlib` on a reference download,
and assert the two halves of the contract separately: a matching digest exits 0, a mismatching
one exits 32 **and** leaves no file behind.

## Conventions

- Every test asserts on **bytes** (`shasum -a 256`) or on an **exit code**, never on log text.
- A fixture that cannot run (for example no TLS 1.3-capable Python) **skips** rather than
  failing, and says so.
- Seeding tests use the Python leecher as the second peer, so "we upload" is proven by another
  implementation, not by our own code reading its own output.
- Ports are fixed per section (49081 HTTP, 491xx TLS, 493xx torrent) so failures are easy to
  reproduce.

## Adding a test

1. Extend the fixture (`tests/server.py` or `tests/torrent_seed.py`) with the behaviour you
   need, keeping it deterministic.
2. Add a block in `tests/run_tests.sh` with `ok`/`bad`/`expect_code`.
3. Assert the strongest property available: file hash first, exit code second, output last.

## What is not covered

- Windows, and IPv6 outside the HTTP path: the DHT and BitTorrent still use IPv4, and the IPv6
  checks run on loopback (`::1`), never against a live IPv6-only network.
- HTTP CONNECT proxies: the proxy fixtures speak SOCKS5 (`tests/proxy.py`), which is the only
  transport the client implements. Proxy selection itself (per scheme, `--all-proxy`,
  `--proxy-bypass`, `--no-proxy`) is covered by asserting on the CONNECTs the fixture logs.
- Real swarms: public peers change constantly. The suite uses local swarms; the README records
  what was measured against the live network, with the caveats observed at the time.
