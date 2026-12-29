# BARIA

[![BloodPkg](https://bloodpkg.org/badge/wdiasvargas/baria2.svg)](https://bloodpkg.org/pkg/wdiasvargas/baria2/)

**B**lock-**A**ware **R**esumable **I**nternet **A**ccelerator

[![ci](https://github.com/wdiasvargas/baria2/actions/workflows/ci.yml/badge.svg)](https://github.com/wdiasvargas/baria2/actions/workflows/ci.yml)
[![license: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

A small, fast `aria2c` work-alike for **HTTP/1.1 multi-connection downloads** and
**BitTorrent** — `.torrent` files, magnet links, DHT and seeding — plus **chunked uploads**,
written in [Blood](https://github.com/anomalyco/blood), a pre-alpha systems language. The name is
the design: files are cut into *blocks*, every transfer is *resumable*, and the *internet* half
covers HTTP/1.1, TLS, BitTorrent, DHT, SOCKS5 and Tor.

Project page: **<https://wdiasvargas.github.io/baria2/>** (source: [`docs/index.html`](docs/index.html)).

```
$ baria2 -x 8 -s 8 -d /tmp/dl https://mirrors.edge.kernel.org/pub/linux/kernel/v6.x/linux-6.12.4.tar.xz
baria2: url …/linux-6.12.4.tar.xz (141.3 MiB, ranges supported)
[########################] 100.0%  141.3 MiB/141.3 MiB  9.6 MiB/s  conns=8
baria2: done, sha256 matches the 8 ranges
```

The point is not to replace aria2c. It is a working, tested implementation of the protocols
behind it — the range engine, the peer wire, the DHT — in a language with no runtime, no
garbage collector, and no safety net, where every socket and every buffer has to be accounted
for by hand.

- ~18.6k lines of Blood across 44 modules, no C dependencies, no FFI shims.
- HTTPS via the stdlib TLS stack (TLS 1.3), one transport type for plain and TLS.
- BitTorrent: HTTP(S) trackers, DHT, `ut_metadata`, multi-file layouts, and seeding.
- Usenet: local or `http(s)` `.nzb`, up to 4 NNTP providers in failover order (implicit TLS or
  STARTTLS on 119), AUTHINFO, `BODY` pipelining, streaming yEnc with per-part CRC32, positioned
  writes and resume.
- 883 black-box tests that assert on bytes and exit codes, against local servers.

## Contents

- [Status](#status)
- [Install](#install)
- [Build and test](#build-and-test)
- [Usage](#usage)
- [Flags](#flags)
- [Exit codes](#exit-codes)
- [How it works](#how-it-works)
- [Verification](#verification)
- [Limitations](#limitations)
- [Roadmap](#roadmap)
- [Project layout](#project-layout)
- [License](#license)

## Status

| Phase | Version | What landed |
|---|---|---|
| 1 | 0.1.0 | Range engine: `HEAD` pre-flight, `-s` segments over `-x` connections, resume (`-c`), redirects, chunked bodies, per-segment retry, progress |
| 2 | 0.2.0 | HTTPS: TLS 1.3, `--ca-certificate`, SAN verification, ALPN pinned to `http/1.1` |
| 3 | 0.3.0 | BitTorrent v1: `.torrent`, HTTP(S) trackers, peer protocol, SHA-1 per piece, multi-file |
| 4 | 0.4.0 | Magnet links, BEP 9 metadata exchange, DHT (BEP 5) |
| 5 | 0.5.0 | Community tracker list, cached and merged into every torrent |
| 6 | 0.6.0 | Seeding: inbound listener, unchoke slots, disk-backed uploads, `--seed-time` |
| 7 | 0.7.0 | Batch mode: `-i/--input-file`, mirrors per line, per-entry options, stdin |
| 8 | 0.8.0 | Checksums: `--checksum=type=hex` (sha-1, sha-256, md5), per entry too |
| 9 | 0.9.0 | Rate limits: overall and per-download, download and upload |
| 10 | 0.10.0 | Per-entry overrides in batch mode, bandwidth limits included |
| 11 | 0.11.0 | UDP trackers (BEP 15), unlocking the 84 `udp://` entries of the community list |
| 12 | 0.12.0 | DHT `announce_peer` and a node table persisted between runs |
| 13 | 0.13.0 | The DHT node answers `ping`, `find_node`, `get_peers` and `announce_peer` |
| 14 | 0.14.0 | SOCKS5 transport: HTTP(S) through a proxy, DNS resolved at the proxy |
| 15 | 0.15.0 | Benchmarked against aria2c; the benchmark found and fixed a 134 ms floor |
| 16 | 0.16.0 | Chunked multipart upload with resume and server-side digest verification |
| 17 | 0.17.0 | Custom request headers (`--header`, `--user-agent`), `~/.baria2.toml` defaults layered under the CLI, and `make bench-upload` |
| 18 | 0.18.0 | Keep-alive and adaptive split, aria2 JSON-RPC subset, IPv6 + DHT6, ut_pex/endgame/rarest-first, streaming md5, friendly SIGINT, `--exec`, file allocation/disk cache, and the NNTP/NZB/yEnc MVP |
| 19 | 0.19.0 | B-39: HTTP webseed (BEP 19 `url-list`) — a torrent with an empty swarm downloads from its mirrors, piece-verified, rate-limited, resumable |

Working on macOS (arm64) and Linux x86-64-v3 with Blood `0.0.26`. The suite is green:

```
$ make test
passed: 883   failed: 0
```

## Install

One command: the script installs the missing system packages, the pinned Blood toolchain and the
locked dependencies, builds the binary and puts it on your `PATH`.

```sh
curl -fsSLo /tmp/baria2-install.sh https://raw.githubusercontent.com/wdiasvargas/baria2/main/install.sh
sh /tmp/baria2-install.sh          # -> ~/.local/bin/baria2, added to your PATH
```

From a clone it is the same script:

```sh
git clone https://github.com/wdiasvargas/baria2 && cd baria2
./install.sh                 # -> ~/.local/bin/baria2
```

It is safe to rerun: every step is skipped when it is already satisfied.

1. `source` — outside a checkout (the download above) it fetches this repository into
   `~/.cache/baria2/src` first.
2. `platform` — checks the OS/arch and, on Linux x86_64, the x86-64-v3 CPU baseline.
3. `deps` — installs what is missing: Clang >= 16 (`clang-16` on Debian 12/bookworm, `clang` on
   trixie/noble), `lld`, `make`, `binutils`, `git`, `curl`, through apt, dnf, pacman, zypper or
   brew, using `sudo` when you are not root. On an apt archive that never got Clang 16 (Ubuntu
   20.04 focal ships 10, 22.04 jammy ships 14) it adds the official `apt.llvm.org` repository for
   that codename and installs `clang-18`/`lld-18` from there. If the archive's git is older than
   2.26 (Ubuntu 20.04 has 2.25) it adds `ppa:git-core/ppa`, since `blood pkg fetch` runs
   `git config --show-scope`. `--no-deps` turns this off and only prints the commands.
4. `toolchain` — installs the pinned Blood 0.0.26 into `~/.blood` (skipped when present).
5. `build` — `blood pkg fetch`, then `make` with the compiler it found.
6. `install` — copies the binary to `~/.local/bin` (or `/usr/local/bin` when run as root), runs it
   once to verify it starts, and adds `~/.local/bin` to `~/.profile` plus `~/.zshrc` (zsh) or
   `~/.bashrc` (bash) when it is not on your `PATH` yet (`--no-path` turns that off).

### Requirements

| Requirement | Why | Notes |
|---|---|---|
| macOS 15+ arm64, or Linux x86_64 / arm64 | Blood ships `macos-arm64`, `linux-x86_64` and `linux-arm64` toolchains | 32-bit and Windows are not supported |
| **Clang >= 16** | Blood emits opaque-pointer IR; Clang 14 (Debian 12's default) rejects it | `install.sh` installs it (`clang-16` on bookworm, `clang-18` from `apt.llvm.org` on Ubuntu 20.04/22.04) |
| x86-64-v3 on Linux x86_64 | the toolchain and the built binary are compiled for that baseline | Haswell (2013) or newer; some VMs must use CPU type `host` |
| `make`, `binutils` (`strip`), `git`, `curl` or `wget` | build step, smaller binary, `blood pkg fetch` (dependencies are git checkouts), toolchain download | `install.sh` installs them; `--check` lists what is missing |
| ~2 GB free disk | toolchain (172 MB) + build cache (~185 MB) + clang (~210 MB) | the binary itself is ~2 MB |

Useful flags:

```sh
./install.sh --check              # report platform, CPU, clang and tooling; change nothing
./install.sh --system             # /usr/local/bin/baria2 (sudo ./install.sh --system)
./install.sh --prefix "$HOME/bin" # anywhere writable
./install.sh --no-deps            # never touch system packages, only print the commands
./install.sh --no-path            # never edit your shell rc files
./install.sh --refresh-toolchain  # reinstall Blood even if 0.0.26 is present
./install.sh --no-install         # build only, leave the binary in bin/
```

Exit codes: `0` done, `1` failure, `2` a requirement is still missing — the script then prints the
exact package command for apt/dnf/pacman/zypper/apk/brew (for example with `--no-deps`, without a
package manager, or when `sudo` needs a password in a non-interactive shell).

### Manual install

The same steps, done by hand:

```sh
# 1. toolchain (pinned to the version this tree is tested against)
curl -fsSLo /tmp/blood-install.sh https://github.com/anomalyco/blood/raw/HEAD/tools/install/install.sh
test -s /tmp/blood-install.sh && sh /tmp/blood-install.sh --version 0.0.26
export PATH="$HOME/.blood/bin:$PATH"

# 2. dependencies — package.lock carries a provenance receipt per entry, so a fresh
#    machine must fetch them before check/build
blood pkg fetch

# 3. build and install
BLOOD_CC=/usr/bin/clang-16 make      # only needed when your default clang is older than 16
make install PREFIX="$HOME/.local"
```

**Why not `curl … | sh`?** Because a failed download is invisible: `sh` runs an empty script and
the pipeline still exits 0. `ci.yml` already fetches the installer to a file and tests it with
`test -s` before running it, for exactly this reason; do the same by hand.

### Uninstall

```sh
make uninstall PREFIX="$HOME/.local"   # or: rm ~/.local/bin/baria2
rm -rf ~/.blood ~/.cache/blood ~/.cache/baria2   # optional: toolchain, build cache, source cache
```

`install.sh` appends a marked `# >>> baria2 >>>` block to `~/.profile` (and `~/.zshrc` or
`~/.bashrc`) when it adds `~/.local/bin` to your `PATH`; delete that block to undo it.

## Build and test

```sh
export PATH="$HOME/.blood/bin:$PATH"

make               # release build + strip -> bin/baria2
make check         # type and effect checking
make test          # black-box suite
make lint          # style advisories (`blood lint` prints them, never fails)
make lint-strict   # same, but exits non-zero when an advisory is present
make bench         # parametrized, repeated download comparison against aria2c and curl
make bench-upload  # chunked upload against curl (aria2c has no HTTP upload)
make install PREFIX="$HOME/.local"   # copy bin/baria2 into PREFIX/bin
```

Build knobs: `BLOOD=` (compiler path, default `$HOME/.blood/bin/blood`), `BLOOD_CC=` (the C
compiler Blood shells out to), `OUT=` (output path) and `STRIP=true` (keep symbols when
`binutils` is not installed).

## Usage

```sh
# one URL, eight connections, eight segments
baria2 -x 8 -s 8 -d /tmp/dl https://mirror/file.iso

# resume an interrupted download
baria2 -c -d /tmp/dl https://mirror/file.iso

# several URLs at once, four concurrent downloads
baria2 -j 4 -d /tmp/dl https://a/1.iso https://a/2.iso https://a/3.iso

# a torrent, from disk or over HTTP
baria2 -d /tmp/iso debian.torrent
baria2 -d /tmp/iso https://host/file.torrent

# a magnet link (trackers first, DHT when they fail)
baria2 -d /tmp/dl "magnet:?xt=urn:btih:08ada5a7a6183aae1e09d831df6748d566095a10"

# a Usenet download: an NZB index (local or http), one provider over implicit TLS (port 563)
baria2 -d /tmp/dl --nntp-server=news.example.com:563 \
  --nntp-user=me --nntp-pass=secret --nntp-connections=4 release.nzb

# two providers in failover order, STARTTLS on 119, 4 BODY commands in flight per connection
# (the first carries its own credentials; the second falls back to --nntp-user/--nntp-pass.
#  BARIA2_NNTP_SERVER / BARIA2_NNTP_USER / BARIA2_NNTP_PASS fill in when flags/config are absent)
baria2 -d /tmp/dl --nntp-starttls=true \
  --nntp-server=news.example.com#me:secret --nntp-server=backup.example.org \
  --nntp-user=me --nntp-pass=secret --nntp-connections=4 --nntp-pipeline=4 \
  https://index.example/release.nzb

# what is in this swarm? fetch the metadata only and keep the .torrent, no payload
baria2 -d /tmp/dl --bt-metadata-only=true \
  "magnet:?xt=urn:btih:08ada5a7a6183aae1e09d831df6748d566095a10"

# seed what you have: verify from disk, serve for an hour
baria2 -d /tmp/iso --seed-time 60 --listen-port 6881 debian.torrent

# keep the link usable while a big file comes down
baria2 --max-overall-download-limit=5M -d /tmp/dl https://mirror/file.iso

# verify the result before trusting it
baria2 --checksum=sha-256=9f86d0…8e55 -d /tmp/dl https://mirror/file.iso

# a flaky or slow mirror: retry more, wait between tries, drop a trickling transfer
baria2 --max-tries=8 --retry-wait=2 --timeout=30 --connect-timeout=10 \
  --lowest-speed-limit=10K -d /tmp/dl https://mirror/file.iso

# a batch file: one entry per line, TAB-separated mirrors, indented options
baria2 -i downloads.txt
baria2 -i -              # read the list from stdin

# a private CA
baria2 --ca-certificate ./ca.pem https://internal/file.bin

# upload in chunks, or into S3/OpenStack object storage as a multipart object
baria2 --upload=http://host/upload --file=big.iso --chunk-size=8M
baria2 --upload=http://10.0.0.5:9000/bucket/big.iso --file=big.iso \
  --chunk-size=8M --upload-style=s3

# drive it over aria2's JSON-RPC (AriaNg, rclone's aria2 backend, n8n nodes)
baria2 --enable-rpc=true --rpc-listen-port=6800 --rpc-secret=s3cr3t &
curl -s -X POST -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"aria2.addUri","params":["token:s3cr3t",["https://mirror/file.iso"]]}' \
  http://127.0.0.1:6800/jsonrpc
```

## Flags

| Flag | Default | Meaning |
|---|---|---|
| `-x, --max-connection-per-server=<N>` | 8 (max 16) | connections per file when the server supports `Accept-Ranges` |
| `-s, --split=<N>` | 8 | how many ways to split the file; the planner adds work units on top (see *How it works*) |
| `-c, --continue` | off | resume from `<file>.baria2` |
| `-d, --dir=<DIR>` | `.` | output directory |
| `-o, --out=<FILE>` | URL basename | output file name inside `DIR` |
| `-j, --max-concurrent-downloads=<N>` | 4 | URLs downloaded at the same time |
| `-i, --input-file=<FILE\|->` | — | read URIs from a file (`-` = stdin) |
| `--nzb=<FILE\|URL>` | — | download an `.nzb`: local path or `http(s)` URL (fetched with the normal HTTP plumbing); articles by Message-ID, yEnc-decoded, positioned writes; `baria2 FILE.nzb` / `baria2 URL.nzb` is the same |
| `--nntp-server=<HOST[:PORT][#USER:PASS]>` | — | NNTP provider over implicit TLS (default port 563); repeatable for failover (at most 4, tried in order); `#USER:PASS` overrides the global credentials for that provider |
| `--nntp-user=<USER>` / `--nntp-pass=<PASS>` | none | AUTHINFO USER/PASS (RFC 4643); no user means no auth; also read from `BARIA2_NNTP_USER` / `BARIA2_NNTP_PASS` |
| `--nntp-starttls=<true\|false>` | false | dial plain TCP, send STARTTLS, require 382, then handshake on the same socket; the default port becomes 119 |
| `--nntp-pipeline=<N>` | 1 (max 8) | `BODY` commands in flight per connection, replies matched in order; `0`/`1` is strictly sequential |
| `--nntp-connections=<N>` | 4 (max 16) | persistent NNTP connections in the pool, separate from `-x` |
| `--checksum=<TYPE=HEX>` | — | verify the finished file: `sha-1`, `sha-256` or `md5` |
| `--file-allocation=<none\|prealloc\|trunc>` | prealloc | how the `.part` is extended: `none` = writes extend it, `prealloc` = zero-fill to the length (real blocks), `trunc` = `ftruncate` to the length (sparse). `falloc` is refused because `fallocate` is not in this toolchain's stdlib |
| `--disk-cache=<SIZE>` | 0 (off) | bytes of an in-memory cache of piece/chunk digests used by verification and scans; same bytes are not hashed twice while the file's size/mtime stamp holds (`8M`, `0` = off) |
| `--check-integrity=<true\|false>` | false | hash what is already on disk and exit; a torrent's bad pieces are listed |
| `--hash-check-only=<true\|false>` | false | the same verify-only pass: nothing is downloaded or seeded after the check |
| `--max-overall-download-limit=<SPEED>` | 0 (off) | cap on total download throughput |
| `--max-download-limit=<SPEED>` | 0 (off) | cap on one download |
| `--max-overall-upload-limit=<SPEED>` | 0 (off) | cap on total upload throughput |
| `--max-upload-limit=<SPEED>` | 0 (off) | cap on one torrent's upload |
| `--min-split-size=<BYTES>` | 524288 | never plan a work unit smaller than this |
| `--max-tries=<N>` | 4 | attempts per download and per segment (`1` = no retry) |
| `--retry-wait=<SEC>` | 0 | base wait before a retry; the jittered backoff is added on top |
| `--timeout=<SEC>` | 15 | read/idle timeout for one socket read (`0` = wait forever) |
| `--connect-timeout=<SEC>` | 60 | budget for one connect attempt (`0` = let the OS decide) |
| `--lowest-speed-limit=<SPEED>` | 0 (off) | abort a transfer that stays below this rate, e.g. `5K` |
| `--file-allocation=<none\|prealloc\|trunc>` | prealloc | how the `.part` is sized: as written, zero-filled up front, or sparse (`falloc` is refused here) |
| `--disk-cache=<SIZE>` | 0 (off) | bounded in-memory digest cache, e.g. `64M`, so a piece hash is not read twice |
| `--ca-certificate=<FILE>` | system roots | trust this PEM bundle instead |
| `--max-peers=<N>` | 20 | simultaneous BitTorrent peers |
| `--listen-port=<N>` | 6881 | inbound port for seeding (`0` = any) |
| `--seed-time=<MIN>` | 0 | keep seeding this long after completion |
| `--max-uploads=<N>` | 4 | peers unchoked at once |
| `--select-file=<INDEX,...>` | all | fetch only these files of a multi-file torrent (1-based; `1,3-5` or `all`) |
| `--bt-metadata-only=<true\|false>` | false | for a magnet link: fetch the info dictionary and stop, no payload piece requested |
| `--bt-save-metadata=<true\|false>` | false | write a magnet's metainfo as `<infohash>.torrent` (`--out` renames it) |
| `--seed-ratio=<R>` | 0 (no limit) | stop seeding when uploaded/payload reaches R |
| `--bt-stop-timeout=<SEC>` | 0 (off) | stop seeding after SEC without progress |
| `--bt-prioritize-piece=<LIST>` | off | fetch head/tail pieces first, e.g. `head=1M,tail=256K`, so a file plays while it downloads |
| `--stream-piece-selector=<default\|head>` | default | piece order: the peer cursor ring, or lowest free piece first |
| `--no-ut-pex` | off | do not exchange peers over BEP 11 `ut_pex` (received messages are ignored) |
| `--follow-torrent=<true\|false>` | true | when a URL returns a torrent, download its payload instead of saving the `.torrent` |
| `--dht-bootstrap=<host:port,...>` | public routers | DHT entry points |
| `--enable-dht6[=true\|false]` | false | run an IPv6 DHT next to the IPv4 one: magnet lookups and announces use it, and the seeder accepts v6 peers |
| `--dht-entry-point6=<host:port,...>` | public routers | entry points for the IPv6 DHT (`[::1]:6881` or `::1:6881`) |
| `--disable-ipv6[=true\|false]` | false | force IPv4: AAAA answers are skipped and an IPv6 literal URL is refused (exit 3) |
| `--tracker-list=<URL\|FILE>` | `cf.trackerslist.com` | extra trackers merged into every torrent |
| `--no-default-trackers` | off | keep only the torrent's own trackers |
| `--no-dht-announce` | off | do not publish a seeded torrent to the DHT |
| `--dht-listen-port=<PORT>` | = `--listen-port` | UDP port that answers DHT queries |
| `--upload=<URL>` | — | upload a file in chunks instead of downloading |
| `--file=<PATH\|->` | — | source file for `--upload`; `-` reads stdin |
| `--chunk-size=<BYTES\|NM>` | whole file | upload chunk size |
| `--upload-concurrency=<N>` | 2 | chunks in flight at once |
| `--upload-retries=<N>` | 3 | retries per chunk on a transient failure |
| `--upload-session=<ID>` | derived | resume a specific server-side session |
| `--upload-style=<custom\|s3>` | custom | upload protocol: baria2's field contract, or S3/OpenStack multipart |
| `--socks=<HOST:PORT>` | off | tunnel HTTP(S) through a SOCKS5 proxy |
| `--socks-user=<USER>` / `--socks-password=<PASS>` | none | SOCKS5 username/password (RFC 1929); also applies to the proxies below |
| `--all-proxy=<HOST:PORT>` | off | tunnel every request through this proxy (SOCKS5) |
| `--http-proxy=<HOST:PORT>` / `--https-proxy=<HOST:PORT>` | off | proxy for one scheme; wins over `--all-proxy` |
| `--proxy-bypass=<LIST>` | off | hosts to reach directly: names, `.domains`, IPv4 literals/CIDR blocks |
| `--no-proxy[=true\|false]` | false | ignore every configured proxy |
| `--allow-torrent-over-socks=<true\|false>` | false | allow a torrent with a proxy: every TCP peer is tunnelled, DHT and `udp://` trackers are off (without it, B-15 refuses with exit 2) |
| `--http-user=<USER>` / `--http-passwd=<PASS>` | none | HTTP credentials (Basic/Digest); override `.netrc` |
| `--no-netrc` | off | do not read `$NETRC` / `~/.netrc` |
| `--header=<NAME: VALUE>` | — | add a request header (repeatable); a `user-agent` header here is honored |
| `--user-agent=<UA>` | `baria2/0.1` | User-Agent sent with every HTTP request |
| `--allow-overwrite[=true\|false]` | false | replace a target that already exists instead of refusing (exit 13 with overwrite and renaming off) |
| `--auto-file-renaming[=true\|false]` | true | when the target exists, take the next free `name.N.ext` |
| `--remote-time[=true\|false]` | false | set the file's mtime from the server's `Last-Modified` |
| `--conditional-get[=true\|false]` | false | ask with `If-Modified-Since`; an HTTP 304 leaves the local file untouched |
| `--content-disposition-default-utf8[=true\|false]` | false | read a `Content-Disposition` filename as UTF-8 when it names no charset |
| `--follow-metalink[=true\|false]` | false | Metalink is out of scope: `=true` exits 2 (a `.meta4` is saved as a plain file) |
| `-Z, --parameterized-uri[=true\|false]` | false | expand `[001-100]`, `[a-z]` and `{a,b}` patterns in the URL |
| `--bt-load-saved-metadata[=true\|false]` | false | reuse `<infohash>.torrent` from `--dir` or `~/.cache/baria2` before asking the swarm |
| `-h, --help` | — | print the usage summary with every flag and exit |
| `-q, --quiet` | off | no progress output |
| `--log=<FILE>` | — | append the run's messages and summary records to FILE as well (exit 9 if unwritable) |
| `--summary-interval=<SEC>` | 0 (off) | write a summary record to the `--log` file every SEC seconds |
| `--exec=<COMMAND>` | — | run COMMAND after a successful transfer, with the finished file's path appended as its last argument (repeatable) |
| `--enable-rpc=<true\|false>` | false | serve the aria2 JSON-RPC subset over HTTP and stay running |
| `--rpc-listen-port=<PORT>` | 6800 | port the JSON-RPC listener binds |
| `--rpc-listen-all=<true\|false>` | false | bind `0.0.0.0` instead of `127.0.0.1` |
| `--rpc-secret=<TOKEN>` | — | require `token:<TOKEN>` as the first positional RPC parameter |

Both `--flag=value` and `--flag value` are accepted, as are glued short forms (`-x8`, `-s4`).

## Config file

`~/.baria2.toml` holds defaults; the CLI overrides them. A missing file means the built-in
defaults. Keys are flat (no tables/arrays), one per line, with `#` comments; `_` is accepted
where `-` is used. Values are quoted strings or bare integers/rate limits (`2M`, `800K`, `0` =
off).

| Key | Flag |
|---|---|
| `dir` | `-d, --dir` |
| `split` | `-s, --split` |
| `max-connection-per-server` | `-x, --max-connection-per-server` |
| `max-concurrent-downloads` | `-j, --max-concurrent-downloads` |
| `max-tries` | `--max-tries` |
| `retry-wait` | `--retry-wait` |
| `timeout` | `--timeout` |
| `connect-timeout` | `--connect-timeout` |
| `lowest-speed-limit` | `--lowest-speed-limit` |
| `max-overall-download-limit` | `--max-overall-download-limit` |
| `max-download-limit` | `--max-download-limit` |
| `max-overall-upload-limit` | `--max-overall-upload-limit` |
| `max-upload-limit` | `--max-upload-limit` |
| `user-agent` | `--user-agent` |
| `socks` | `--socks` |
| `all-proxy` / `http-proxy` / `https-proxy` | `--all-proxy` / `--http-proxy` / `--https-proxy` |
| `proxy-bypass` | `--proxy-bypass` |
| `no-proxy` | `--no-proxy` |
| `nzb` | `--nzb` |
| `nntp-server` / `nntp-user` / `nntp-pass` | `--nntp-server` / `--nntp-user` / `--nntp-pass` (repeat the line — or a comma list — for several providers) |
| `nntp-starttls` | `--nntp-starttls` |
| `nntp-pipeline` | `--nntp-pipeline` |
| `nntp-connections` | `--nntp-connections` |
| `log` | `--log` |
| `summary-interval` | `--summary-interval` |
| `file-allocation` | `--file-allocation` |
| `disk-cache` | `--disk-cache` |
| `exec` | `--exec` (repeatable: one line per command) |

Example:

```toml
# ~/.baria2.toml
dir = "Downloads"
split = 4
max-connection-per-server = 4
max-download-limit = 2M
user-agent = "baria2/0.17"
```

An unknown key or an invalid value exits 2; the CLI wins over the file for anything it sets.

## Post-download hook (`--exec`)

`--exec=<COMMAND>` runs a command after a transfer has produced a payload file, with the
finished file's path appended as the command's last argument (aria2's convention). The flag is
repeatable and the commands run in the order given; `exec = "..."` lines in the config file add
to the same list.

`COMMAND` is split on whitespace and executed directly, without a shell. A token that starts
with `'` or `"` must end with the same quote and keeps the spaces inside it (the quotes are
removed); there are no escape sequences, and quotes anywhere else are ordinary characters. For
`/usr/bin/convert --resize "a b"`, the arguments are `/usr/bin/convert`, `--resize`, `a b`,
then the downloaded path.

The hook is waited for, but it never decides the download's exit code: a command that cannot
start or exits nonzero prints `baria2: warning: --exec ...` and the download still exits 0. The
hook does not run when the transfer fails, when `--checksum` rejects the file, under
`--check-integrity`/`--hash-check-only`, for a metadata-only magnet, or when a conditional GET
answers HTTP 304 (an existing file is not a payload produced by this run). For a torrent it runs
once per selected payload file, in torrent order, when the set finishes in this run and before
the `--seed-time` window; a torrent that was already complete on disk runs nothing.

## HTTP authentication

`--http-user` / `--http-passwd` send credentials for servers that challenge with Basic or Digest
(Digest `MD5`/`SHA-256`, `qop=auth`, optional `opaque`). The client waits for the 401, parses the
challenge, and resends the request with `Authorization`; a `stale` nonce is retried with a fresh
nonce. A wrong or missing credential exits 3.

Credentials resolve in this order: CLI flags > `.netrc` (`$NETRC`, else `$HOME/.netrc`; `machine`
entries first, then `default`) > none. `--no-netrc` disables the file. Credentials are only sent
after a challenge, never on the first unauthenticated request.

```sh
baria2 --http-user alice --http-passwd s3cr3t https://example.com/private/file.iso
# or, with ~/.netrc:
machine example.com
login alice
password s3cr3t
```

Not implemented: NTLM/Negotiate, Digest `auth-int`, and per-URL credential files (B-33 covers
client certificates; this stays scoped to the HTTP auth challenge).

### Usenet credentials

The provider list is `--nntp-server` (repeatable, at most 4, tried in order; config keys
`nntp-server` repeat the same way or take a comma list), else `BARIA2_NNTP_SERVER` (comma-separated)
when neither flag nor `~/.baria2.toml` names one. Credentials are the provider's own `#USER:PASS`,
else `--nntp-user` / `--nntp-pass` (flag, then config file), else `BARIA2_NNTP_USER` /
`BARIA2_NNTP_PASS`. `--nntp-pass` without a user is exit 2.

## Exit codes

Compatible with aria2c, so wrappers and cron jobs keep working:

| Code | Meaning |
|---|---|
| 0 | success |
| 2 | bad command line, invalid flag, timeout |
| 3 | malformed URL or resource not found (`404`) |
| 6 | network problem, DNS failure, TLS rejection |
| 7 | download incomplete, peer failure |
| 9 | disk or write error |
| 18 | file size does not match `Content-Length`, the known size, or there is nothing to validate against |
| 32 | checksum mismatch (the file is removed after a download; `--check-integrity` leaves it in place) |

## Machine-readable log

`--log=<FILE>` appends the run's messages to a file in addition to the terminal, and every run
ends with one JSON record. `--summary-interval=<SEC>` adds a record every SEC seconds (`0`, the
default, keeps only the final one). Each record is a human line followed by one line of JSON, so
`tail -n 1` is parseable:

```json
{"status":"active","bytes":2293760,"total":5242880,"speed":802000,"connections":4,"percent":43}
{"status":"complete","bytes":5242880,"total":5242880,"speed":0,"connections":0,"percent":100}
{"status":"error","bytes":12288,"total":5242880,"speed":0,"connections":1,"percent":0,"error":7}
```

`status` is `active`, `complete` or `error`; `bytes`/`total` are absolute byte counts, `speed` is
bytes per second over the summary interval, and `error` carries the exit code of a failed run.
When two or more connections carried the transfer, a record also carries a `workers` array of
`{"id","bytes","speed"}` rows — one per connection — so a supervisor can tell which of them was
the slow one. With one connection the record keeps exactly the shape above.
Records are append-only, and the last JSON line of a run is the outcome. `--log` is created (or
appended to) before the first transfer; a path that cannot be written exits 9. Torrent and upload
modes keep their current output.

## Interrupting a run (Ctrl-C)

On the HTTP and batch paths, `SIGINT` is a stop, not a crash: at the next poll tick the workers
leave at their current work-unit boundary, the `<file>.baria2` control file and the `.part` are
persisted as they are, the run prints how to resume (`rerun with -c to resume`) and exits **7**
(`download incomplete`), the code a cancelled RPC job and `--lowest-speed-limit` already use.
`baria2 -c …` then picks the transfer up where it stopped. Records written by `--log` still end
with an `error` record carrying code 7.

A second Ctrl-C does not wait for the checkpoint: it terminates the process at once with **130**
(the status a shell reports for a `SIGINT` death). This runtime's `std.sys.Signals.close` leaves
`SIGINT` ignored instead of restoring its default action, so the second keypress is answered
between worker joins rather than by the kernel; if the graceful exit has already finished, the
run ends with 7 instead. A keypress during the probe/TLS dial (before there is a `.part` to save),
and the torrent, upload and RPC paths, keep the shell's default meaning.

## How it works

```
main.blood ──► download.blood ──► segment.blood ──► worker.blood ──► http.blood ──► net.blood
           └─► torrent_engine.blood ──► tracker / dht / peer / seeder ──► pieces.blood
```

Two engines share one transport layer: `net.open` returns the same buffered socket whether
the connection is plain or TLS, so the HTTP parser, the range engine, the tracker client and
the peer wire never branch on transport.

Segmentation is adaptive. The file is cut into work units of at least `--min-split-size`
bytes — roughly four per `-s` segment, so a 5 MiB file at the default 512 KiB floor is ten
units — and the fixed pool of `-x` connections pulls units from one shared queue. A
connection that finishes a unit takes the next one, so a fast connection ends up carrying
more of the file and a connection the server throttles holds only its own unit instead of
capping the whole download at its speed. `-s 1` still means "do not split", and a resumed
run keeps the unit layout recorded in `<file>.baria2`, so its offsets stay valid. The same
sidecar carries a SHA-256 for every completed 1 MiB chunk: `-c` re-hashes those chunks before
trusting them, and a chunk that no longer matches — a torn write, a truncated `.part`, a
different file at that path — sends the resume back to that chunk's first byte instead of
keeping bytes that are no longer what they claim to be.

Batch mode deserves a note of its own: an input file is the same format aria2 uses — one
download per line, extra URIs on that line separated by a TAB are mirrors, and indented
`key=value` lines (`dir`, `out`, `split`, `max-connection-per-server`, `min-split-size`,
`continue`, `checksum` and the four rate limits) apply to the entry above them, overriding the
matching command-line flag for that download only. A failing entry does not stop the batch; the exit
code reports the first failure and every other entry still completes.

Checksums follow aria2's syntax (`--checksum=sha-256=…`) and apply per download; in a batch
file each entry can carry its own `checksum=` line. The digest is computed over the finished
file in 1 MiB chunks (constant memory), and a mismatch deletes the payload — a wrong file left
on disk is worse than no file. All three types stream: `sha-1` and `sha-256` through
`std.crypto`, and `md5` through the project's own incremental RFC 1321 state (`src/md5.blood`),
because the installed Blood std only ships a one-shot `std.crypto.md5` — so a multi-gigabyte
file is hashed without ever being read whole.

`--check-integrity` makes the check the whole job: it hashes what is already on disk and exits
without a byte of transfer. For a URL or a plain path the target is the output file (or its
`.part`) under `--dir`, checked against `--checksum` and — when a resume sidecar exists —
against the size recorded there: `0` match, `32` mismatch, `18` size/validation, `9`
unreadable. For a `.torrent`, every piece is re-SHA-1'd against the metainfo and the bad and
missing indexes are listed, with exit `7` while anything is incomplete. No tracker is
announced, no peer is dialled and nothing is seeded, which is what makes `--hash-check-only`
safe to run over a live payload directory; a magnet needs B-28's saved `<infohash>.torrent`,
because fetching the metadata would itself be a transfer.

### Upload protocols

`--upload` speaks two wire protocols, chosen with `--upload-style`. The default is baria2's own
field contract: every chunk is a `multipart/form-data` POST carrying `session`, `chunk_index`,
`chunk_offset`, `chunk_count`, `filename` and the bytes in `file`, and the finished chunks are
recorded in `<file>.baria2-upload`, so a rerun resumes instead of re-sending. A server has to be
written against those fields.

`--file=-` uploads a pipe. Standard input is spooled to `<dir>/baria2-stdin.bin` in 1 MiB reads
and writes — memory stays flat while spooling, the disk file costs the body's size — and then
the ordinary planner runs, so `--chunk-size`, `--upload-concurrency`, rate limits and resume all
mean the same thing. The spool is removed on success; a failed run keeps it and its sidecar, so
replaying the same bytes resumes, and the session is derived from the body's SHA-256, so a
different pipe of equal length starts a new session instead of merging chunks. The server-side
name is `--out` when given, otherwise `stdin.bin`. Empty stdin exits 2 before any network I/O.
Both protocols read chunk bodies from that spool, so `--upload-style=s3` works with `--file=-`
too. As with a named file, no `--chunk-size` means one request body for the whole input: pass
one (8M, say) when the pipe can be large.

Every chunk body is read from disk through one 1 MiB buffer and its SHA-256 is computed from
those same bytes; the digest travels as `X-Chunk-SHA256` on the custom POST and on each S3
`UploadPart`. An 8 MiB chunk therefore occupies one body buffer, not a chunk copy plus the
request body.

`--upload-style=s3` speaks S3/OpenStack multipart instead, so the same file goes into bucket
storage unchanged: `POST <object>?uploads` returns an `UploadId`, each part is a plain
`PUT <object>?partNumber=N&uploadId=…` whose ETag response header is remembered, and
`POST <object>?uploadId=…` finishes with the part list (numbers plus those ETags) in XML. A part
the service refuses (4xx) or a completion that fails sends `DELETE <object>?uploadId=…`
(AbortMultipartUpload), so a failed run leaves no half-finished upload behind; a 5xx or a broken
connection is retried like any other chunk. `--file`, `--chunk-size`, `--upload-concurrency`,
`--upload-retries`, `--header` and the upload rate limit mean the same in both modes. The sidecar
does not apply in S3 mode — resume is the service's `UploadId`, not a local file.

Requests are unsigned: the `--upload-style=s3` path targets object storage on a trusted network.
SigV4 is a signing step in `send_body()` (sign method, target, headers and body, then add
`Authorization` / `x-amz-date` / `x-amz-content-sha256`), not a different protocol.

### Tor and `.onion`

With a Tor daemon running (`brew install tor`, `tor` listening on 127.0.0.1:9050):

```
baria2 --socks=127.0.0.1:9050 http://duckduckgogg42xjoc72x3sjasowoarfbgcmvfimaftt6twagswzczad.onion/
```

Verified end to end: a 512 KiB file served from a hidden service came down through Tor and
matched `curl --socks5-hostname` byte for byte (same SHA-256), and the same URL without
`--socks` fails at DNS, as it must.

Throughput on this lab's Tor path is about 30 KB/s: a 5 MiB transfer did not finish in 90 s even
with curl, so the bottleneck is the circuit, not baria2 (curl and baria2 agree byte for byte). The
knobs that move that number live in `torrc`:

- **A dedicated entry guard.** `UseEntryGuards 1` with a small fixed `EntryNodes` set gives a
  stable, already-warmed guard instead of a shared, queued one — the biggest single win here.
  A guard you run yourself is the cleanest version of this.
- **`MaxCircuitDirtiness 1800`** (default 600 s). A real-world download can outlast ten minutes;
  raising this keeps the stream on one circuit instead of rebuilding mid-transfer. The trade-off
  is longer exposure on a single circuit.
- **A non-bottlenecked bridge.** `UseBridges 1` plus an `obfs4` or `snowflake` bridge with real
  bandwidth: the bridge is often the throttled hop, and a fast bridge beats a slow exit.
- **One connection.** `-x 1`: baria2 reuses the connection (B-01/B-02), and every extra connection
  is another circuit.

BitTorrent over the proxy is opt-in (`--allow-torrent-over-socks=true`) and deliberately TCP-only:
every peer gets its own circuit, which Tor handles poorly, and DHT/`udp://` trackers are disabled
for that run. Use it for small torrents, not for bulk.

Tor is still multi-hop and high-latency; these knobs turn tens of seconds into seconds for a few
hundred kilobytes, not into megabytes per second.

`--socks=host:port` in general tunnels any HTTP/HTTPS request:
 Hostnames are handed
to the proxy as `ATYP=domain`, so resolution happens there — that is what makes `.onion` addresses
possible and what stops DNS from leaking to the local resolver. TLS still runs end to end on top
of the tunnel, verified by SNI and SAN as usual. A dead proxy is a hard error (exit 6), never a
silent fallback to a direct connection.

### Per-scheme proxies and bypass (aria2's names)

`--socks` is one switch for the whole run; `--all-proxy`, `--http-proxy`, `--https-proxy`,
`--proxy-bypass` and `--no-proxy` are the aria2-compatible selection on top of it:

| Setting | Applies to |
|---|---|
| `--http-proxy=HOST:PORT` | every `http://` request (whichever host, except the bypassed) |
| `--https-proxy=HOST:PORT` | every `https://` request |
| `--all-proxy=HOST:PORT` | any request no scheme-specific proxy covers |
| `--socks=HOST:PORT` | the same requests `--all-proxy` covers, when `--all-proxy` is unset |
| `--proxy-bypass=LIST` | hosts that are dialled directly instead |
| `--no-proxy` | everything is dialled directly; the configured proxies are ignored |

Precedence for one request is: the proxy naming its scheme, then `--all-proxy`, then `--socks`.
The decision is made per request from that request's host and scheme, so a redirect to another
scheme or another host is judged again — `https://` at the end of a redirect chain uses
`--https-proxy`, not the `--http-proxy` that started it.

Every proxy in this build is a **SOCKS5** endpoint (`host:port` or `socks5://host:port`): the
HTTP CONNECT proxy protocol is not implemented, and `--http-proxy=http://…` is rejected with
exit 2 rather than mangled into a hostname. `--socks-user`/`--socks-password` apply to all of
them; aria2's per-proxy credentials are not implemented.

`--proxy-bypass` takes comma- or space-separated entries in three forms: an exact hostname
(`localhost`, `files.example.com`), a domain with a leading dot (`.example.com`, which also
covers `example.com` itself and everything under it) and an IPv4 literal or CIDR block
(`10.0.0.7`, `10.0.0.0/8`, `192.168.0.0/16`). A malformed entry — a bad width, a numeric token
that is not an address, an empty list — exits 2, so a typo cannot silently disable a bypass.

`.onion` names are the exception to bypassing: they only exist inside a proxy, so a bypass entry
that names one is **ignored** and the request still goes through the proxy. `--no-proxy` with an
`.onion` URL is refused with exit 2 instead of failing at DNS, because there is no route to it
in the first place. A torrent over any configured proxy is refused (exit 2) for the reason in
B-15: DHT, UDP trackers and peer connections never pass through a TCP proxy.

Rate limits are token buckets (aria2's four flags, values like `5M` or `800K`, 1024-based).
Each bucket starts full, so the first second runs at twice the nominal rate before settling —
the same burst behaviour aria2 has, and the reason a test asserts a lower bound on elapsed
time rather than an average. The aggregate and per-download buckets both apply, and the same
gates cover BitTorrent pieces in and out.

Design points worth calling out:

- **Spans, not re-encoding.** `info_hash` is the SHA-1 of the published bytes of the `info`
  dictionary, so the bencode decoder keeps `(start, len)` spans and hashes the original buffer.
- **Offsets, not buffers.** Segments and pieces are written with positioned writes into the
  final file; a piece spanning two files of a multi-file torrent is split across them.
- **Verify before writing.** A piece is hashed and only then stored; a bad piece goes back on
  the queue instead of onto disk.
- **Shared state, one source of truth.** Downloader and uploader read the same per-piece state,
  which is what lets a restart resume and a complete torrent seed without re-downloading.

More detail: [`docs/architecture.md`](docs/architecture.md),
[`docs/protocols.md`](docs/protocols.md), and the engineering backlog in
[`docs/backlog.md`](docs/backlog.md).

## Verification

Every row was produced by running the binary and comparing bytes, exit codes or published
checksums — no mocks, no assertions on log text.

| Scenario | Result |
|---|---|
| 100 MiB, `-x 8 -s 8` | 8 concurrent `206` responses, byte-exact, exit 0 |
| 5 runs of the same 100 MiB file | 5/5 identical SHA-256 |
| `-x 1 -s 1` | byte-exact |
| `--flag=value`, `--flag value`, `-x4 -s4` | all accepted |
| Server without ranges | one connection, byte-exact |
| Unknown length + chunked encoding | decoded, byte-exact |
| `302` and three chained `302`s | followed, byte-exact |
| `kill -9` mid-download, then `-c` | resumed from the control file, byte-exact |
| Server drops the body mid-segment | reconnected and finished, byte-exact |
| `404` / unresolvable host / bad flag / no URL | exit 3 / 6 / 2 / 2 |
| TLS 1.3 server, `--ca-certificate` | ranged, chunked and 302 downloads byte-exact |
| Untrusted certificate | refused, exit 6 |
| **HTTPS, kernel.org, 141 MB** | matches the published `sha256`; 14.8 s vs aria2c 16.3 s vs curl 24.4 s |
| BitTorrent, single-file torrent | every piece SHA-1 verified, bytes identical |
| BitTorrent, three-file torrent | pieces straddle file boundaries and reassemble exactly |
| BitTorrent, corrupted piece | rejected, reported incomplete (exit 7) |
| Magnet + tracker | metadata via `ut_metadata`, bytes identical |
| Magnet, DHT only (no tracker) | `get_peers` finds the peer, download identical |
| Magnet with an invalid hash | rejected, exit 3 |
| Magnet with `--bt-metadata-only` | `.torrent` written with the magnet's info hash, no payload file, exit 0 |
| Seeding to a second peer | 16/16 pieces served, SHA-256 identical to the source |
| Seeding a torrent already on disk | verified from disk and served, no re-download |
| Community tracker list | 140 entries parsed, 139 usable (HTTP + UDP) trackers merged, 37 peers on a live torrent |
| DHT against the live network | 103 peers for a popular hash in one lookup |

### Large remote file (3.7 GiB, 1/8/16 connections)

One Debian DVD-1 ISO (3,964,551,168 bytes) from a remote mirror. Two runs at 1 connection,
one run at 8/16, no warm-up; the cells are sequential, so the 8/16 rows are single-run
readings, not replicated intervals.

| connections | baria2 | aria2c | verdict |
|---|---|---|---|
| 1  | 201.237 s — 18.8 MiB/s | 200.308 s — 18.9 MiB/s | parity (aria2c 1.005×) |
| 8  | 90.902 s — 41.6 MiB/s | 84.426 s — 44.8 MiB/s | aria2c 1.077× faster |
| 16 | 88.033 s — 42.9 MiB/s | 84.204 s — 44.9 MiB/s | aria2c 1.046× faster |

Every run matched the expected size; there was no reference SHA for this remote cell, so
integrity here is size-based, not hash-based — the local suite is byte-exact. Both tools
scale ~2.3× from 1 to 8 connections and then plateau near 45 MiB/s: that is the link/mirror,
not the client. The 5–8% edge for aria2c at 8/16 is small and comes from single runs; at
1 connection the difference is within noise.

`make bench` and the TLS fixtures skip gracefully when `aria2c` or a TLS 1.3-capable Python is
missing.

## Limitations

- **Blood's TLS stack is pre-alpha and unaudited.** This is a laboratory client; the parsing
  and protocol code is careful, the crypto underneath is not something to trust with secrets.
- TLS 1.3 only (no 1.2 fallback), no session resumption, so each segment connection pays a
  handshake; RSA trust anchors only. A server that speaks only TLS 1.2 is refused with
  `Alert { code: 40 }` at ServerHello — the same alert an expired or self-signed certificate
  produces, because the handshake never reaches validation. `tls-v1-2.badssl.com` is the
  reproducible case; other clients fetch from it.
- BitTorrent is v1 only: no v2/hybrid torrents, no WebSocket trackers, no encryption (MSE/PE —
  the crypto surface has no RC4 or DH).
- Webseed (BEP 19 `url-list`) is one HTTP connection per mirror: a piece the mirror fails three
  times is left to the swarm, `url-list` entries that are not http(s) are ignored, and a relative
  entry needs the `.torrent` to have been fetched from a URL (a local `.torrent` has no base). BEP
  17 (`httpseeding`) is not implemented.
- The DHT node answers queries but keeps no routing table of its own: it replies with the nodes
  it learned this run, and stores announcements in memory only (30-minute TTL). The saved node
  table is capped at 200 entries.
- IPv6 is on both paths now: `http://[::1]:8080/file.bin` parses (the brackets stay in the
  `Host:` header), an IPv6 literal is dialled directly, and a DNS name's A and AAAA addresses
  are tried one after the other in resolver order — no Happy Eyeballs (RFC 8305), so an
  unreachable first family costs one connect timeout. `--enable-dht6` gives the DHT an IPv6
  socket and its own `dht-nodes6.txt` table (BEP 32 `nodes6`/`values6` records); the seeder
  then also accepts v6 peers, and `--dht-entry-point6` names its bootstrap routers.
  `--disable-ipv6` forces IPv4: AAAA answers are skipped everywhere and an IPv6 literal URL
  is refused with exit 3.
- Choking is a fixed slot count (`--max-uploads`), not tit-for-tat.
- No HTTP CONNECT proxy support (only SOCKS5) and no per-proxy credentials, and `--socks` covers
  HTTP(S) requests only: a torrent or magnet combined with it is refused with exit 2 (B-15) unless
  `--allow-torrent-over-socks=true` opts into TCP peer tunnelling (DHT and `udp://` trackers off).
- Usenet: no XOVER browsing, posting or `COMPRESS DEFLATE`, and no PAR2 verification or RAR/7z
  extraction. Failover tries the providers strictly in order (provider 0 for every article until
  it answers 430 or fails); when one provider answers 430 and another is unreachable the run
  reports exit 6. `--out` names the file; without it the target is `nzb-N.bin`.
- The JSON-RPC surface (`--enable-rpc`) is a subset: `aria2.addUri`, `aria2.tellStatus`,
  `aria2.getGlobalStat`, `aria2.remove`, `aria2.forceRemove`, `aria2.getVersion`, HTTP
  downloads only. No XML-RPC, `system.*`, pause/seek, notifications or BitTorrent gids.
- Real-swarm behaviour depends on peers actually being reachable; a lookup can return dozens
  of peers that are all behind NAT.

## Roadmap

What is actually open is [`docs/backlog.md`](docs/backlog.md), each item with the evidence that
put it there. At 0.19.1 that is: the two TLS items blocked inside the toolchain (B-06 session
resumption, B-33 client certificates and an explicit insecure switch — `tls.ClientConfig` has
neither field), BitTorrent encryption MSE/PE (no RC4 or DH in `std.crypto`), B-19 Windows (Blood
0.0.26 ships a `windows-x86_64` archive, but both installers are POSIX shell scripts) and BEP 17
`httpseeding`.

## Project layout

```
main.blood              entry point and dispatch
package.blood           package metadata, deps and capability grants
src/                    the engine, one responsibility per module
tests/                  fixtures (HTTP server, seeder, leecher) and the suite
docs/                   architecture, protocols, testing, performance
install.sh              platform/clang checks, toolchain, build, install into PREFIX/bin
.github/workflows/ci.yml   check + build + suite
```

## Contributing

Read [`CONTRIBUTING.md`](CONTRIBUTING.md). Short version: `make check`, `make test`, assert on
bytes or exit codes, and keep the fixtures deterministic.

## License

MIT — see [`LICENSE`](LICENSE).
