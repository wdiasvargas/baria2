#!/bin/sh
# baria2 installer — dependencies, toolchain, build and install in one pass.
#
#   curl -fsSLo /tmp/baria2-install.sh https://raw.githubusercontent.com/wdiasvargas/baria2/main/install.sh
#   sh /tmp/baria2-install.sh            # -> ~/.local/bin/baria2 (or /usr/local/bin when root)
#
#   ./install.sh                         # from a checkout, same thing
#   ./install.sh --system                # /usr/local/bin/baria2 (root)
#   ./install.sh --check                 # report what is missing, change nothing
#
# What it does, in order:
#   0. outside a checkout: downloads the source into ~/.cache/baria2/src and carries on there
#   1. checks the platform and, on Linux x86_64, the x86-64-v3 CPU baseline
#   2. installs what is missing — Clang >= 16, make, binutils, git, curl — through the
#      system package manager (apt/dnf/pacman/zypper/brew), using sudo when not root
#      (--no-deps skips this step and only prints the commands)
#   3. installs the pinned Blood toolchain into $HOME/.blood (skipped if already present)
#   4. runs `blood pkg fetch` (package.lock carries a provenance receipt per dependency)
#   5. builds with `make`, installs the binary into a directory on your PATH, verifies it
#      runs, and adds that directory to your shell rc files when it is not on PATH yet
#
# Explicit flags: --prefix DIR, --blood-version VER, --refresh-toolchain,
#                 --no-install, --force, --no-deps, --no-path, --check, --help.
set -eu

PROG=baria2
BLOOD_PIN=0.0.25
INSTALLER_URL=https://github.com/anomalyco/blood/raw/HEAD/tools/install/install.sh
MIN_CLANG=16
REPO_SLUG=wdiasvargas/baria2
REPO_URL=https://github.com/wdiasvargas/baria2

say()  { printf '%s\n' "$*"; }
warn() { printf 'baria2-install: %s\n' "$*" >&2; }
die()  { warn "$*"; exit 1; }

usage() {
  cat <<'EOF'
usage: ./install.sh [options]

  --prefix DIR         install the binary into DIR/bin        (default: ~/.local, or /usr/local as root)
  --system             shorthand for --prefix /usr/local (needs root)
  --blood-version VER  Blood toolchain version to install     (default: 0.0.25, the pin)
  --refresh-toolchain  reinstall even when that version is already present
  --no-install         build only; do not copy the binary
  --no-deps            do not install missing system packages; only print the commands
  --no-path            do not edit your shell rc files to add ~/.local/bin to PATH
  --force              continue past the x86-64-v3 check (expect SIGILL if it fails)
  --check              report environment and requirements, change nothing
                       (exit 0 = ready to build, 2 = a requirement is missing)
  -h, --help           this text

Exit codes: 0 ok · 1 failure · 2 missing requirement (run again without --no-deps, or install
the printed packages)
EOF
}

# ------------------------------------------------------------- early --help
for arg in "$@"; do
  case $arg in
    -h|--help) usage; exit 0 ;;
  esac
done

# ------------------------------------------------------------ download helper
download() { # url dest
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --proto '=https' --max-redirs 5 --connect-timeout 30 --max-time 300 -o "$2" "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$2" "$1"
  elif command -v python3 >/dev/null 2>&1; then
    python3 - "$1" "$2" <<'PY'
import sys, urllib.request
urllib.request.urlretrieve(sys.argv[1], sys.argv[2])
PY
  else
    die "need curl, wget or python3 to download — install one of them and rerun"
  fi
}

