#!/usr/bin/env bash
#
# Installer for server-monitor. Copies the watchdog to /opt/server-monitor and
# registers it with systemd. Run as root:  sudo ./install.sh
#
set -euo pipefail

PREFIX="/opt/server-monitor"
SERVICE="/etc/systemd/system/server-monitor.service"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ $EUID -ne 0 ]]; then
    echo "Please run as root:  sudo $0" >&2
    exit 1
fi

echo "==> Checking dependencies"
missing=()
command -v curl >/dev/null 2>&1 || missing+=("curl")
command -v jq   >/dev/null 2>&1 || missing+=("jq")
command -v sensors >/dev/null 2>&1 || echo "    note: lm-sensors not found — will fall back to /sys/class/thermal"
if (( ${#missing[@]} > 0 )); then
    echo "    Missing required packages: ${missing[*]}"
    if   command -v apt-get >/dev/null 2>&1; then echo "    Install with: apt-get install -y ${missing[*]} lm-sensors"
    elif command -v dnf     >/dev/null 2>&1; then echo "    Install with: dnf install -y ${missing[*]} lm_sensors"
    elif command -v yum     >/dev/null 2>&1; then echo "    Install with: yum install -y ${missing[*]} lm_sensors"
    elif command -v pacman  >/dev/null 2>&1; then echo "    Install with: pacman -S ${missing[*]} lm_sensors"
    fi
    exit 1
fi

echo "==> Installing to $PREFIX"
install -d "$PREFIX"
install -m 0755 "$SRC_DIR/monitor.sh" "$PREFIX/monitor.sh"
install -m 0644 "$SRC_DIR/README.md"  "$PREFIX/README.md"

# Never clobber an existing config that may already hold the webhook.
if [[ -f "$PREFIX/config.env" ]]; then
    echo "    keeping existing $PREFIX/config.env"
else
    # Prefer a local config.env (your machine); fall back to the shipped example.
    template="$SRC_DIR/config.env"
    [[ -f "$template" ]] || template="$SRC_DIR/config.env.example"
    install -m 0640 "$template" "$PREFIX/config.env"
    echo "    created $PREFIX/config.env from $(basename "$template") — add your webhook"
fi

echo "==> Installing systemd service"
install -m 0644 "$SRC_DIR/server-monitor.service" "$SERVICE"
systemctl daemon-reload
systemctl enable server-monitor.service
systemctl restart server-monitor.service

echo
echo "Done. server-monitor is running."
echo
echo "Next steps:"
echo "  1. Add your Discord webhook:   sudoedit $PREFIX/config.env"
echo "  2. Apply it:                   sudo systemctl restart server-monitor"
echo "  3. Verify delivery:            sudo $PREFIX/monitor.sh test"
echo "  4. Watch logs:                 journalctl -u server-monitor -f"
