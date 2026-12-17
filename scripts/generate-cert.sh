#!/usr/bin/env bash
set -euo pipefail

# Generates a self-signed ECDSA P-256 certificate for a collector IP address
# and prints its SHA-256 DER fingerprint for client certificate pinning.

IP="${1:?Usage: $0 <public-ip> [out-dir]}"
OUT_DIR="${2:-$HOME/.config/boxwatch}"

mkdir -p "$OUT_DIR"
chmod 700 "$OUT_DIR"

CERT="$OUT_DIR/cert.pem"
KEY="$OUT_DIR/key.pem"

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
  -keyout "$KEY" -out "$CERT" -days 3650 -nodes \
  -subj "/CN=boxwatch-collector" \
  -addext "subjectAltName=IP:${IP}" >/dev/null 2>&1

chmod 600 "$KEY"
chmod 644 "$CERT"

SHA256=$(openssl x509 -in "$CERT" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f')
echo "$SHA256" > "$OUT_DIR/cert.sha256"
chmod 644 "$OUT_DIR/cert.sha256"

echo "Generated cert: $CERT"
echo "SHA-256 pin:    $SHA256"
