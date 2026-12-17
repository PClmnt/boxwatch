#!/usr/bin/env bash
set -euo pipefail

# Installs boxwatchd (Rust static binary) in agent mode (mTLS) as a systemd --user service.
# Usage: ./scripts/install-agent.sh <collector-url> <server-cert-sha256> [id] [label]

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TARGET_URL="${1:?Usage: $0 <collector-url> <server-cert-sha256> [id] [label]}"
SERVER_SHA256="${2:?Usage: $0 <collector-url> <server-cert-sha256> [id] [label]}"
BOX_ID="${3:-omarchy}"
BOX_LABEL="${4:-Omarchy}"

CFG_DIR="$HOME/.config/boxwatch"
BIN_DIR="$HOME/.local/bin"
UNIT_DIR="$HOME/.config/systemd/user"

mkdir -p "$CFG_DIR" "$BIN_DIR" "$UNIT_DIR"
chmod 700 "$CFG_DIR"

if [ ! -f "$CFG_DIR/client-cert.pem" ] || [ ! -f "$CFG_DIR/client-key.pem" ]; then
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -keyout "$CFG_DIR/client-key.pem" -out "$CFG_DIR/client-cert.pem" -days 3650 -nodes \
    -subj "/CN=boxwatch-agent-${BOX_ID}" >/dev/null 2>&1
  chmod 600 "$CFG_DIR/client-key.pem"
  chmod 644 "$CFG_DIR/client-cert.pem"
  openssl x509 -in "$CFG_DIR/client-cert.pem" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f' > "$CFG_DIR/client-cert.sha256"
fi

if command -v cargo >/dev/null 2>&1 || [ -x "$HOME/.cargo/bin/cargo" ]; then
  make -C "$REPO_DIR"
  install -m 755 "$REPO_DIR/daemon/boxwatchd" "$BIN_DIR/boxwatchd"
elif [ -x "$REPO_DIR/daemon/boxwatchd" ]; then
  install -m 755 "$REPO_DIR/daemon/boxwatchd" "$BIN_DIR/boxwatchd"
elif [ ! -x "$BIN_DIR/boxwatchd" ]; then
  echo "ERROR: No pre-built boxwatchd binary found and cargo is not installed." >&2
  exit 1
fi

cat > "$UNIT_DIR/boxwatchd-agent.service" <<EOF
[Unit]
Description=BoxWatch Ultra-Lightweight Rust Metrics Agent
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$BIN_DIR/boxwatchd agent --id $BOX_ID --label "$BOX_LABEL" --target $TARGET_URL --cert-sha256 $SERVER_SHA256 --client-cert $CFG_DIR/client-cert.pem --client-key $CFG_DIR/client-key.pem --interval 2
Restart=always
RestartSec=2
MemoryHigh=8M
MemoryMax=16M
CPUQuota=10%
NoNewPrivileges=true

[Install]
WantedBy=default.target
EOF

systemctl --user daemon-reload
systemctl --user enable --now boxwatchd-agent.service
systemctl --user restart boxwatchd-agent.service
sleep 1
systemctl --user --no-pager status boxwatchd-agent.service | head -n 20