# ------------------------------------------------------- 0. bootstrap the source
# The script can be run from anywhere: from a checkout it uses that tree, from a
# downloaded copy (curl | sh) it fetches the source first and re-executes itself there.
# BARIA2_SRC / BARIA2_REF override the cache directory / the ref fetched (tests only).
if [ ! -f package.blood ]; then
  src_dir=${BARIA2_SRC:-${XDG_CACHE_HOME:-$HOME/.cache}/baria2/src}
  ref=${BARIA2_REF:-main}
  say "source: fetching $REPO_SLUG ($ref) into $src_dir"
  fetched=0
  if command -v git >/dev/null 2>&1; then
    if [ -d "$src_dir/.git" ]; then
      if git -C "$src_dir" fetch -q --depth 1 "$REPO_URL" "$ref" 2>/dev/null; then
        git -C "$src_dir" reset -q --hard FETCH_HEAD; fetched=1
      fi
    elif git clone -q --depth 1 --branch "$ref" "$REPO_URL" "$src_dir" 2>/dev/null; then
      fetched=1
    fi
  fi
  if [ "$fetched" -eq 0 ]; then
    tmp=$(mktemp "${TMPDIR:-/tmp}/baria2-src.XXXXXX") || die "cannot create a temporary file"
    trap 'rm -f "$tmp"' EXIT INT TERM
    download "$REPO_URL/archive/${ref}.tar.gz" "$tmp" || die "could not download the $PROG source from $REPO_URL"
    [ -s "$tmp" ] || die "the source download is empty"
    rm -rf "$src_dir.new"
    mkdir -p "$src_dir.new"
    tar -xzf "$tmp" -C "$src_dir.new" || die "could not unpack the source archive (need tar and gzip)"
    inner=$(find "$src_dir.new" -mindepth 1 -maxdepth 1 -type d | head -1)
    [ -n "$inner" ] || die "the source archive did not contain a directory"
    rm -rf "$src_dir"
    mkdir -p "$(dirname "$src_dir")"
    mv "$inner" "$src_dir"
    rm -rf "$src_dir.new" "$tmp"
    trap - EXIT INT TERM
    fetched=1
  fi
  [ -f "$src_dir/install.sh" ] || die "the source tree at $src_dir has no install.sh"
  say "source: continuing with $src_dir"
  cd "$src_dir"
  exec sh "$src_dir/install.sh" "$@"
fi

# ---------------------------------------------------------------- options
prefix=
blood_version=$BLOOD_PIN
refresh=0
do_install=1
force=0
check_only=0
auto_deps=1
edit_path=1

while [ $# -gt 0 ]; do
  case $1 in
    --prefix)      [ $# -ge 2 ] || die "--prefix needs a value"; prefix=$2; shift 2 ;;
    --prefix=*)    prefix=${1#*=}; shift ;;
    --system)      prefix=/usr/local; shift ;;
    --blood-version) [ $# -ge 2 ] || die "--blood-version needs a value"; blood_version=$2; shift 2 ;;
    --blood-version=*) blood_version=${1#*=}; shift ;;
    --refresh-toolchain) refresh=1; shift ;;
    --no-install)  do_install=0; shift ;;
    --no-deps)     auto_deps=0; shift ;;
    --no-path)     edit_path=0; shift ;;
    --force)       force=1; shift ;;
    --check)       check_only=1; shift ;;
    -h|--help)     usage; exit 0 ;;
    *) die "unknown option '$1' (try --help)" ;;
  esac
done

if [ -z "$prefix" ]; then
  if [ "$(id -u)" -eq 0 ]; then
    prefix=/usr/local
    say "running as root: installing into /usr/local/bin (use --prefix DIR to change)"
  else
    prefix="${HOME:-/root}/.local"
  fi
fi
case $prefix in
  /*) ;;
  *) prefix="$(pwd)/$prefix" ;;
esac

CDPATH=
repo_dir=$(cd -- "$(dirname -- "$0")" && pwd)
cd "$repo_dir"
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

# ------------------------------------------------- 2. compiler and build tools
clang_major() { # path -> major version on stdout, nothing on failure
  v=$("$1" --version 2>/dev/null | head -1) || return 1
  n=$(printf '%s' "$v" | sed -n 's/.*version[[:space:]]\{1,\}\([0-9][0-9]*\).*/\1/p')
  [ -n "$n" ] && printf '%s' "$n"
}

