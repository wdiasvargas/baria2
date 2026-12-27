#!/bin/bash
# Entry point for `make bench`: the real work lives in tests/bench.py.
#
#   ./tests/bench.sh                                   # 256 MiB, 1 and 8 connections, 7 runs each
#   ./tests/bench.sh --size 512 --conns 1,4,16 --runs 10
#   ./tests/bench.sh --url https://mirror/file.iso --conns 1,8
#
# Arguments are forwarded verbatim. Exits non-zero when a run failed or produced wrong bytes,
# because a fast download of the wrong file is not a result.
set -u
cd "$(dirname "$0")/.." || exit 1

command -v aria2c >/dev/null || { echo "aria2c not installed: brew install aria2" >&2; exit 2; }

if [ "$#" -eq 0 ]; then
  exec python3 tests/bench.py --size 256 --conns 1,8 --runs 7
fi
exec python3 tests/bench.py "$@"
