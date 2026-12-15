#!/usr/bin/env bash
# install.sh — build + install the gddr6 VRAM temperature exporter.
#
# What it does:
#   1. Builds the privileged reader (src/gddr6_reader.c) against the vendored
#      libgddr6, linking libpci. Requires cmake + gcc + libpci-dev.
#   2. Installs the reader to /usr/local/libexec/gddr6-reader and sets setuid-root
#      (so an unprivileged exporter can invoke it for BAR0 mmap).
#   3. Installs the exporter script to /usr/local/bin/gddr6-exporter.py.
#   4. Optionally installs the systemd unit + sudoers snippet (with prompts).
#
# Flags:
#   --yes        skip all confirmation prompts (for automation)
#   --no-setuid  do NOT set the setuid bit; rely on NOPASSWD sudoers instead
#                (then also install the sudoers snippet and edit youruser)
#   --prefix DIR stage installs under DIR instead of /usr/local (for packaging)
#
# Prerequisites (see README): iomem=relaxed kernel param, Secure Boot disabled,
# libpci-dev, cmake, gcc.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREFIX="/usr/local"
LIBEXEC="$PREFIX/libexec"
BIN="$PREFIX/bin"
YES=0
NO_SETUID=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --yes|-y)       YES=1; shift ;;
        --no-setuid)    NO_SETUID=1; shift ;;
        --prefix)       PREFIX="$2"; LIBEXEC="$PREFIX/libexec"; BIN="$PREFIX/bin"; shift 2 ;;
        --prefix=*)     PREFIX="${1#*=}"; LIBEXEC="$PREFIX/libexec"; BIN="$PREFIX/bin"; shift ;;
        -h|--help)      grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown flag: $1" >&2; exit 2 ;;
    esac
done

confirm() {
    if [[ $YES -eq 1 ]]; then return 0; fi
    read -r -p "$1 [y/N] " ans
    [[ "$ans" =~ ^[Yy]$ ]]
}

echo "== gddr6 exporter installer =="
echo "prefix: $PREFIX"

# --- dependency checks -------------------------------------------------------
missing=0
for tool in cmake gcc make; do
    command -v "$tool" >/dev/null 2>&1 || { echo "MISSING: $tool"; missing=1; }
done
if ! pkg-config --exists pciutil 2>/dev/null && ! ls /usr/include/pci/pci.h >/dev/null 2>&1; then
    echo "WARNING: libpci headers not found (install libpci-dev); build may fail."
fi
[[ $missing -eq 1 ]] && { echo "Install the missing tools first."; exit 1; }

# --- build the reader --------------------------------------------------------
BUILD_DIR="$REPO_DIR/build"
echo "-- building reader into $BUILD_DIR"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"
cd "$BUILD_DIR"

# Compile the single-TU reader directly against the vendored source. This is what
# makes the upstream static decode helpers reachable without patching their tree.
gcc -O2 -Wall -Wextra -I"$REPO_DIR/vendor/gddr6/include" \
    "$REPO_DIR/src/gddr6_reader.c" \
    -o gddr6-reader -lpci

echo "-- built: $BUILD_DIR/gddr6-reader"

# --- install -----------------------------------------------------------------
if ! confirm "Install reader to $LIBEXEC/gddr6-reader?"; then
    echo "Aborted before install."; exit 0
fi

if [[ $EUID -ne 0 ]]; then
    echo "NOTE: not running as root; prefixing install steps with sudo."
    SUDO="sudo"
else
    SUDO=""
fi

$SUDO mkdir -p "$LIBEXEC" "$BIN"
$SUDO install -m 0755 "$BUILD_DIR/gddr6-reader" "$LIBEXEC/gddr6-reader"
$SUDO install -m 0755 "$REPO_DIR/exporter.py" "$BIN/gddr6-exporter.py"

if [[ $NO_SETUID -eq 1 ]]; then
    echo "-- setuid skipped (--no-setuid); relying on NOPASSWD sudoers."
    if confirm "Install sudoers snippet to /etc/sudoers.d/gddr6-temp? (edit user first!)"; then
        $SUDO install -m 0440 "$REPO_DIR/contrib/gddr6-temp.sudoers" /etc/sudoers.d/gddr6-temp
        $SUDO visudo -c >/dev/null && echo "   sudoers syntax OK."
    fi
else
    if confirm "Set setuid-root on the reader binary (recommended)?"; then
        $SUDO chown root:root "$LIBEXEC/gddr6-reader"
        $SUDO chmod 4755 "$LIBEXEC/gddr6-reader"
        echo "   setuid set. Verify with: ls -l $LIBEXEC/gddr6-reader"
    fi
fi

# --- systemd unit ------------------------------------------------------------
if confirm "Install systemd unit gddr6-temp.service?"; then
    $SUDO install -m 0644 "$REPO_DIR/contrib/gddr6-temp.service" /etc/systemd/system/gddr6-temp.service
    $SUDO systemctl daemon-reload
    echo "   enabled via: sudo systemctl enable --now gddr6-temp"
    echo "   NOTE: the unit runs as User=gddr6-exporter; create that user or edit the unit."
fi

echo
echo "== done =="
echo "Test the privileged path:"
echo "  sudo -u \$(whoami) sudo -n $LIBEXEC/gddr6-reader   # or just: $LIBEXEC/gddr6-reader"
echo "Expect a single JSON line with temp_c values."
echo
echo "Then start the exporter:"
echo "  $BIN/gddr6-exporter.py --reader $LIBEXEC/gddr6-reader"