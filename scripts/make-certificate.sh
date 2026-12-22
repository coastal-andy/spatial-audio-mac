#!/bin/bash
# Creates the certificate that signs this app, once per developer.
#
# macOS ties the audio permission to the signature of an app. Without a certificate each build
# has a signature of its own, and macOS asks again after every update.
#
# The key lives in a keychain of its own, outside the project. Never publish that folder: who
# has the key can sign an app that macOS takes for this one. Keep a private backup, because
# with a new key everybody is asked once more.
set -euo pipefail
umask 077

store="${SIGN_STORE:-$HOME/Library/Application Support/Spatial Audio Signing}"
keychain="$store/signing.keychain-db"
if [[ -e "$keychain" ]]; then echo "There is a certificate already: $store"; exit 0; fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$store"
/usr/bin/openssl rand -hex 24 | tr -d '\n' > "$store/password"
password="$(cat "$store/password")"

cat > "$work/config" <<CONFIG
[req]
distinguished_name = name
x509_extensions = usage
prompt = no
[name]
CN = Spatial Audio for Mac
[usage]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CONFIG
/usr/bin/openssl req -x509 -newkey rsa:3072 -sha256 -days 9125 -nodes -config "$work/config" \
    -keyout "$work/key.pem" -out "$work/certificate.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/certificate.pem" \
    -name "Spatial Audio for Mac" -out "$work/identity.p12" -passout "file:$store/password"

security create-keychain -p "$password" "$keychain"
security set-keychain-settings "$keychain" # no automatic locking
security import "$work/identity.p12" -k "$keychain" -P "$password" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" >/dev/null
/usr/bin/openssl x509 -in "$work/certificate.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g' | tr -d '\n' > "$store/identity"
echo "Created the certificate in $store"
