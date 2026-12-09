#!/usr/bin/env bash
set -euo pipefail

# Atomically installs Cambro.app into /Applications (or --dest <dir>)
# and optionally links the bundled `cambro` CLI into ~/.local/bin (or --cli-dir <dir>).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

DEST_DIR="/Applications"
CLI_DIR="$HOME/.local/bin"
INSTALL_CLI=1
DO_BUILD=1
OPEN_AFTER=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dest)
      DEST_DIR="$2"
      shift 2
      ;;
    --cli-dir)
      CLI_DIR="$2"
      shift 2
      ;;
    --no-cli)
      INSTALL_CLI=0
      shift
      ;;
    --no-build)
      DO_BUILD=0
      shift
      ;;
    --open)
      OPEN_AFTER=1
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [--dest <dir>] [--cli-dir <dir>] [--no-cli] [--no-build] [--open]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

BUILD_OUT="$REPO_DIR/build"
SRC_APP="$BUILD_OUT/Cambro.app"

if [ "$DO_BUILD" -eq 1 ]; then
  bash "$SCRIPT_DIR/build_macos_app.sh" "$BUILD_OUT"
fi

if [ ! -d "$SRC_APP" ]; then
  echo "Error: $SRC_APP not found. Run without --no-build or build it first." >&2
  exit 1
fi

mkdir -p "$DEST_DIR"
TARGET_APP="$DEST_DIR/Cambro.app"
STAGING_APP="$DEST_DIR/.Cambro.app.staging.$$"
BACKUP_APP="$DEST_DIR/.Cambro.app.backup.$$"

cleanup() {
  rm -rf "$STAGING_APP"
  if [ -d "$BACKUP_APP" ] && [ ! -d "$TARGET_APP" ]; then
    mv "$BACKUP_APP" "$TARGET_APP"
  fi
}
trap cleanup EXIT

ditto "$SRC_APP" "$STAGING_APP"

if [ -d "$TARGET_APP" ]; then
  mv "$TARGET_APP" "$BACKUP_APP"
fi

mv "$STAGING_APP" "$TARGET_APP"
rm -rf "$BACKUP_APP"
trap - EXIT

echo "Installed: $TARGET_APP"

if [ "$INSTALL_CLI" -eq 1 ]; then
  mkdir -p "$CLI_DIR"
  ln -sf "$TARGET_APP/Contents/MacOS/cambro" "$CLI_DIR/cambro"
  echo "Linked CLI: $CLI_DIR/cambro -> $TARGET_APP/Contents/MacOS/cambro"
fi

if [ "$OPEN_AFTER" -eq 1 ]; then
  open "$TARGET_APP"
fi
