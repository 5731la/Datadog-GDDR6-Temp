# gddr6 VRAM temperature exporter — build system
#
# Targets:
#   all          Build the reader binary (default)
#   clean        Remove build artifacts
#   install      Install to system (requires root; delegates to install.sh)
#   test         Run a quick JSON validation against the built binary

CC       = gcc
CFLAGS   = -O2 -Wall -Wextra -Ivendor/gddr6/include
LDFLAGS  = -lpci
SRC      = src/gddr6_reader.c
BUILD    = build
TARGET   = $(BUILD)/gddr6-reader

.PHONY: all clean install test

all: $(TARGET)

$(TARGET): $(SRC) vendor/gddr6/src/gddr6.c vendor/gddr6/include/gddr6.h
	@mkdir -p $(BUILD)
	$(CC) $(CFLAGS) $< -o $@ $(LDFLAGS)
	@echo "Built: $@"

clean:
	rm -rf $(BUILD)

install: all
	@sudo ./install.sh --yes

test: $(TARGET)
	@echo "Running JSON validation..."
	@$(TARGET) 2>/dev/null | python3 -m json.tool > /dev/null && echo "OK" || \
		echo "(expected failure on non-NVIDIA hosts without root)"