clang_path=
clang_version=
find_clang() { # sets clang_path/clang_version; succeeds when >= MIN_CLANG
  clang_path=
  clang_version=
  for cand in ${BLOOD_CC:-} ${CC:-} clang clang-20 clang-19 clang-18 clang-17 clang-16 clang-15 clang-14; do
    [ -n "$cand" ] || continue
    path=$(command -v "$cand" 2>/dev/null) || continue
    [ -x "$path" ] || continue
    ver=$(clang_major "$path") || continue
    [ -n "$ver" ] || continue
    if [ "$ver" -ge "$MIN_CLANG" ]; then
      clang_path=$path; clang_version=$ver; return 0
    fi
    [ -z "$clang_path" ] && { clang_path=$path; clang_version=$ver; }
  done
  [ -n "${clang_version:-}" ] && [ "$clang_version" -ge "$MIN_CLANG" ]
}
find_clang || true

# package manager that can install the rest
pkgmgr=unknown
if [ "$plat" = macos-arm64 ]; then
  command -v brew >/dev/null 2>&1 && pkgmgr=brew
elif command -v apt-get >/dev/null 2>&1; then pkgmgr=apt-get
elif command -v dnf >/dev/null 2>&1; then pkgmgr=dnf
elif command -v yum >/dev/null 2>&1; then pkgmgr=yum
elif command -v pacman >/dev/null 2>&1; then pkgmgr=pacman
elif command -v zypper >/dev/null 2>&1; then pkgmgr=zypper
elif command -v apk >/dev/null 2>&1; then pkgmgr=apk
fi

as_root() { # run a command as root when possible; 127 when we cannot
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1; then
    if sudo -n true 2>/dev/null; then
      sudo "$@"
    elif [ -t 0 ]; then
      say "needs root for: $*"
      sudo "$@"
    else
      return 127
    fi
  else
    return 127
  fi
}

apt_candidate() { # $1 = package -> the candidate version, empty when the archive has none
  v=$(apt-cache policy "$1" 2>/dev/null | sed -n 's/^ *Candidate: *//p' | head -1)
  case $v in ""|"(none)") return 0 ;; esac
  printf '%s' "$v"
}

apt_major() { # "1:14.0-55~exp2" -> 14
  printf '%s' "$1" | sed 's/^[0-9][0-9]*://' | sed -n 's/^\([0-9][0-9]*\).*/\1/p'
}

apt_clang_pkgs() {
  # prints the apt package list that installs a clang >= MIN_CLANG from the current lists,
  # or nothing when this archive has none (Ubuntu 20.04 ships 10, 22.04 ships 14).
  for c in 16 17 18 19 20 21; do
    v=$(apt_candidate "clang-$c")
    m=$(apt_major "$v")
    if [ -n "$m" ] && [ "$m" -ge "$MIN_CLANG" ]; then
      printf 'clang-%s lld-%s' "$c" "$c"
      return 0
    fi
  done
  v=$(apt_candidate clang)
  m=$(apt_major "$v")
  if [ -n "$m" ] && [ "$m" -ge "$MIN_CLANG" ]; then
    printf 'clang lld'
    return 0
  fi
  return 1
}

# apt.llvm.org publishes versioned clang/lld packages for the LTS codenames whose own
# archive never got clang >= 16. Adds the repo for the newest suite this codename has
# (18 when present, else 17, else 16); 0 when a sources.list entry was written.
llvm_repo_add() {
  codename=$(sed -n 's/^VERSION_CODENAME=//p' /etc/os-release 2>/dev/null | tr -d '"')
  [ -n "$codename" ] || return 1
  suite=
  for v in 18 17 16; do
    probe=$(mktemp "${TMPDIR:-/tmp}/baria2-llvm.XXXXXX") || return 1
    if download "https://apt.llvm.org/$codename/dists/llvm-toolchain-$codename-$v/Release" "$probe" 2>/dev/null \
       && [ -s "$probe" ]; then
      suite="llvm-toolchain-$codename-$v"
      rm -f "$probe"
      break
    fi
    rm -f "$probe"
  done
  [ -n "$suite" ] || return 1
  key=$(mktemp "${TMPDIR:-/tmp}/baria2-llvm-key.XXXXXX") || return 1
  if ! download "https://apt.llvm.org/llvm-snapshot.gpg.key" "$key" || [ ! -s "$key" ]; then
    rm -f "$key"
    return 1
  fi
  if ! as_root install -m 0644 "$key" /etc/apt/trusted.gpg.d/llvm-snapshot.asc; then
    rm -f "$key"
    return 1
  fi
  rm -f "$key"
  line="deb https://apt.llvm.org/$codename/ $suite main"
  tmp="${TMPDIR:-/tmp}/baria2-llvm.list"
  printf '%s\n' "$line" > "$tmp" || return 1
  if ! as_root install -m 0644 "$tmp" /etc/apt/sources.list.d/llvm-snapshot.list; then
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp"
  say "deps: added apt.llvm.org ($line) — $codename has no clang >= $MIN_CLANG"
  return 0
}

