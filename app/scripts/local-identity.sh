#!/bin/sh
# Create or reuse a persistent self-signed "OxEarth Local Dev" code-signing certificate
# inside a private local keychain under ~/Library/Application Support/OxEarth/ so macOS
# TCC grants (Accessibility, Screen Recording, Microphone) survive every rebuild.
set -eu
umask 077

CERT_NAME="OxEarth Local Dev"
SUPPORT_DIR="$HOME/Library/Application Support/OxEarth"
KEYCHAIN_PATH="$SUPPORT_DIR/oxearth-local-dev.keychain-db"
PASS_FILE="$SUPPORT_DIR/signing-keychain.pass"

# Refuse symlinks on the private support directory and secret files
if [ -L "$SUPPORT_DIR" ]; then
  echo "error: $SUPPORT_DIR must not be a symlink" >&2
  exit 1
fi
mkdir -p "$SUPPORT_DIR"
chmod 700 "$SUPPORT_DIR"

if [ -L "$KEYCHAIN_PATH" ] || [ -L "$PASS_FILE" ]; then
  echo "error: signing keychain or pass file must not be a symlink" >&2
  exit 1
fi

lookup_sha1() {
  security find-certificate -c "$CERT_NAME" -Z "$KEYCHAIN_PATH" 2>/dev/null \
    | awk '/SHA-1/{print $3; exit}'
}

# Non-interactive lock-status check via Security.framework with UserInteractionAllowed=false
# (guaranteed NEVER to trigger a macOS GUI keychain dialog).
kc_is_unlocked() {
  /usr/bin/python3 - "$KEYCHAIN_PATH" <<'PY'
import ctypes, sys
sec = ctypes.CDLL("/System/Library/Frameworks/Security.framework/Security")
sec.SecKeychainSetUserInteractionAllowed.argtypes = [ctypes.c_bool]
sec.SecKeychainSetUserInteractionAllowed.restype = ctypes.c_int32
sec.SecKeychainOpen.argtypes = [ctypes.c_char_p, ctypes.POINTER(ctypes.c_void_p)]
sec.SecKeychainOpen.restype = ctypes.c_int32
sec.SecKeychainGetStatus.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32)]
sec.SecKeychainGetStatus.restype = ctypes.c_int32
sec.SecKeychainSetUserInteractionAllowed(False)
kc = ctypes.c_void_p()
if sec.SecKeychainOpen(sys.argv[1].encode("utf-8"), ctypes.byref(kc)) != 0:
    sys.exit(1)
st = ctypes.c_uint32(0)
if sec.SecKeychainGetStatus(kc, ctypes.byref(st)) != 0:
    sys.exit(1)
sys.exit(0 if (st.value & 1) else 1)
PY
}

# Unlock via `security -i` stdin so the passphrase never appears in process argv or triggers GUI prompts.
kc_unlock_noninteractive() {
  printf 'unlock-keychain -p "%s" "%s"\n' "$1" "$KEYCHAIN_PATH" | security -i >/dev/null 2>&1 || true
  kc_is_unlocked
}

if [ -f "$KEYCHAIN_PATH" ] && [ -f "$PASS_FILE" ]; then
  chmod 600 "$KEYCHAIN_PATH" "$PASS_FILE"
  KCPASS="$(tr -d '\r\n' < "$PASS_FILE")"
  if [ -n "$KCPASS" ] && kc_unlock_noninteractive "$KCPASS"; then
    printf 'set-keychain-settings -l -u -t 60 "%s"\n' "$KEYCHAIN_PATH" | security -i >/dev/null 2>&1 || true
    SHA="$(lookup_sha1)"
    if [ -n "$SHA" ] && kc_is_unlocked; then
      printf '%s\n' "$SHA"
      exit 0
    fi
  fi
  echo "error: could not unlock $KEYCHAIN_PATH non-interactively; falling back." >&2
  exit 1
fi

if [ -f "$KEYCHAIN_PATH" ]; then
  echo "error: $KEYCHAIN_PATH exists without a matching identity or password file; remove it to regenerate." >&2
  exit 1
fi

command -v openssl >/dev/null 2>&1 || {
  echo "error: openssl is required to generate the local signing identity" >&2
  exit 1
}

WORK="$(mktemp -d "$SUPPORT_DIR/.cert-work.XXXXXX")"
chmod 700 "$WORK"
cleanup_work() {
  rm -rf "$WORK"
}
trap 'cleanup_work' EXIT
trap 'cleanup_work; exit 130' INT
trap 'cleanup_work; exit 143' TERM

cat > "$WORK/openssl.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = codesign_ext
prompt = no

[dn]
CN = $CERT_NAME

[codesign_ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -config "$WORK/openssl.cnf" \
  -keyout "$WORK/key.pem" \
  -out "$WORK/cert.pem" 2>/dev/null
chmod 600 "$WORK/key.pem" "$WORK/cert.pem"

P12_PASS_FILE="$WORK/p12.pass"
openssl rand -hex 16 > "$P12_PASS_FILE"
chmod 600 "$P12_PASS_FILE"
P12PASS="$(tr -d '\r\n' < "$P12_PASS_FILE")"

openssl pkcs12 -export -legacy -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
  -name "$CERT_NAME" -out "$WORK/identity.p12" -passout "file:$P12_PASS_FILE" 2>/dev/null \
  || openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
    -name "$CERT_NAME" -out "$WORK/identity.p12" -passout "file:$P12_PASS_FILE"
chmod 600 "$WORK/identity.p12"

openssl rand -hex 24 > "$PASS_FILE"
chmod 600 "$PASS_FILE"
KCPASS="$(tr -d '\r\n' < "$PASS_FILE")"

{
  printf 'create-keychain -p "%s" "%s"\n' "$KCPASS" "$KEYCHAIN_PATH"
  printf 'unlock-keychain -p "%s" "%s"\n' "$KCPASS" "$KEYCHAIN_PATH"
  printf 'set-keychain-settings -l -u -t 60 "%s"\n' "$KEYCHAIN_PATH"
  printf 'import "%s" -k "%s" -P "%s" -T /usr/bin/codesign\n' "$WORK/identity.p12" "$KEYCHAIN_PATH" "$P12PASS"
  printf 'set-key-partition-list -S apple-tool:,apple: -s -k "%s" "%s"\n' "$KCPASS" "$KEYCHAIN_PATH"
} | security -i >/dev/null 2>&1

chmod 600 "$KEYCHAIN_PATH"
if ! kc_is_unlocked; then
  echo "error: newly created keychain $KEYCHAIN_PATH could not be verified unlocked" >&2
  exit 1
fi

echo "==> Created persistent local signing identity \"$CERT_NAME\" in $KEYCHAIN_PATH" >&2
lookup_sha1
