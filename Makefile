# baria2 - default target: fully optimised, stripped binary.
BLOOD ?= $(HOME)/.blood/bin/blood
ENTRY ?= baria2.main
OUT   ?= bin/baria2

.PHONY: all build dev check lint test bench clean

all: build

build:
	$(BLOOD) build $(ENTRY) -o $(OUT) --release
	strip $(OUT)
	@ls -la $(OUT)

# Debug build, for `blood profile` sessions.
dev:
	$(BLOOD) build $(ENTRY) --dev -o bin/baria2-dev

check:
	$(BLOOD) check

lint:
	$(BLOOD) lint

test:
	./tests/run_tests.sh

bench:
	./tests/bench.sh

clean:
	rm -rf bin