# `blood pkg fetch` runs `git config --show-scope` (git 2.26+); Ubuntu 20.04 ships 2.25.
git_needs_ppa() { # 0 when the git on PATH is older than 2.26
  gv=$(git --version 2>/dev/null | sed -n 's/.* \([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2/p')
  [ -n "$gv" ] || return 1
  major=${gv% *}
  minor=${gv#* }
  [ "$major" -lt 2 ] && return 0
  [ "$major" -eq 2 ] && [ "$minor" -lt 26 ]
}

git_ppa_add() { # ppa:git-core/ppa for this Ubuntu codename; 0 when a sources.list entry was written
  id=$(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | tr -d '"')
  [ "$id" = ubuntu ] || return 1
  codename=$(sed -n 's/^UBUNTU_CODENAME=//p' /etc/os-release 2>/dev/null | tr -d '"')
  if [ -z "$codename" ]; then
    codename=$(sed -n 's/^VERSION_CODENAME=//p' /etc/os-release 2>/dev/null | tr -d '"')
  fi
  [ -n "$codename" ] || return 1
  probe=$(mktemp "${TMPDIR:-/tmp}/baria2-ppa.XXXXXX") || return 1
  if ! download "https://ppa.launchpadcontent.net/git-core/ppa/ubuntu/dists/$codename/Release" "$probe" 2>/dev/null \
     || [ ! -s "$probe" ]; then
    rm -f "$probe"
    return 1
  fi
  rm -f "$probe"
  api=$(mktemp "${TMPDIR:-/tmp}/baria2-ppa-api.XXXXXX") || return 1
  fp=F911AB184317630C59970973E363C90F8F1B6217  # "Git stable releases" PPA key
  if download "https://api.launchpad.net/1.0/~git-core/+archive/ubuntu/ppa" "$api" 2>/dev/null; then
    got=$(tr -d ' \n' < "$api" | sed -n 's/.*"signing_key_fingerprint":"\([0-9A-Fa-f]*\)".*/\1/p')
    [ -n "$got" ] && fp=$got
  fi
  rm -f "$api"
  key=$(mktemp "${TMPDIR:-/tmp}/baria2-ppa-key.XXXXXX") || return 1
  if ! download "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x$fp" "$key" || [ ! -s "$key" ]; then
    rm -f "$key"
    return 1
  fi
  if ! as_root install -m 0644 "$key" /etc/apt/trusted.gpg.d/git-core-ppa.asc; then
    rm -f "$key"
    return 1
  fi
  rm -f "$key"
  line="deb https://ppa.launchpadcontent.net/git-core/ppa/ubuntu $codename main"
  tmp="${TMPDIR:-/tmp}/baria2-ppa.list"
  printf '%s\n' "$line" > "$tmp" || return 1
  if ! as_root install -m 0644 "$tmp" /etc/apt/sources.list.d/git-core-ppa.list; then
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp"
  say "deps: added ppa:git-core/ppa ($line) — git $(git --version 2>/dev/null | sed 's/^git version //') is older than 2.26"
  return 0
}

deps_cmd() { # prints the exact package-install command for this system
  case $pkgmgr in
    apt-get)
      say "  sudo apt-get update"
      if pkgs=$(apt_clang_pkgs); then
        say "  sudo apt-get install -y $pkgs make binutils git curl ca-certificates"
      else
        say "  # this archive has no clang >= $MIN_CLANG (Ubuntu 20.04/22.04): add apt.llvm.org"
        say "  curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key | sudo tee /etc/apt/trusted.gpg.d/llvm-snapshot.asc >/dev/null"
        say "  . /etc/os-release; echo \"deb https://apt.llvm.org/\$VERSION_CODENAME/ llvm-toolchain-\$VERSION_CODENAME-18 main\" | sudo tee /etc/apt/sources.list.d/llvm-snapshot.list"
        say "  sudo apt-get update"
        say "  sudo apt-get install -y clang-18 lld-18 make binutils git curl ca-certificates"
      fi
      if git_needs_ppa || ! command -v git >/dev/null 2>&1; then
        say "  # git < 2.26 cannot run 'git config --show-scope' (blood pkg fetch): add ppa:git-core/ppa"
        say "  sudo add-apt-repository -y ppa:git-core/ppa && sudo apt-get update && sudo apt-get install -y git"
      fi
      ;;
    dnf)     say "  sudo dnf install -y clang lld make binutils git curl ca-certificates" ;;
    yum)     say "  sudo yum install -y clang lld make binutils git curl ca-certificates" ;;
    pacman)  say "  sudo pacman -S --needed --noconfirm clang lld make binutils git curl ca-certificates" ;;
    zypper)  say "  sudo zypper install -y clang lld make binutils git curl ca-certificates" ;;
    apk)     say "  sudo apk add clang lld make binutils git curl ca-certificates" ;;
    brew)    say "  brew install llvm git make   # then: export BLOOD_CC=\"\$(brew --prefix llvm)/bin/clang\"" ;;
    *)       say "  install clang >= $MIN_CLANG, lld, make, binutils (strip), git and curl (or wget)" ;;
  esac
}

