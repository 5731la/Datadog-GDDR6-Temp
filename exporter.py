#!/usr/bin/env python3
"""gddr6 VRAM temperature exporter → Datadog DogStatsD.

Runs unprivileged. On each interval it invokes the privileged reader binary
(default: /usr/local/libexec/gddr6-reader), parses its one-line JSON, and pushes
gauges to the local Datadog agent over UDP.

Privilege model (pick one; both are handled automatically):
  * setuid-root reader   — install.sh sets this by default.
  * NOPASSWD sudoers     — run as `sudo -n <reader>`; see contrib/*.sudoers.

The reader is invoked with a short timeout and never trusted to block forever.
Stdlib only; no third-party deps.
"""

import argparse
import json
import os
import socket
import subprocess
import sys
import time

DEFAULT_READER = "/usr/local/libexec/gddr6-reader"
DEFAULT_AGENT_HOST = "127.0.0.1"
DEFAULT_AGENT_PORT = 8125
DEFAULT_INTERVAL = 15
DEFAULT_TAGS = "service:gddr6_temp"

# Cache for GPU UUID lookups (populated once at startup)
_GPU_UUID_CACHE = {}


def _normalize_pci(addr):
    """Normalize a PCI address to 'bus:dev.func' with hex integer components.
    
    Handles both nvidia-smi form ('0000:09:00.0') and reader form ('9:0.0').
    Returns e.g. '9:0.0' or None if unparseable.
    """
    try:
        parts = addr.replace(".", ":").split(":")
        # Drop domain prefix if present (4-part form: 0000:09:00:0)
        if len(parts) == 4:
            parts = parts[1:]
        if len(parts) != 3:
            return None
        bus, dev, func = (int(p, 16) for p in parts)
        return f"{bus:x}:{dev:x}.{func:x}"
    except (ValueError, IndexError):
        return None


def _build_gpu_uuid_map():
    """Query nvidia-smi once to build normalized PCI → GPU UUID mapping.
    
    Returns dict: {"9:0.0": "GPU-abc123...", ...}
    Empty dict if nvidia-smi unavailable or errors (graceful degradation).
    """
    global _GPU_UUID_CACHE
    try:
        proc = subprocess.run(
            ["nvidia-smi", "--query-gpu=index,pci.bus_id,uuid", "--format=csv,noheader,nounits"],
            capture_output=True, text=True, timeout=5
        )
        if proc.returncode != 0:
            return {}
        
        result = {}
        for line in proc.stdout.strip().split("\n"):
            if not line.strip():
                continue
            parts = [p.strip() for p in line.split(",")]
            if len(parts) >= 3:
                key = _normalize_pci(parts[1])
                if key:
                    result[key] = parts[2]
        return result
    except Exception as e:
        print(f"[{_now()}] Warning: could not build GPU UUID map: {e}", file=sys.stderr)
        return {}


def build_socket(host, port):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.connect((host, port))
    return sock


def send_gauge(sock, name, value, tags):
    tag_str = ",".join(tags) if tags else ""
    line = f"{name}:{value}|g" + (f"|#{tag_str}" if tag_str else "")
    sock.sendall(line.encode("utf-8"))


def run_reader(reader_path, use_sudo, timeout):
    """Invoke the privileged reader, return (parsed_json_or_None, error_string)."""
    cmd = [reader_path]
    if use_sudo:
        cmd = ["sudo", "-n"] + cmd
    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        return None, "reader timed out"
    except FileNotFoundError:
        return None, f"reader not found: {reader_path}"

    out = (proc.stdout or "").strip()
    if not out:
        err = (proc.stderr or "").strip() or f"reader exited {proc.returncode} with no output"
        return None, err

    # Reader prints exactly one JSON object on the last non-empty line.
    last_line = out.splitlines()[-1].strip()
    try:
        return json.loads(last_line), None
    except json.JSONDecodeError as e:
        return None, f"unparseable reader output: {e}; got: {last_line!r}"



def _get_gpu_uuid(pci_addr):
    """Look up GPU UUID by PCI address from cached map (normalized lookup)."""
    if not pci_addr:
        return None
    norm = _normalize_pci(pci_addr)
    return _GPU_UUID_CACHE.get(norm) if norm else None

