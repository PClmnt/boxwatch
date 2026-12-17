CC      ?= gcc
CFLAGS  ?= -O2 -Wall -Wextra -std=c11 -pipe
LDFLAGS ?= -lssl -lcrypto

BIN := daemon/boxwatchd

.PHONY: all clean test

all: $(BIN)

$(BIN): daemon/boxwatchd.c
	$(CC) $(CFLAGS) -o $@ $< $(LDFLAGS)
	strip --strip-unneeded $@ 2>/dev/null || true

test: $(BIN)
	./$(BIN) oneshot --id local-test --label "Local Test" | python3 -m json.tool | head -n 60

clean:
	rm -f $(BIN)
