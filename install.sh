#!/usr/bin/env bash
# install.sh — build + install the gddr6 VRAM temperature exporter.
#
# What it does:
#   1. Builds the privileged reader (src/gddr6_reader.c) against the vendored
#      libgddr6, linking libpci. Requires gcc + libpci-dev.
#   2. Installs the reader to /usr/local/libexec/gddr6-reader and sets setuid-root
#      (so an unprivileged exporter can invoke it for BAR0 mmap), OR installs a
#      scoped NOPASSWD sudoers snippet if --no-setuid is passed.
#   3. Installs the exporter script to /usr/local/bin/gddr6-exporter.py.
#   4. Optionally installs the systemd unit (with correct privilege flags for the
#      chosen model).
#
# Flags:
#   --yes        skip all confirmation prompts (for automation)
#   --no-setuid  do NOT set the setuid bit; rely on NOPASSWD sudoers instead.
#                The sudoers snippet and systemd ExecStart are both updated to use
#                --sudo and the principal from --user.
#   --user NAME  principal for the NOPASSWD path and systemd User=/Group=
#                (default: gddr6-exporter). Only matters with --no-setuid.
#   --prefix DIR stage installs under DIR instead of /usr/local (for packaging)
#
# Prerequisites (see README): iomem=relaxed kernel param, Secure Boot disabled,
# libpci-dev, gcc.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXPORT_USER="datadog-agent"   # matches systemd User=; substituted into sudoers + ExecStart
PREFIX="/usr/local"
LIBEXEC="$PREFIX/libexec"
BIN="$PREFIX/bin"
YES=0
NO_SETUID=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --yes|-y)       YES=1; shift ;;
        --no-setuid)    NO_SETUID=1; shift ;;
        --user)         EXPORT_USER="$2"; shift 2 ;;
        --user=*)       EXPORT_USER="${1#*=}"; shift ;;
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
echo "prefix: $PREFIX  user: $EXPORT_USER  setuid: $([[ $NO_SETUID -eq 1 ]] && echo no || echo yes)"

# --- dependency checks -------------------------------------------------------
missing=0
for tool in gcc make; do
    command -v "$tool" >/dev/null 2>&1 || { echo "MISSING: $tool"; missing=1; }
done
# libpci-dev provides pkg-config entry; header path varies by distro
if ! pkg-config --exists pciutil 2>/dev/null && ! test -f /usr/include/pci/access.h; then
    echo "WARNING: libpci development files not found (install libpci-dev); build may fail."
fi
[[ $missing -eq 1 ]] && { echo "Install the missing tools first."; exit 1; }

# --- build the reader --------------------------------------------------------
BUILD_DIR="$REPO_DIR/build"
echo "-- building reader into $BUILD_DIR"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"
cd "$BUILD_DIR"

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
    echo "-- setuid skipped (--no-setuid); relying on NOPASSWD sudoers for '$EXPORT_USER'."
    if confirm "Install sudoers snippet to /etc/sudoers.d/gddr6-temp (principal=$EXPORT_USER)?"; then
        sed "s/__EXPORT_USER__/$EXPORT_USER/" "$REPO_DIR/contrib/gddr6-temp.sudoers" \
            | $SUDO tee /etc/sudoers.d/gddr6-temp >/dev/null
        $SUDO chmod 0440 /etc/sudoers.d/gddr6-temp
        $SUDO visudo -c >/dev/null && echo "   sudoers syntax OK."
    fi
else
    if confirm "Set setuid-root on the reader binary (recommended)?"; then
        if getent group "$EXPORT_USER" >/dev/null 2>&1; then
            $SUDO chown root:$EXPORT_USER "$LIBEXEC/gddr6-reader"
        else
            echo "   WARNING: group '$EXPORT_USER' not found; leaving owner as root."
            echo "           Create it before starting the service: sudo addgroup $EXPORT_USER && sudo adduser $EXPORT_USER $EXPORT_USER"
        fi
        $SUDO chmod 4750 "$LIBEXEC/gddr6-reader"
        echo "   setuid set (mode 4750). Verify: ls -l $LIBEXEC/gddr6-reader"
    fi
fi

# --- systemd unit ------------------------------------------------------------
if confirm "Install systemd unit gddr6-temp.service?"; then
    # Build the unit, substituting the principal and adding --sudo only for the
    # NOPASSWD path so the two privilege models never get mixed.
    sudo_flag=""
    if [[ $NO_SETUID -eq 1 ]]; then
        sudo_flag="--sudo"
    fi
    sed -e "s|^User=.*|User=$EXPORT_USER|" \
        -e "s|^Group=.*|Group=$EXPORT_USER|" \
        -e "s|\\(ExecStart=.*gddr6-reader\\)|\\1 $sudo_flag|" \
        "$REPO_DIR/contrib/gddr6-temp.service" \
        | $SUDO tee /etc/systemd/system/gddr6-temp.service >/dev/null
    $SUDO systemctl daemon-reload
    echo "   enabled via: sudo systemctl enable --now gddr6-temp"
    echo "   NOTE: unit runs as User=$EXPORT_USER; create that user or edit the unit."
fi

echo
echo "== done =="
echo "Test the privileged path:"
if [[ $NO_SETUID -eq 1 ]]; then
    echo "  sudo -u $EXPORT_USER sudo -n $LIBEXEC/gddr6-reader"
else
    echo "  $LIBEXEC/gddr6-reader   # setuid-root; any user can run it"
fi
echo "Expect a single JSON line with temp_c values."
echo
echo "Then start the exporter:"
echo "  $BIN/gddr6-exporter.py --reader $LIBEXEC/gddr6-reader $([ $NO_SETUID -eq 1 ] && echo --sudo)"