install_deps() { # 0 = installed, 127 = needs root and cannot get it, other = package manager failed
  case $pkgmgr in
    apt-get)
      as_root env DEBIAN_FRONTEND=noninteractive apt-get update -qq || return $?
      pkgs=$(apt_clang_pkgs) || pkgs=
      if [ -z "$pkgs" ]; then
        llvm_repo_add || return 1
        as_root env DEBIAN_FRONTEND=noninteractive apt-get update -qq || return $?
        pkgs=$(apt_clang_pkgs) || pkgs=
        if [ -z "$pkgs" ]; then
          warn "no clang >= $MIN_CLANG available from the archive or apt.llvm.org"
          return 1
        fi
      fi
      # shellcheck disable=SC2086
      as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $pkgs make binutils git curl ca-certificates || return $?
      ;;
    dnf)     as_root dnf install -y clang lld make binutils git curl ca-certificates || return $? ;;
    yum)     as_root yum install -y clang lld make binutils git curl ca-certificates || return $? ;;
    pacman)  as_root pacman -S --needed --noconfirm clang lld make binutils git curl ca-certificates || return $? ;;
    zypper)  as_root zypper -n install clang lld make binutils git curl ca-certificates || return $? ;;
    apk)     as_root apk add clang lld make binutils git curl ca-certificates || return $? ;;
    brew)    as_root brew install llvm git make || return $? ;;
    *)       return 127 ;;
  esac
}

need_deps=0
need_tools=
if [ -z "${clang_path:-}" ] || [ "${clang_version:-0}" -lt "$MIN_CLANG" ]; then
  need_deps=1; need_tools=" clang >= $MIN_CLANG"
fi
for t in make git; do
  if ! command -v "$t" >/dev/null 2>&1; then need_deps=1; need_tools="$need_tools $t"; fi
done
if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then
  need_deps=1; need_tools="$need_tools curl"
fi

if [ "$check_only" -eq 1 ]; then
  say "clang: ${clang_version:-none} (${clang_path:-not found}) — need >= $MIN_CLANG"
  tbin="${HOME:-/root}/.blood/bin/blood"
  if [ -x "$tbin" ]; then say "toolchain: $("$tbin" --version 2>/dev/null || echo present)"; else say "toolchain: not installed yet ($blood_version will be installed into $tbin)"; fi
  for t in make strip git curl wget python3 tar; do
    if command -v "$t" >/dev/null 2>&1; then say "$t: $(command -v "$t")"; else say "$t: missing"; fi
  done
  say "package manager: $pkgmgr"
  if [ "$need_deps" -eq 1 ]; then
    say "verdict: not ready — missing:$need_tools"
    say ""
    say "run ./install.sh (without flags) and it installs whatever is missing automatically;"
    say "or run these commands yourself:"
    deps_cmd
    exit 2
  fi
  say "verdict: ready to build $PROG $pkg_version with clang $clang_version"
  exit 0
