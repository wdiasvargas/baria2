#!/usr/bin/env python3
"""Audit the public documents against the binary that actually ships.

The documents are the product's front door, and they drift silently: a flag renamed in
`cli.blood` keeps its row in the README, a limitation the code no longer has keeps its bullet,
and the site keeps advertising an older version. This script makes those drifts fail a test.

Checks:
  1. every flag in the README flag table exists in `baria2 --help`;
  2. every flag `--help` prints is documented somewhere in the README;
  3. the README and the site carry no claim that a shipped feature is missing;
  4. the version on the site matches the binary's `--version`;
  5. every backlog item the README Roadmap names exists and is not DONE.

Usage: python3 tests/check_docs.py [--bin ./bin/baria2] [--root .]
Exit code 0 when everything holds, 1 with one line per failure.
"""
import argparse
import os
import re
import subprocess
import sys

# Flags the documents name on purpose that are not baria2 flags: curl invocations and the
# sentence that says aria2's `--upload-file` is not upload. They are spelled out rather than
# pattern-ignored so a new one has to be argued for.
NOT_OURS = {
    "--socks5-hostname": "curl comparison on the tor line",
    "--upload-file": "aria2c's flag, named to say it does not upload over HTTP",
    "--flag": "placeholder in the syntax note",
}

FATAL_CLAIMS = [
    "no webseed",
    "no `ut_pex`",
    "no endgame",
    "no rarest-first",
    "no json-rpc",
]

FLAG = re.compile(r"--[a-z0-9][a-z0-9-]+")


def read(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def help_flags(binary):
    out = subprocess.run([binary, "--help"], capture_output=True, text=True)
    if out.returncode != 0:
        sys.exit("check_docs: %s --help failed: %s" % (binary, out.stderr.strip()))
    return set(FLAG.findall(out.stdout))


def version(binary):
    out = subprocess.run([binary, "--version"], capture_output=True, text=True)
    m = re.search(r"(\d+\.\d+\.\d+)", out.stdout)
    if not m:
        sys.exit("check_docs: cannot read a version from %s --version" % binary)
    return m.group(1)


def readme_table_flags(text):
    flags = set()
    for line in text.splitlines():
        if line.startswith("| `"):
            flags |= set(FLAG.findall(line.split("|")[1]))
    return flags


def roadmap_ids(text):
    m = re.search(r"^## Roadmap\n(.*?)(?=^## )", text, re.S | re.M)
    if not m:
        return set()
    return set(re.findall(r"B-\d+", m.group(1)))


def backlog_statuses(text):
    status = {}
    for line in text.splitlines():
        m = re.match(r"### (B-\d+) .*— (DONE|OPEN|PARTIAL|BLOCKED)", line)
        if m:
            status[m.group(1)] = m.group(2)
    return status


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="./bin/baria2")
    ap.add_argument("--root", default=".")
    args = ap.parse_args()
    root = args.root
    fails = []

    known = help_flags(args.bin)
    readme = read(os.path.join(root, "README.md"))
    # The installer prints the "known limits" line itself, so it is audited like the rest.
    installer = read(os.path.join(root, "install.sh"))
    # The page styles itself with CSS custom properties that look exactly like long flags, so
    # only the markup that reaches a reader is audited.
    site = read(os.path.join(root, "docs/index.html"))
    site = re.sub(r"<style.*?</style>", "", site, flags=re.S)
    site = re.sub(r'style="[^"]*"', "", site)
    backlog = read(os.path.join(root, "docs/backlog.md"))

    # 1. README table -> --help
    for flag in sorted(readme_table_flags(readme) - known):
        if flag in NOT_OURS:
            continue
        fails.append("README documents %s, which --help does not know" % flag)

    # 2. --help -> README
    for flag in sorted(known - set(FLAG.findall(readme))):
        fails.append("--help prints %s, which the README never mentions" % flag)

    # 3. claims that a shipped feature is missing (case-insensitive: the prose capitalises)
    for claim in FATAL_CLAIMS:
        if claim in readme.lower():
            fails.append("README still claims: %s" % claim)
        if claim in site.lower():
            fails.append("docs/index.html still claims: %s" % claim)
        if claim in installer.lower():
            fails.append("install.sh still claims: %s" % claim)

    # 4. site version == binary version
    want = version(args.bin)
    if want not in site:
        fails.append("docs/index.html does not carry the binary's version (%s)" % want)

    # 5. Roadmap ids exist and are open
    statuses = backlog_statuses(backlog)
    for item in sorted(roadmap_ids(readme)):
        if item not in statuses:
            fails.append("README Roadmap names %s, which docs/backlog.md does not define" % item)
        elif statuses[item] == "DONE":
            fails.append("README Roadmap names %s, already DONE in the backlog" % item)

    # Site flags: anything in the page that looks like our flag must exist (allowing the
    # comparisons spelled out in NOT_OURS).
    for flag in sorted(set(FLAG.findall(site)) - known):
        if flag in NOT_OURS:
            continue
        fails.append("docs/index.html names %s, which --help does not know" % flag)

    if fails:
        for line in fails:
            print("check_docs: " + line)
        return 1
    print("check_docs: README, docs/index.html and docs/backlog.md agree with %s" % want)
    return 0


if __name__ == "__main__":
    sys.exit(main())
