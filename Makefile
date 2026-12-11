PREFIX ?= $(HOME)/.local
BIN = build/micpin
SWIFTC ?= swiftc
SWIFTFLAGS ?= -O -swift-version 5

all: $(BIN)

$(BIN): micpin.swift
	mkdir -p build
	$(SWIFTC) $(SWIFTFLAGS) -o $@ micpin.swift

install: $(BIN)
	install -d $(PREFIX)/bin
	install -m 755 $(BIN) $(PREFIX)/bin/micpin
	$(PREFIX)/bin/micpin install

uninstall:
	-$(PREFIX)/bin/micpin uninstall
	rm -f $(PREFIX)/bin/micpin

clean:
	rm -rf build

.PHONY: all install uninstall clean
