#!/bin/sh
# baria2 installer — toolchain, dependencies, build and install in one pass.
#
#   ./install.sh                 # ~/.local/bin/baria2 (no root needed)
#   ./install.sh --system        # /usr/local/bin/baria2 (root)
#   ./install.sh --check         # report what is missing, change nothing
#
# What it does, in order:
#   1. checks the platform and, on Linux x86_64, the x86-64-v3 CPU baseline
#   2. finds a Clang >= 16 (Blood emits opaque-pointer IR that Clang 14 cannot read)
#   3. installs the pinned Blood toolchain into $HOME/.blood (skipped if present)
#   4. runs `blood pkg fetch` (package.lock carries a provenance receipt per dependency)
#   5. builds with `make` and installs the binary into a directory on your PATH
#
# Explicit flags: --prefix DIR, --blood-version VER, --refresh-toolchain,
#                 --no-install, --force, --check, --help.
set -eu

PROG=baria2
BLOOD_PIN=0.0.25
INSTALLER_URL=https://github.com/anomalyco/blood/raw/HEAD/tools/install/install.sh
MIN_CLANG=16

say()  { printf '%s\n' "$*"; }
warn() { printf 'baria2-install: %s\n' "$*" >&2; }
die()  { warn "$*"; exit 1; }

usage() {
  cat <<'EOF'
usage: ./install.sh [options]

  --prefix DIR         install the binary into DIR/bin        (default: $HOME/.local)
  --system             shorthand for --prefix /usr/local (needs root)
  --blood-version VER  Blood toolchain version to install     (default: 0.0.25, the pin)
  --refresh-toolchain  reinstall even when that version is already present
  --no-install         build only; do not copy the binary
  --force              continue past the x86-64-v3 check (expect SIGILL if it fails)
  --check              report environment and requirements, change nothing
                       (exit 0 = ready to build, 2 = a requirement is missing)
  -h, --help           this text

Exit codes: 0 ok · 1 failure · 2 missing requirement (see the printed commands)
EOF
}

prefix="${HOME:-/root}/.local"
blood_version=$BLOOD_PIN
refresh=0
do_install=1
force=0
check_only=0

while [ $# -gt 0 ]; do
  case $1 in
    --prefix)      [ $# -ge 2 ] || die "--prefix needs a value"; prefix=$2; shift 2 ;;
    --prefix=*)    prefix=${1#*=}; shift ;;
    --system)      prefix=/usr/local; shift ;;
    --blood-version) [ $# -ge 2 ] || die "--blood-version needs a value"; blood_version=$2; shift 2 ;;
    --blood-version=*) blood_version=${1#*=}; shift ;;
    --refresh-toolchain) refresh=1; shift ;;
    --no-install)  do_install=0; shift ;;
    --force)       force=1; shift ;;
    --check)       check_only=1; shift ;;
    -h|--help)     usage; exit 0 ;;
    *) die "unknown option '$1' (try --help)" ;;
  esac
done

CDPATH=
repo_dir=$(cd -- "$(dirname -- "$0")" && pwd)
cd "$repo_dir"
[ -f package.blood ] || die "package.blood not found — run this from the baria2 checkout"
pkg_version=$(sed -n 's/^[[:space:]]*version:[[:space:]]*"\(.*\)"/\1/p' package.blood | head -1)

# ---------------------------------------------------------------- 1. platform
os=$(uname -s)
arch=$(uname -m)
case "$os/$arch" in
  Linux/x86_64|Linux/amd64)   plat=linux-x86_64 ;;
  Linux/aarch64|Linux/arm64)  plat=linux-arm64 ;;
  Darwin/arm64)               plat=macos-arm64 ;;
  *) die "unsupported platform $os/$arch — Blood ships linux-x86_64, linux-arm64 and macos-arm64" ;;
esac
say "platform: $plat"

