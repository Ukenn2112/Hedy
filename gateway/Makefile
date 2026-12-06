# hedy-gateway: host build (macOS/Linux) and tests.
# Cross builds for OpenWrt: scripts/build-openwrt.sh

CC ?= cc
BREW := $(shell command -v brew 2>/dev/null)
ifneq ($(BREW),)
DEPS_PREFIX := $(foreach p,openssl@3 json-c opus,$(shell brew --prefix $(p)))
DEP_CFLAGS := $(foreach p,$(DEPS_PREFIX),-I$(p)/include) $(foreach p,$(DEPS_PREFIX),-I$(p)/include/opus)
DEP_LDFLAGS := $(foreach p,$(DEPS_PREFIX),-L$(p)/lib)
else
DEP_CFLAGS := $(shell pkg-config --cflags openssl json-c opus)
DEP_LDFLAGS := $(shell pkg-config --libs-only-L openssl json-c opus)
endif

CFLAGS ?= -O2 -g
CFLAGS += -std=c11 -D_GNU_SOURCE -D_DARWIN_C_SOURCE -Wall -Wextra -Werror $(DEP_CFLAGS)
LDLIBS += $(DEP_LDFLAGS) -lssl -lcrypto -ljson-c -lopus -lm -lpthread

SRC := $(wildcard src/*.c)
OBJ := $(SRC:src/%.c=build/host/%.o)
BIN := build/host/hedy-gateway

all: $(BIN)

build/host/%.o: src/%.c src/gw.h
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) -c $< -o $@

$(BIN): $(OBJ)
	$(CC) $(CFLAGS) $(OBJ) $(LDFLAGS) $(LDLIBS) -o $@

test: $(BIN)
	$(BIN) selftest --vectors tests/vectors.json

vectors: $(BIN)
	$(BIN) selftest --write-vectors tests/vectors.json

clean:
	rm -rf build

.PHONY: all test vectors clean
