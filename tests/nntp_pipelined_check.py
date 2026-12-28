#!/usr/bin/env python3
"""Verifies a pipelined NZB run that hit a 430: every article the provider had must sit at
its own byte offset (no desync) and the hole must be untouched zeros.

usage: nntp_pipelined_check.py FILE.part EXPECTED.bin INDEX.nzb
"""
import re
import sys

part, expected, nzb = sys.argv[1], sys.argv[2], sys.argv[3]
blob = open(part, "rb").read()
payload = open(expected, "rb").read()
text = open(nzb, encoding="utf-8").read()
segs = [(int(m.group(1)), m.group(2))
        for m in re.finditer(r'<segment bytes="(\d+)" number="[^"]*">([^<]+)</segment>', text)]

offset = 0
cursor = 0
holes = 0
checked = 0
for size, mid in segs:
    region = blob[offset:offset + size]
    if "hole@" in mid:
        holes += 1
        if region.strip(b"\x00"):
            print(f"hole region at {offset} is not zero")
            sys.exit(1)
        cursor += size
    else:
        want = payload[cursor:cursor + size]
        if region != want:
            print(f"article {mid} at offset {offset} differs from the payload slice")
            sys.exit(1)
        checked += 1
        cursor += size
    offset += size
if len(blob) != offset:
    print(f"assembled file is {len(blob)} bytes, the NZB accounts for {offset}")
    sys.exit(1)
if holes == 0 or checked < 2:
    print(f"the NZB did not exercise a hole ({holes}) or had too few articles ({checked})")
    sys.exit(1)
print(f"checked {checked} articles around {holes} hole(s) in {offset} bytes")
