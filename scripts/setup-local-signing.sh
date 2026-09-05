#!/bin/bash
set -euo pipefail
umask 077

# Keep one identity across builds. Never put private keys in the repository.
SIGNING_DIR="${CLIPLET_SIGNING_DIR:-$HOME/Library/Application Support/Cliplet/Signing}"
mkdir -p "$SIGNING_DIR"
chmod 700 "$SIGNING_DIR"
if [[ -f "$SIGNING_DIR/identity.txt" ]]; then
    echo "Existing identity: $(cat "$SIGNING_DIR/identity.txt")"
    echo "Reusing the existing certificate; no new key is generated."
    exit 0
fi
if [[ -f "$SIGNING_DIR/certificate.pem" ]]; then
    echo "An unfinished setup exists at $SIGNING_DIR. Keep its certificate and complete the import; do not regenerate it." >&2
    exit 1
fi

SIGNING_TMP="$(mktemp -d "${TMPDIR:-/tmp}/cliplet-signing.XXXXXX")"
trap 'rm -rf "$SIGNING_TMP"' EXIT
KEYCHAIN_PATH="$(security default-keychain -d user | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//')"
cat > "$SIGNING_TMP/certificate.conf" <<'EOF'
[req]
prompt = no
distinguished_name = subject
x509_extensions = extensions
[subject]
CN = class-undefined
[extensions]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
EOF
openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 3650 \
    -config "$SIGNING_TMP/certificate.conf" \
    -keyout "$SIGNING_TMP/private-key.pem" -out "$SIGNING_TMP/certificate.pem" 2>/dev/null
openssl rand -hex 24 > "$SIGNING_TMP/password"
openssl pkcs12 -export -legacy -name class-undefined \
    -inkey "$SIGNING_TMP/private-key.pem" -in "$SIGNING_TMP/certificate.pem" \
    -out "$SIGNING_TMP/identity.p12" -passout "file:$SIGNING_TMP/password"
security import "$SIGNING_TMP/identity.p12" -k "$KEYCHAIN_PATH" \
    -P "$(cat "$SIGNING_TMP/password")" -T /usr/bin/codesign
cp "$SIGNING_TMP/certificate.pem" "$SIGNING_DIR/certificate.pem"
# User keychain, code-signing policy only: no TLS trust or system trust changes.
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN_PATH" "$SIGNING_DIR/certificate.pem"
openssl x509 -in "$SIGNING_DIR/certificate.pem" -noout -fingerprint -sha1 \
    | sed -e 's/.*=//' -e 's/://g' > "$SIGNING_DIR/identity.txt"
echo "Configured local code-signing identity class-undefined."
echo "Public certificate and identity: $SIGNING_DIR"
echo "The private key is stored in your login keychain. Back it up securely using Keychain Access."
