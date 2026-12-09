#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "Usage: $(basename "$0") <preflight|sign> <app_bundle>" >&2
  exit 2
fi

MODE="$1"
APP_BUNDLE="$2"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KEYCHAIN="${CAMBRO_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"

bundle_has_cert_authority() {
  [[ -d "$APP_BUNDLE" ]] || return 1
  local info
  info="$(codesign -dvv "$APP_BUNDLE" 2>&1 || true)"
  if printf '%s\n' "$info" | grep -q '^Signature=adhoc'; then
    return 1
  fi
  printf '%s\n' "$info" | grep -Eq '^(Authority=|Signature size=)'
}

keychain_is_readable() {
  [[ -r "$KEYCHAIN" ]] && security find-identity -v -p codesigning "$KEYCHAIN" >/dev/null 2>&1
}

case "$MODE" in
  preflight)
    if [[ -n "${CODESIGN_IDENTITY:-}" ]] || keychain_is_readable; then
      exit 0
    fi
    if bundle_has_cert_authority && [[ "${CAMBRO_ALLOW_ADHOC:-0}" != "1" ]]; then
      echo "Refusing to overwrite certificate-signed $APP_BUNDLE with an ad-hoc build because Login Keychain ($KEYCHAIN) is inaccessible in this environment. Re-run from your macOS Terminal, pass a scratch output directory as arg 1, or set CAMBRO_ALLOW_ADHOC=1." >&2
      exit 1
    fi
    exit 0
    ;;
  sign)
    if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
      echo "Codesigning $(basename "$APP_BUNDLE") with identity: $CODESIGN_IDENTITY"
      case "$CODESIGN_IDENTITY" in
        Apple\ *|Developer\ ID*)
          codesign --force --deep --options runtime --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE"
          ;;
        *)
          codesign --force --deep --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE"
          ;;
      esac
    elif keychain_is_readable; then
      IDENTITIES="$(security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null || true)"
      LOCAL_DEV_ID="$(printf '%s\n' "$IDENTITIES" | sed -n 's/.*"\(Cambro Local Dev\)".*/\1/p' | head -n 1 || true)"
      APPLE_DEV_ID="$(printf '%s\n' "$IDENTITIES" | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1 || true)"
      if [[ -z "$LOCAL_DEV_ID" && -z "$APPLE_DEV_ID" && "${CAMBRO_AUTO_CREATE_CERT:-1}" != "0" ]]; then
        echo "No code-signing identity found in Login Keychain; bootstrapping 'Cambro Local Dev' (10-year local cert)..."
        bash "$SCRIPT_DIR/create_local_codesign_cert.sh"
        IDENTITIES="$(security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null || true)"
        LOCAL_DEV_ID="$(printf '%s\n' "$IDENTITIES" | sed -n 's/.*"\(Cambro Local Dev\)".*/\1/p' | head -n 1 || true)"
        APPLE_DEV_ID="$(printf '%s\n' "$IDENTITIES" | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1 || true)"
      fi
      if [[ -n "$LOCAL_DEV_ID" ]]; then
        echo "Codesigning $(basename "$APP_BUNDLE") with local certificate: $LOCAL_DEV_ID"
        codesign --force --deep --sign "$LOCAL_DEV_ID" "$APP_BUNDLE"
      elif [[ -n "$APPLE_DEV_ID" ]]; then
        echo "Codesigning $(basename "$APP_BUNDLE") with identity: $APPLE_DEV_ID"
        codesign --force --deep --options runtime --sign "$APPLE_DEV_ID" "$APP_BUNDLE"
      else
        echo "Ad-hoc signing local $(basename "$APP_BUNDLE") (run ./scripts/create_local_codesign_cert.sh once so macOS TCC remembers Screen Recording & Mic trust across rebuilds)"
        codesign --force --deep --sign - "$APP_BUNDLE"
      fi
    else
      echo "Login Keychain ($KEYCHAIN) is not accessible in this environment; ad-hoc signing $(basename "$APP_BUNDLE") (re-run from your macOS Terminal for sticky TCC trust)."
      codesign --force --deep --sign - "$APP_BUNDLE"
    fi

    codesign --verify --strict "$APP_BUNDLE"
    SIG_INFO="$(codesign -dvv "$APP_BUNDLE" 2>&1 || true)"
    printf '%s\n' "$SIG_INFO" | grep -E '^(Authority|Signature|TeamIdentifier)=' || true
    ;;
  *)
    echo "Unknown mode '$MODE' (expected preflight or sign)" >&2
    exit 2
    ;;
esac
