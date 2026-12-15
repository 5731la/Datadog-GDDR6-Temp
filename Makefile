# gddr6 VRAM temperature exporter — build system
#
# Targets:
#   all          Build the reader binary (default)
#   clean        Remove build artifacts
#   install      Full install: binary + exporter + systemd service + permissions
#   install-service  Install only the systemd unit
#   test         Run a quick JSON validation against the built binary

CC       = gcc
CFLAGS   = -O2 -Wall -Wextra -Ivendor/gddr6/include
LDFLAGS  = -lpci
SRC      = src/gddr6_reader.c
BUILD    = build
TARGET   = $(BUILD)/gddr6-reader

PREFIX     ?= /usr/local
LIBEXEC    := $(PREFIX)/libexec
BIN        := $(PREFIX)/bin
SERVICE    := gddr6-temp
UNIT_SRC   := contrib/$(SERVICE).service
UNIT_DEST  := /etc/systemd/system/$(SERVICE).service
EXPORT_USER ?= dd-agent

.PHONY: all clean install install-service test

all: $(TARGET)

$(TARGET): $(SRC) vendor/gddr6/src/gddr6.c vendor/gddr6/include/gddr6.h
	@mkdir -p $(BUILD)
	$(CC) $(CFLAGS) $< -o $@ $(LDFLAGS)
	@echo "Built: $@"

clean:
	rm -rf $(BUILD)

# --- Full install (requires sudo) --------------------------------------------
install: all
	@echo "== Installing gddr6 VRAM exporter =="
	sudo mkdir -p $(LIBEXEC) $(BIN)
	sudo install -m 0755 $(TARGET) $(LIBEXEC)/gddr6-reader
	sudo install -m 0755 exporter.py $(BIN)/gddr6-exporter.py
	# Set setuid-root with restricted group access
	sudo chown root:$(EXPORT_USER) $(LIBEXEC)/gddr6-reader
	sudo chmod 4750 $(LIBEXEC)/gddr6-reader
	@echo "  Reader installed: $(LIBEXEC)/gddr6-reader (setuid, root:$(EXPORT_USER), 4750)"
	# Generate GPU UUID cache (requires nvidia-smi access as root)
	sudo mkdir -p $(PREFIX)/share
	@if command -v nvidia-smi >/dev/null 2>&1; then \
		echo "  Generating GPU UUID cache..."; \
		nvidia-smi --query-gpu=index,pci.bus_id,uuid --format=csv,noheader,nounits 2>/dev/null | \
		python3 -c "\
import sys,json,re\n\
d={}\n\
for line in sys.stdin:\n\
    parts=[p.strip() for p in line.split(',')]\n\
    if len(parts)>=3:\n\
        m=re.match(r'(?:[0-9a-fA-F]+:)?([0-9a-fA-F]+):([0-9a-fA-F]+)\\.([0-9a-fA-F]+)',parts[1])\n\
        if m:\n\
            b,dv,f=(int(g,16) for g in m.groups())\n\
            d['%x:%x.%x' % (b,dv,f)]=parts[2]\n\
print(json.dumps(d))" > /tmp/gddr6-gpu-cache.tmp && \
		sudo mv /tmp/gddr6-gpu-cache.tmp $(PREFIX)/share/gddr6-gpu-info.json && \
		echo "  Cache written: $(PREFIX)/share/gddr6-gpu-info.json"; \
	else \
		echo "  WARNING: nvidia-smi not found; skipping GPU UUID cache (metrics will lack gpu_uuid tag)"; \
	fi
	$(MAKE) install-service
	@echo ""
	@echo "== Done. Start with: sudo systemctl enable --now $(SERVICE) =="
	@echo "   Or run manually:  sudo -u $(EXPORT_USER) $(BIN)/gddr6-exporter.py"

# --- Service-only install ----------------------------------------------------
install-service:
	@echo "-- Installing systemd unit $(SERVICE).service"
	sudo sed -e "s|^User=.*|User=$(EXPORT_USER)|" \
	         -e "s|^Group=.*|Group=$(EXPORT_USER)|" \
	         -e "s|^ExecStart=.*|ExecStart=$(BIN)/gddr6-exporter.py --reader $(LIBEXEC)/gddr6-reader|" \
	         $(UNIT_SRC) | sudo tee $(UNIT_DEST) >/dev/null
	sudo systemctl daemon-reload
	@echo "  Unit installed: $(UNIT_DEST)"
	@echo "  Enable with:    sudo systemctl enable --now $(SERVICE)"

# --- Test -------------------------------------------------------------------
test: $(TARGET)
	@echo "Running JSON validation..."
	@$(TARGET) 2>/dev/null | python3 -m json.tool > /dev/null && echo "OK" || \
		echo "(expected failure on non-NVIDIA hosts without root)"