def main():
    ap = argparse.ArgumentParser(description="Export gddr6 VRAM temps to Datadog")
    ap.add_argument("--reader", default=DEFAULT_READER,
                    help=f"path to privileged reader binary (default: {DEFAULT_READER})")
    ap.add_argument("--sudo", action="store_true",
                    help="invoke reader via 'sudo -n' instead of relying on setuid bit")
    ap.add_argument("--agent-host", default=os.environ.get("DD_AGENT_HOST", DEFAULT_AGENT_HOST))
    ap.add_argument("--agent-port", type=int,
                    default=int(os.environ.get("DD_AGENT_PORT", str(DEFAULT_AGENT_PORT))))
    ap.add_argument("--interval", type=int,
                    default=int(os.environ.get("POLL_INTERVAL", str(DEFAULT_INTERVAL))),
                    help="seconds between reads (default: 15)")
    ap.add_argument("--tags", default=os.environ.get("DD_TAGS", DEFAULT_TAGS),
                    help="comma-separated base tags (default: service:gddr6_temp)")
    ap.add_argument("--read-timeout", type=float,
                    default=float(os.environ.get("READ_TIMEOUT", "10")),
                    help="max seconds to wait for the reader (default: 10)")
    args = ap.parse_args()

    base_tags = [t for t in args.tags.split(",") if t]
    sock = build_socket(args.agent_host, args.agent_port)
    
    # Build GPU UUID map once at startup (caches for lifetime of process)
    print(f"[{_now()}] Building GPU UUID map via nvidia-smi...", file=sys.stderr)
    _GPU_UUID_CACHE = _build_gpu_uuid_map()
    if _GPU_UUID_CACHE:
        print(f"[{_now()}] Cached {len(_GPU_UUID_CACHE)} GPU UUID(s)", file=sys.stderr)
    else:
        print(f"[{_now()}] No GPU UUIDs available (metrics will lack gpu_uuid tag)", file=sys.stderr)

    print(f"gddr6 exporter: reader={args.reader} sudo={args.sudo} "
          f"agent={args.agent_host}:{args.agent_port} interval={args.interval}s",
          file=sys.stderr)

    while True:
        payload, err = run_reader(args.reader, args.sudo, args.read_timeout)

        if payload is None or not payload.get("ok"):
            # Emit an error gauge so the absence of temp data is itself alertable.
            msg = err or (payload.get("error") if payload else "unknown error")
            send_gauge(sock, "gddr6.read_error", 1, base_tags + ["reason:" + _safe_tag(msg)])
            print(f"[{_now()}] read failed: {msg}", file=sys.stderr)
        else:
            devices = payload.get("devices", [])
            send_gauge(sock, "gddr6.device_count", len(devices), base_tags)
            any_ok = False
            for dev in devices:
                idx = dev.get("index", 0)
                if "temp_c" not in dev:
                    send_gauge(sock, "gddr6.read_error", 1,
                               base_tags + [f"gpu:{idx}", "reason:read_failed"])
                    continue
                any_ok = True
                tags = base_tags + [f"gpu:{idx}", f"name:{_safe_tag(dev.get('name',''))}"]
                # Add GPU UUID if we have it (from nvidia-smi mapping)
                pci = dev.get("pci", "")
                uuid = _get_gpu_uuid(pci) if pci else None
                if uuid:
                    tags.append(f"gpu_uuid:{_safe_tag(uuid)}")
                send_gauge(sock, "gddr6.vram_temp_celsius", dev["temp_c"], tags)
            if any_ok:
                # Success clears any prior error flag for this scrape.
                send_gauge(sock, "gddr6.read_error", 0, base_tags)

        time.sleep(args.interval)


def _safe_tag(s):
    """DogStatsD tag values: keep alphanumerics, -, _, :, . ; replace the rest."""
    return "".join(c if c.isalnum() or c in "-_.:" else "_" for c in str(s))[:64]


def _now():
    return time.strftime("%Y-%m-%d %H:%M:%S")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(0)