# Contributing

## Before you start

Blood is pre-alpha: the language and its stdlib change between releases, and the toolchain is
pinned here to **0.0.25**. Read `AGENTS.md` and, if you are new to the language,
`blood guide` / `blood guide std`.

## Workflow

```sh
make check     # type/effect checking
make lint      # advisories, informational (make lint-strict gates on them)
make           # release build + strip
make test      # black-box suite, must end with "failed: 0"
```

`blood lint` reports advisories across the tree (mostly needless copies, plus a few silent catches
and unused grants). `make lint` prints them and succeeds; `make lint-strict` is the same run with
the exit status left intact, so a cleanup can land in its own change without making `make lint` a
broken target in the meantime.

A change is ready when:

1. `blood check` is clean.
2. `make test` passes with the same count as before plus your new cases.
3. New behaviour has a test that asserts bytes or an exit code — not log text.
4. `CHANGELOG.md` has an entry under an unreleased heading.

## Style

- One responsibility per module; keep `src/` flat and the module name honest.
- Prefer offsets and positioned writes over buffering whole files.
- Every `try` must say what it does when the failure happens; silent `catch` blocks are how
  bugs hide.
- Error text is user-facing: say what failed and where, in one line.

## Commit messages

Conventional-ish, imperative, scoped by module when it helps:

```
torrent: verify pieces from disk before claiming them online
dht: correlate replies by transaction id
docs: describe the seeding path
```

## Reporting bugs

Include the version (`baria2 --version`), the exact command, the URL or `.torrent` shape
(size and piece length, not the payload), and the exit code. For BitTorrent issues say whether
the peer was inbound or outbound.
