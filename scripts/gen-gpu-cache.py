#!/usr/bin/env python3
"""Generate GPU UUID cache JSON from nvidia-smi output on stdin.

Reads CSV lines (index,pci.bus_id,uuid) and writes normalized PCI→UUID JSON to stdout.
Called by Makefile install target while running as root.
"""
import sys
import json
import re


def normalize_pci(addr):
    """Normalize PCI address to lowercase hex, no leading zeros (matches exporter)."""
    m = re.match(r'(?:[0-9a-fA-F]+:)?([0-9a-fA-F]+):([0-9a-fA-F]+)\.([0-9a-fA-F]+)', addr.strip())
    if not m:
        return None
    b, dv, f = (int(g, 16) for g in m.groups())
    return '%x:%x.%x' % (b, dv, f)


def main():
    result = {}
    for line in sys.stdin:
        parts = [p.strip() for p in line.split(',')]
        if len(parts) >= 3:
            key = normalize_pci(parts[1])
            if key:
                result[key] = parts[2]
    print(json.dumps(result))


if __name__ == '__main__':
    main()