fi

if [ "$need_deps" -eq 1 ]; then
  if [ "$auto_deps" -eq 0 ]; then
    warn "missing:$need_tools (--no-deps: not installing anything)"
    deps_cmd
    exit 2
  fi
  if [ "$pkgmgr" = unknown ]; then
    warn "missing:$need_tools — no supported package manager found (apt-get/dnf/pacman/zypper/brew)"
    deps_cmd
    exit 2
  fi
  say "deps: missing$need_tools — installing with $pkgmgr"
  if install_deps; then
    say "deps: installed"
  else
    rc=$?
    if [ "$rc" -eq 127 ]; then
      warn "installing packages needs root (no sudo available without a password)"
      say "run these commands, then rerun the installer:"
      deps_cmd
      exit 2
    fi
    die "the package manager failed (exit $rc); install the packages below by hand and rerun: $(deps_cmd | tr '\n' ' ')"
  fi
  find_clang || true
  if [ "$plat" = macos-arm64 ] && [ "$pkgmgr" = brew ]; then
    llvm_prefix=$(brew --prefix llvm 2>/dev/null || true)
    if [ -n "$llvm_prefix" ] && [ -x "$llvm_prefix/bin/clang" ]; then
      clang_path=$llvm_prefix/bin/clang
      clang_version=$(clang_major "$clang_path") || clang_version=0
    fi
  fi
  if [ -z "${clang_path:-}" ] || [ "${clang_version:-0}" -lt "$MIN_CLANG" ]; then
    warn "clang is still older than $MIN_CLANG after installing (${clang_path:-none} ${clang_version:-?})"
    deps_cmd
    exit 2
  fi
fi

# git >= 2.26: `blood pkg fetch` runs `git config --show-scope`, which older git rejects
# (Ubuntu 20.04 ships 2.25). Checked here, after the packages above, so a rerun fixes it too.
if [ "$pkgmgr" = apt-get ] && git_needs_ppa; then
  if [ "$auto_deps" -eq 0 ]; then
    warn "git $(git --version 2>/dev/null | sed 's/^git version //') is older than 2.26 — 'blood pkg fetch' needs 'git config --show-scope'"
    deps_cmd
    exit 2
  fi
  say "deps: git is older than 2.26 — adding ppa:git-core/ppa"
  git_ppa_add || die "could not add ppa:git-core/ppa (needed for git >= 2.26)"
  as_root env DEBIAN_FRONTEND=noninteractive apt-get update -qq || die "apt-get update failed"
  as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends git || die "could not install git from ppa:git-core/ppa"
  say "deps: git $(git --version 2>/dev/null | sed 's/^git version //')"
fi

say "clang: $clang_version ($clang_path)"
BLOOD_CC=$clang_path; export BLOOD_CC

strip_bin=$(command -v strip 2>/dev/null || true)
if [ -z "$strip_bin" ]; then
  warn "strip is missing — building without stripping (install binutils for a smaller binary)"
  strip_bin=true
fi

# --------------------------------------------------------------- 3. toolchain
blood_bin="${HOME:-/root}/.blood/bin/blood"
installed_version=
if [ -x "$blood_bin" ]; then
  installed_version=$("$blood_bin" --version 2>/dev/null | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -1)
fi

if [ "$refresh" -eq 0 ] && [ "$installed_version" = "$blood_version" ]; then
  say "toolchain: blood $installed_version already installed"
else
  if [ -n "$installed_version" ] && [ "$installed_version" != "$blood_version" ]; then
    say "toolchain: found blood $installed_version, installing the pinned $blood_version"
  fi
  tmp=$(mktemp "${TMPDIR:-/tmp}/blood-installer.XXXXXX") || die "cannot create a temporary file"
  trap 'rm -f "$tmp"' EXIT INT TERM
  say "toolchain: downloading the installer"
  download "$INSTALLER_URL" "$tmp" || die "could not download $INSTALLER_URL"
  [ -s "$tmp" ] || die "the installer download is empty — refusing to run it"
  sh "$tmp" --version "$blood_version" || die "the Blood toolchain installer failed (version $blood_version)"
  rm -f "$tmp"; trap - EXIT INT TERM
  [ -x "$blood_bin" ] || die "the toolchain did not land at $blood_bin"
