// gddr6_reader.c — privileged one-shot VRAM temperature reader.
//
// Built against the vendored olealgoritme/gddr6 library (see vendor/gddr6/).
// The upstream core exposes reusable lifecycle functions (init / detect / memory-map
// over PCI BAR0) plus one hard-coded infinite printf loop for display. We import the
// core by including gddr6.c into ONE translation unit — making the file-local static
// decode helpers (decode_temp, gddr7_read_modules) reachable — then call the exported
// lifecycle functions and perform a single non-interactive read per invocation,
// printing one JSON object to stdout. No subprocess, no TUI parsing.
//
// Must run as root (opens /dev/mem, mmaps GPU BAR0). install.sh sets this binary
// setuid-root OR you grant passwordless sudo for it; either way the exporter below
// invokes it unprivileged.
//
// Output (single line JSON):
//   {"ok":true,"device_count":1,"devices":[{"index":0,"name":"RTX 4090","arch":"AD102",
//    "vram":"GDDR6X","pci":"01:00.0","temp_c":42,"hotspot_c":42,"modules":[42]}]}
//   On failure: {"ok":false,"error":"..."}  (exit 1)

#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <errno.h>
#include <fcntl.h>

// Pull in the vendored implementation (exposes ctx + the static decode helpers).
// Resolve relative to this file's dir (src/); install.sh also passes -I for robustness.
#include "../vendor/gddr6/src/gddr6.c"

// Print a JSON-escaped string value.
static void json_str(FILE *f, const char *s) {
    fputc('"', f);
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        switch (*p) {
        case '"':  fputs("\\\"", f); break;
        case '\\': fputs("\\\\", f); break;
        case '\n': fputs("\\n", f);  break;
        default:   fputc(*p, f);
        }
    }
    fputc('"', f);
}

// Read one device's VRAM temperature using the same register math as upstream's
// monitor loop, but once. Returns 0 on success; fills modules[] with per-module
// readings (count in module_count); *out_temp is the hotspot for multi-module cards.
static int read_device_temp(struct device *dev, int *out_temp,
                            int *modules, int max_modules, int *module_count) {
    if (dev->mapped_addr == NULL || dev->mapped_addr == MAP_FAILED) return -1;
    *module_count = 0;

    if (dev->decode == DECODE_GDDR_MRCODE) {
        // Blackwell GDDR7: per-module DQR sensors; report hotspot by default.
        int temps[DQR_MAX_MODULES];
        int hottest = 0;
        int n = gddr7_read_modules(dev->bar0, temps, &hottest);
        if (n == 0) return -1;
        for (int i = 0; i < n && i < max_modules; i++) modules[i] = temps[i];
        *module_count = n;
        *out_temp = hottest;
        return 0;
    }

    // Ada/Ampere: single pre-mapped VRAM register.
    uint8_t *virt = (uint8_t *)dev->mapped_addr +
                    (dev->phys_addr - dev->base_offset);
    uint32_t raw = *(volatile uint32_t *)virt;
    *out_temp = decode_temp(dev->decode, raw);
    modules[0] = *out_temp;
    *module_count = 1;
    return 0;
}

int main(void) {
    // Suppress the human-readable "Device: ..." lines gddr6_memory_map() prints, so
    // stdout carries only our JSON. Restore afterwards.
    int devnull = open("/dev/null", O_WRONLY);
    int saved = dup(STDOUT_FILENO);
    if (devnull != -1 && saved != -1) {
        dup2(devnull, STDOUT_FILENO);
        close(devnull);
    }

    gddr6_init();                       // opens /dev/mem (needs root)
    int num = gddr6_detect_compatible_gpus();

    if (saved != -1) {                  // restore stdout before any error reporting
        dup2(saved, STDOUT_FILENO);
        close(saved);
    }

    if (num <= 0) {
        printf("{\"ok\":false,\"error\":\"no compatible GPU detected "
               "(check iomem=relaxed and Secure Boot state)\"}\n");
        return 1;
    }
    gddr6_memory_map();                 // mmaps BAR0 pages

    printf("{\"ok\":true,\"device_count\":%d,\"devices\":[", num);
    for (int i = 0; i < num; i++) {
        struct device *dev = &ctx.devices[i];
        int temp = 0;
        int modules[DQR_MAX_MODULES];
        int module_count = 0;
        int rc = read_device_temp(dev, &temp, modules, DQR_MAX_MODULES, &module_count);

        if (i) printf(",");
        printf("{\"index\":%d,", i);
        printf("\"name\":"); json_str(stdout, dev->name ? dev->name : "unknown");
        printf(",\"arch\":"); json_str(stdout, dev->arch ? dev->arch : "");
        printf(",\"vram\":"); json_str(stdout, dev->vram ? dev->vram : "");
        printf(",\"pci\":\"%x:%x.%x\"", dev->bus, dev->dev, dev->func);
        if (rc != 0) {
            printf(",\"error\":\"read_failed\"}");
            continue;
        }
        printf(",\"temp_c\":%d,\"hotspot_c\":%d,\"modules\":[", temp, temp);
        for (int m = 0; m < module_count; m++) {
            if (m) printf(",");
            printf("%d", modules[m]);
        }
        printf("]}");
    }
    printf("]}\n");
    fflush(stdout);

    gddr6_cleanup(0);
    return 0;
}