#!/usr/bin/env bash
set -euo pipefail

CERT_CN="Cambro Local Dev"
KEYCHAIN="${CAMBRO_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"

if [[ ! -r "$KEYCHAIN" ]]; then
  echo "Cannot read Login Keychain ($KEYCHAIN). Run this script from your normal macOS Terminal outside any sandbox." >&2
  exit 1
fi

if security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -Fq "\"$CERT_CN\""; then
  echo "Code-signing identity '$CERT_CN' is already installed and valid in $KEYCHAIN."
  exit 0
fi

TMP_DIR="$(mktemp -d /tmp/cambro-codesign.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT
chmod 0700 "$TMP_DIR"

CONF_FILE="$TMP_DIR/codesign.cnf"
KEY_FILE="$TMP_DIR/key.pem"
CRT_FILE="$TMP_DIR/cert.pem"
P12_FILE="$TMP_DIR/cert.p12"

cat > "$CONF_FILE" <<'EOF'
[req]
distinguished_name = req_dn
x509_extensions = codesign_ext
prompt = no

[req_dn]
CN = Cambro Local Dev

[codesign_ext]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = codeSigning
subjectKeyIdentifier = hash
EOF

openssl genrsa -out "$KEY_FILE" 2048 2>/dev/null
openssl req -x509 -new -nodes \
  -key "$KEY_FILE" \
  -sha256 \
  -days 3650 \
  -config "$CONF_FILE" \
  -out "$CRT_FILE"

P12_PASS="$(openssl rand -hex 16)"
export P12_PASS
openssl pkcs12 -export \
  -out "$P12_FILE" \
  -inkey "$KEY_FILE" \
  -in "$CRT_FILE" \
  -name "$CERT_CN" \
  -passout env:P12_PASS

security import "$P12_FILE" \
  -k "$KEYCHAIN" \
  -P "$P12_PASS" \
  -T /usr/bin/codesign \
  -T /usr/bin/security

unset P12_PASS

echo "Trusting '$CERT_CN' for Code Signing in login keychain (macOS may ask once to confirm)..."
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$CRT_FILE"

echo "Installed '$CERT_CN'. Verify with:"
security find-identity -v -p codesigning "$KEYCHAIN" | grep -F "$CERT_CN" || true