fi
PATH="$(dirname "$blood_bin"):$PATH"; export PATH

# ------------------------------------------------------------------ 4. build
if ! command -v git >/dev/null 2>&1; then
  warn "git is missing — 'blood pkg fetch' checks the dependencies out with it"
  deps_cmd; exit 2
fi

say "deps: fetching package.lock dependencies"
"$blood_bin" pkg fetch || die "blood pkg fetch failed (needs git and network access)"

say "build: $PROG $pkg_version with clang $clang_version"
BLOOD_CC=$clang_path make BLOOD="$blood_bin" STRIP="$strip_bin" OUT=bin/baria2 || die "make failed"

# ---------------------------------------------------------------- 5. install
built=bin/baria2
[ -x "$built" ] || die "$built was not produced"
built_version=$("$built" --version 2>/dev/null | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -1)

if [ "$do_install" -eq 0 ]; then
  say "done: $repo_dir/$built ($built_version), not installed (--no-install)"
  exit 0
fi

if [ "$prefix" = /usr/local ] && [ "$(id -u)" -ne 0 ]; then
  die "--system needs root: run 'sudo ./install.sh --system' (or pick --prefix DIR you can write to)"
fi

mkdir -p "$prefix/bin"
if command -v install >/dev/null 2>&1; then
  install -m 0755 "$built" "$prefix/bin/$PROG"
else
  cp "$built" "$prefix/bin/$PROG" && chmod 0755 "$prefix/bin/$PROG"
fi

target="$prefix/bin/$PROG"
"$target" --version >/dev/null 2>&1 || die "$target does not run — the build is not usable"

# -------------------------------------------------------------- 6. PATH setup
touched=
add_path() { # append a guarded export to one rc file, idempotently
  rc=$1
  [ -f "$rc" ] || : >> "$rc" 2>/dev/null || return 0
  if grep -q '# >>> baria2 >>>' "$rc" 2>/dev/null; then return 0; fi
  {
    printf '\n# >>> baria2 >>>\n'
    # shellcheck disable=SC2016  # the $PATH must stay literal in the rc file
    printf 'case ":$PATH:" in *":%s:"*) ;; *) export PATH="%s:$PATH" ;; esac\n' "$prefix/bin" "$prefix/bin"
    printf '# <<< baria2 <<<\n'
  } >> "$rc" 2>/dev/null || return 0
  touched="$touched $rc"
}

say ""
say "installed: $target ($("$target" --version))"
case ":${PATH}:" in
  *":$prefix/bin:"*) say "PATH: $prefix/bin is already on your PATH" ;;
  *)
    if [ "$edit_path" -eq 1 ] && [ "$prefix" = "${HOME:-/root}/.local" ]; then
      add_path "$HOME/.profile"
      # $SHELL is unset in non-interactive runs (docker exec, cron): fall back to the
      # login shell in /etc/passwd so the interactive rc file is the right one anyway.
      shell=${SHELL:-}
      if [ -z "$shell" ] && command -v getent >/dev/null 2>&1; then
        shell=$(getent passwd "$(id -un 2>/dev/null)" 2>/dev/null | cut -d: -f7)
      fi
      case "$shell" in
        *zsh)  add_path "$HOME/.zshrc" ;;
        *bash) add_path "$HOME/.bashrc" ;;
      esac
      if [ -n "$touched" ]; then
        first_rc=${touched# }
        first_rc=${first_rc%% *}
        say "PATH: added $prefix/bin to:$touched"
        say "      open a new terminal, or run: . $first_rc"
      else
        say "PATH: add $prefix/bin to your PATH:"
        say "  export PATH=\"$prefix/bin:\$PATH\""
      fi
    else
      say "PATH: add $prefix/bin so the shell finds $PROG:"
      say "  export PATH=\"$prefix/bin:\$PATH\""
    fi
  ;;
esac
say ""
say "next: $PROG --help"
say "known limits: TLS 1.3 only (no 1.2 fallback) · BitTorrent v1 without webseed/url-list"
