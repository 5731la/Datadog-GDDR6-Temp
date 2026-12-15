# Datadog-GDDR6-Temp

Ingests **GDDR6/GDDR6X VRAM memory temperatures** from NVIDIA GPUs into Datadog, using
[olealgoritme/gddr6](https://github.com/olealgoritme/gddr6) as the sensor.

NVIDIA does not expose memory temperature through `nvidia-smi` / NVML on most consumer
cards, so this tool reads the DRAM sensors directly out of the GPU's PCI BAR0 register
space (the same technique `gddr6` uses). That requires **root access**, which is why the
project ships a privileged helper rather than a plain script.

## How it works

```mermaid
flowchart LR
  subgraph root["root-owned"]
    A[gddr6-reader<br/>setuid root] -->|BAR0 mmap| B[/dev/mem + PCI/]
  end
  C[python exporter] -->|sudo -n| A
  C -->|JSON| D[parse temps]
  D -->|DogStatsD gauge| E[(Datadog agent<br/>udp :8125)]
```

The heavy lifting (privileged register reads) is done by a tiny **setuid-root** helper that
prints one JSON line per invocation. The exporter runs unprivileged and calls it on an
interval. Only two files need root ownership; nothing else in the stack runs as root.

### Why setuid instead of "NOPASSWD for everything"?

A scoped `NOPASSWD` entry covering only the reader binary is the safer default and is what
this repo installs by default. If you prefer to run the whole thing under a single
`NOPASSWD` sudo rule (e.g. you can't enable setuid binaries), see *Alternative: full-NOPASSWD*
below — the code path is identical, only the privilege mechanism changes.

## Files

| Path | Purpose |
|------|---------|
| `src/gddr6_reader.c` | Privileged one-shot reader: detects compatible GPUs, mmaps BAR0, prints JSON. Compiled + installed setuid-root by `install.sh`. |
| `exporter.py` | Unprivileged loop: invokes the reader, parses JSON, pushes DogStatsD gauges. Stdlib-only. |
| `install.sh` | Builds the reader, sets ownership/perms, installs the sudoers snippet + systemd unit. |
| `contrib/gddr6-temp.sudoers` | `NOPASSWD` rule scoped to the reader binary. |
| `contrib/gddr6-temp.service` | systemd unit for the exporter (runs unprivileged). |
| `dashboards/` | Datadog dashboard + draft monitor payloads for VRAM temperature. |

## Prerequisites (on the GPU host)

From the upstream project — these are hard requirements, not optional polish:

- Kernel boot parameter `iomem=relaxed` (add to `GRUB_CMDLINE_LINUX_DEFAULT`, then `update-grub` + reboot).
- Secure Boot disabled (`mokutil --sb` should say `SecureBoot disabled`).
- `libpci-dev` installed (`sudo apt install libpci-dev`).
- A supported NVIDIA GPU (RTX 30/40-series, A-series, L4/L40S, RTX 5090 experimental).

Build tools: `cmake`, `gcc`, `make`.

## Install

```bash
git clone https://github.com/5731la/Datadog-GDDR6-Temp && cd Datadog-GDDR6-Temp
sudo ./install.sh          # builds reader, sets setuid-root, installs sudoers + unit
sudo systemctl enable --now gddr6-temp-exporter
```

`install.sh` will prompt before writing to `/etc/sudoers.d/`, `/etc/systemd/system/`, and
before setting the setuid bit on the reader binary. Pass `--yes` to skip prompts (for
automation), or `--prefix DIR` to install into a staging directory instead.

After install, verify the privileged path works:

```bash
sudo -u datadog-agent sudo -n /usr/local/libexec/gddr6-reader
# expect: {"ok": true, "devices": [{"name": "...", "temp_c": 42}, ...]}
```

If that prints `"ok": false`, check the prerequisites above (usually `iomem=relaxed` or
Secure Boot).

## Metrics emitted

All gauges tagged `service:gddr6_temp`:

| Metric | Meaning |
|--------|---------|
| `gddr6.vram_temp_celsius` | VRAM temperature, per GPU (tagged `gpu=<n>`); hotspot value reported for multi-module Blackwell cards |
| `gddr6.device_count` | number of compatible GPUs detected |
| `gddr6.read_error` | 1 when the last read failed (driver/iomem/permission problem), 0 otherwise |

## Alternative: full-NOPASSWD (no setuid)

If setuid is undesirable on your system, run `install.sh --no-setuid`. This does two
things automatically:

1. Installs a scoped sudoers snippet granting passwordless execution of **only** the
   reader binary to the specified principal (`--user`, default `datadog-agent`).
2. Adds `--sudo` to the systemd ExecStart so the exporter invokes `sudo -n <reader>`
   instead of relying on a setuid bit.

The two privilege paths are mutually exclusive; never mix them. If you choose NOPASSWD,
do NOT also set the setuid bit. Verify with `visudo -c` after any sudoers edit.

## Datadog side

`dashboards/` holds a ready-to-import dashboard (VRAM temp over time, per-GPU breakdown,
error-rate callout) and a draft monitor ("VRAM temperature high" + "no readings"). Import
via the Datadog UI (*Dashboards → Import definition*) or your MCP tooling. Monitors are
created as drafts; publish after data starts flowing.

> [!NOTE]
> Nothing appears until the exporter is running and the agent has ingested at least one
> interval. Keep monitors in draft until then.

## Security notes

- The reader is intentionally minimal: it opens `/dev/mem`, mmaps the GPU BAR0 region,
  reads one register, prints JSON, exits. It does not accept arguments that alter its
  behavior, does not write anywhere, and drops nothing back except stdout.
- The sudoers snippet grants **command-specific** NOPASSWD (only that exact path, only
  for the configured user). Never widen it to `ALL` or a wildcard.
- Run `visudo -c` after any sudoers edit to catch syntax errors before they lock you out.
- If your distro refuses setuid on `/dev/mem` readers or you're in a hardened environment,
  the full-NOPASSWD alternative above is functionally equivalent.

## License & attribution

This repo's own glue code (reader wrapper, exporter, install script, docs) is
**GPL-3.0-or-later** — see `LICENSE`.

**Important:** the vendored `vendor/gddr6/` source is [olealgoritme/gddr6](https://github.com/olealgoritme/gddr6),
which ships **no license file** (all rights reserved by its author). It is included here
solely as a build-time dependency; it is *not* relicensed under GPL. The GPL grant above
applies only to this project's original code. If you redistribute this repo, you are
responsible for clearing the upstream source's terms with its author separately.
