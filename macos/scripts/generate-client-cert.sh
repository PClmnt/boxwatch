#!/usr/bin/env bash
set -euo pipefail

# Generates a macOS SecPKCS12Import-compatible & rustls-compatible X.509 v3
# RSA-2048 client mTLS identity in ~/.config/boxwatch/ and prints its SHA-256 pin.

OUT_DIR="${1:-$HOME/.config/boxwatch}"
mkdir -p "$OUT_DIR"
chmod 700 "$OUT_DIR"

TMP_CFG=$(mktemp)
trap 'rm -f "$TMP_CFG"' EXIT
cat > "$TMP_CFG" <<'EOF'
[req]
distinguished_name = dn
x509_extensions = v3_client
prompt = no

[dn]
CN = boxwatch-macos

[v3_client]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = clientAuth
EOF

/usr/bin/openssl req -x509 -newkey rsa:2048 -config "$TMP_CFG" \
  -keyout "$OUT_DIR/client-key.pem" \
  -out "$OUT_DIR/client-cert.pem" \
  -days 3650 -nodes >/dev/null 2>&1
chmod 600 "$OUT_DIR/client-key.pem"
chmod 644 "$OUT_DIR/client-cert.pem"

/usr/bin/openssl pkcs12 -export \
  -inkey "$OUT_DIR/client-key.pem" \
  -in "$OUT_DIR/client-cert.pem" \
  -out "$OUT_DIR/client.p12" -passout pass:boxwatch
chmod 600 "$OUT_DIR/client.p12"

SHA256=$(/usr/bin/openssl x509 -in "$OUT_DIR/client-cert.pem" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f')
echo "$SHA256" > "$OUT_DIR/client-cert.sha256"
echo "Generated X.509 v3 macOS client identity in $OUT_DIR"
echo "Client SHA-256 pin: $SHA256"
