# baria2 - default target: fully optimised, stripped binary.
BLOOD ?= $(HOME)/.blood/bin/blood
ENTRY ?= baria2.main
OUT   ?= bin/baria2
# `make STRIP=true` keeps the symbols (handy when binutils is not installed).
STRIP ?= strip
PREFIX ?= /usr/local
DESTDIR ?=

.PHONY: all build dev check lint lint-strict test docs-check bench bench-upload install uninstall clean

all: build

build:
	$(BLOOD) build $(ENTRY) -o $(OUT) --release
	@if command -v $(STRIP) >/dev/null 2>&1; then $(STRIP) $(OUT); else echo "strip: $(STRIP) not found, keeping symbols"; fi
	@ls -la $(OUT)

# Debug build, for `blood profile` sessions.
dev:
	$(BLOOD) build $(ENTRY) --dev -o bin/baria2-dev

check:
	$(BLOOD) check

# Advisories only: the compiler's lint is not a gate and the tree carries hundreds of them
# today. Print them without failing; `lint-strict` keeps the exit status for a byte-for-byte gate.
lint:
	@-$(BLOOD) lint

lint-strict:
	$(BLOOD) lint

test:
	./tests/run_tests.sh

# The public documents are the front door: fail when a flag, a limitation or the version on
# docs/index.html no longer matches the binary in bin/. Needs a built binary first (`make`).
docs-check:
	python3 tests/check_docs.py --bin $(OUT) --root .

bench:
	./tests/bench.sh

# Upload benchmark. aria2c is absent on purpose: it has no HTTP upload at all.
bench-upload:
	python3 tests/bench_upload.py --size 32 --chunk 4M --conns 1,2,4 --runs 5

# `make install PREFIX=$HOME/.local` needs no root; ./install.sh wraps this.
install: build
	install -d $(DESTDIR)$(PREFIX)/bin
	install -m 0755 $(OUT) $(DESTDIR)$(PREFIX)/bin/baria2

uninstall:
	rm -f $(DESTDIR)$(PREFIX)/bin/baria2

clean:
	rm -rf bin
