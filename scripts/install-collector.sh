#!/usr/bin/env bash
set -euo pipefail

# Builds and installs boxwatchd in collector mode as a lightweight systemd --user service.
# Supports mTLS client SHA-256 allowlist (comma-separated) and optional bearer token.
# Usage: ./scripts/install-collector.sh <public-ip> <allowed-client-sha256-csv> [port] [id] [label]

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PUBLIC_IP="${1:?Usage: $0 <public-ip> <allowed-client-sha256-csv> [port] [id] [label]}"
CLIENT_PINS="${2:?Usage: $0 <public-ip> <allowed-client-sha256-csv> [port] [id] [label]}"
PORT="${3:-9876}"
BOX_ID="${4:-hetzner}"
BOX_LABEL="${5:-Hetzner Ubuntu}"

CFG_DIR="$HOME/.config/boxwatch"
BIN_DIR="$HOME/.local/bin"
UNIT_DIR="$HOME/.config/systemd/user"

mkdir -p "$CFG_DIR" "$BIN_DIR" "$UNIT_DIR"
chmod 700 "$CFG_DIR"

make -C "$REPO_DIR"
install -m 755 "$REPO_DIR/daemon/boxwatchd" "$BIN_DIR/boxwatchd"

if [ ! -f "$CFG_DIR/cert.pem" ] || [ ! -f "$CFG_DIR/key.pem" ]; then
  bash "$REPO_DIR/scripts/generate-cert.sh" "$PUBLIC_IP" "$CFG_DIR"
fi

cat > "$UNIT_DIR/boxwatchd-collector.service" <<EOF
[Unit]
Description=BoxWatch Ultra-Lightweight Metrics Collector
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$BIN_DIR/boxwatchd collector --id $BOX_ID --label "$BOX_LABEL" --listen 0.0.0.0:$PORT --cert $CFG_DIR/cert.pem --key $CFG_DIR/key.pem --allow-client-sha256 $CLIENT_PINS --interval 2
Restart=always
RestartSec=2
MemoryHigh=24M
MemoryMax=48M
CPUQuota=10%
NoNewPrivileges=true

[Install]
WantedBy=default.target
EOF

systemctl --user daemon-reload
systemctl --user enable --now boxwatchd-collector.service
systemctl --user restart boxwatchd-collector.service
sleep 1
systemctl --user --no-pager status boxwatchd-collector.service | head -n 20
