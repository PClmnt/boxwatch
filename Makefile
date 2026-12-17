TARGET ?= x86_64-unknown-linux-musl
CARGO  ?= $(shell command -v cargo 2>/dev/null || echo $$HOME/.cargo/bin/cargo)
BIN    := daemon/target/$(TARGET)/release/boxwatchd

.PHONY: all static native test clean

all: static

static:
	cd daemon && CC_x86_64_unknown_linux_musl=gcc $(CARGO) build --release --target $(TARGET)
	cp -f $(BIN) daemon/boxwatchd

native:
	cd daemon && $(CARGO) build --release
	cp -f daemon/target/release/boxwatchd daemon/boxwatchd

test: static
	./daemon/boxwatchd oneshot --id local-test --label "Local Test" | python3 -m json.tool | head -n 60

clean:
	cd daemon && $(CARGO) clean
	rm -f daemon/boxwatchd