missing_v3=
if [ "$plat" = linux-x86_64 ] && [ "$force" -eq 0 ]; then
  flags=$(sed -n 's/^flags[[:space:]]*:[[:space:]]*//p' /proc/cpuinfo 2>/dev/null | head -1)
  [ -n "$flags" ] || die "cannot read CPU flags from /proc/cpuinfo (use --force to skip the check)"
  need="avx2 bmi1 bmi2 fma movbe f16c"
  for f in $need; do
    case " $flags " in *" $f "*) ;; *) missing_v3="$missing_v3 $f" ;; esac
  done
  # lzcnt is called abm on some kernels, osxsave appears as xsave
  case " $flags " in *" abm "*|*" lzcnt "*) ;; *) missing_v3="$missing_v3 lzcnt" ;; esac
  case " $flags " in *" xsave "*) ;; *) missing_v3="$missing_v3 xsave" ;; esac
  if [ -n "$missing_v3" ]; then
    warn "this CPU lacks x86-64-v3 features:$missing_v3"
    warn "the Blood toolchain and the built binary require x86-64-v3 (Haswell/2013 or newer;"
    warn "some VMs mask it — enable 'host' CPU type). Use --force only to try anyway."
    exit 2
  fi
  say "cpu: x86-64-v3 ok"
fi

# ------------------------------------------------------------------ 2. clang
clang_major() { # path -> major version on stdout, nothing on failure
  v=$("$1" --version 2>/dev/null | head -1) || return 1
  n=$(printf '%s' "$v" | sed -n 's/.*version[[:space:]]\{1,\}\([0-9][0-9]*\).*/\1/p')
  [ -n "$n" ] && printf '%s' "$n"
}

deps_hint() {
  say ""
  say "Install Clang >= $MIN_CLANG and the build tools, then rerun this script:"
  if [ "$plat" = macos-arm64 ]; then
    say "  brew install llvm git make"
    say "  export BLOOD_CC=\"\$(brew --prefix llvm)/bin/clang\"   # the Xcode clang may be older"
    return
  fi
  if command -v apt-get >/dev/null 2>&1; then
    say "  sudo apt-get update"
    say "  sudo apt-get install -y clang-16 lld-16 make binutils git curl ca-certificates"
    say ""
    say "  Note: plain 'apt install clang' gives Clang 14 on Debian 12/bookworm, which Blood"
    say "  rejects (opaque-pointer IR). Use the versioned package (clang-16, clang-17, ...)"
    say "  or apt.llvm.org for a newer one."
  elif command -v dnf >/dev/null 2>&1; then
    say "  sudo dnf install -y clang lld make binutils git curl ca-certificates"
  elif command -v pacman >/dev/null 2>&1; then
    say "  sudo pacman -S --needed clang lld make binutils git curl ca-certificates"
  elif command -v zypper >/dev/null 2>&1; then
    say "  sudo zypper install -y clang lld make binutils git curl ca-certificates"
  elif command -v apk >/dev/null 2>&1; then
    say "  sudo apk add clang lld make binutils git curl ca-certificates"
  else
    say "  install clang>=16, lld, make, binutils, git and curl (or wget) with your package manager"
  fi
}

clang_path=
clang_version=
for cand in ${BLOOD_CC:-} ${CC:-} clang clang-20 clang-19 clang-18 clang-17 clang-16 clang-15 clang-14; do
  [ -n "$cand" ] || continue
  path=$(command -v "$cand" 2>/dev/null) || continue
  [ -x "$path" ] || continue
  ver=$(clang_major "$path") || continue
  [ -n "$ver" ] || continue
  if [ "$ver" -ge "$MIN_CLANG" ]; then
    clang_path=$path; clang_version=$ver; break
  fi
  [ -z "$clang_path" ] && { clang_path=$path; clang_version=$ver; }   # remember for the error
done

clang_ok=0
if [ -z "${clang_version:-}" ] || [ "$clang_version" -lt "$MIN_CLANG" ]; then
  if [ -n "${clang_version:-}" ]; then
    warn "found Clang $clang_version at $clang_path, but Blood requires Clang $MIN_CLANG or newer"
  else
    warn "no C compiler found — Blood requires Clang $MIN_CLANG or newer"
  fi
  [ "$check_only" -eq 1 ] || { deps_hint; exit 2; }
else
  say "clang: $clang_version ($clang_path)"
  clang_ok=1
fi

if [ "$check_only" -eq 1 ]; then
  tbin="${HOME:-/root}/.blood/bin/blood"
  if [ -x "$tbin" ]; then say "toolchain: $("$tbin" --version 2>/dev/null || echo present)"; else say "toolchain: not installed yet"; fi
  for t in make strip git curl wget; do
    if command -v "$t" >/dev/null 2>&1; then say "$t: $(command -v "$t")"; else say "$t: missing"; fi
  done
  if [ "$clang_ok" -eq 0 ]; then
    say "verdict: not ready — Clang >= $MIN_CLANG is missing"
    deps_hint
    exit 2
  fi
  say "verdict: ready to build $PROG $pkg_version with clang $clang_version"
  exit 0
fi

# --------------------------------------------------------------- 3. toolchain
download() { # url dest
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --proto '=https' --max-redirs 5 --connect-timeout 30 --max-time 300 -o "$2" "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$2" "$1"
  else
    die "need curl or wget to download the Blood toolchain"
  fi
}

blood_bin="${HOME:-/root}/.blood/bin/blood"
installed_version=
if [ -x "$blood_bin" ]; then
  installed_version=$("$blood_bin" --version 2>/dev/null | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -1)
fi

if [ "$refresh" -eq 0 ] && [ "$installed_version" = "$blood_version" ]; then
  say "toolchain: blood $installed_version already installed"
else
  tmp=$(mktemp "${TMPDIR:-/tmp}/blood-installer.XXXXXX")
  trap 'rm -f "$tmp"' EXIT INT TERM
  say "toolchain: downloading the installer"
  download "$INSTALLER_URL" "$tmp" || die "could not download $INSTALLER_URL"
  [ -s "$tmp" ] || die "the installer download is empty — refusing to run it"
  sh "$tmp" --version "$blood_version"
  rm -f "$tmp"; trap - EXIT INT TERM
  [ -x "$blood_bin" ] || die "the toolchain did not land at $blood_bin"
fi
PATH="$(dirname "$blood_bin"):$PATH"; export PATH

# ------------------------------------------------------------------ 4. build
if ! command -v make >/dev/null 2>&1; then
  warn "make is missing"; deps_hint; exit 2
fi
if ! command -v git >/dev/null 2>&1; then
  warn "git is missing — 'blood pkg fetch' checks the dependencies out with it"
  deps_hint; exit 2
fi
strip_bin=$(command -v strip 2>/dev/null || true)
if [ -z "$strip_bin" ]; then
  warn "strip is missing — building without stripping (install binutils for a smaller binary)"
  strip_bin=true
fi

say "deps: fetching package.lock dependencies"
"$blood_bin" pkg fetch

say "build: $PROG $pkg_version with clang $clang_version"
BLOOD_CC="$clang_path" make BLOOD="$blood_bin" STRIP="$strip_bin" OUT=bin/baria2

# ---------------------------------------------------------------- 5. install
built=bin/baria2
[ -x "$built" ] || die "$built was not produced"
built_version=$("$built" --version 2>/dev/null | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -1)

if [ "$do_install" -eq 0 ]; then
  say "done: $repo_dir/$built ($built_version), not installed (--no-install)"
  exit 0
fi

if [ "$prefix" = /usr/local ] && [ "$(id -u)" -ne 0 ]; then
  die "--system needs root (or pick --prefix DIR you can write to)"
fi

mkdir -p "$prefix/bin"
if command -v install >/dev/null 2>&1; then
  install -m 0755 "$built" "$prefix/bin/$PROG"
else
  cp "$built" "$prefix/bin/$PROG" && chmod 0755 "$prefix/bin/$PROG"
fi

target="$prefix/bin/$PROG"
"$target" --version >/dev/null 2>&1 || die "$target does not run — the build is not usable"

say ""
say "installed: $target ($("$target" --version))"
case ":${PATH}:" in
  *":$prefix/bin:"*) say "PATH: $prefix/bin is already on your PATH" ;;
  *)
    say "PATH: add $prefix/bin so the shell finds $PROG:"
    say "  echo 'export PATH=\"$prefix/bin:\$PATH\"' >> ~/.profile   # bash/sh"
    say "  echo 'set -gx PATH $prefix/bin \$PATH' >> ~/.config/fish/config.fish   # fish"
  ;;
esac
say ""
say "next: $PROG --help"
say "known limits: TLS 1.3 only (no 1.2 fallback) · BitTorrent v1 without webseed/url-list"
