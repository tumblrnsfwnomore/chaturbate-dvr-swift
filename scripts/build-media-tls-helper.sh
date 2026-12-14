#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
HELPER_DIR="$ROOT_DIR/Tools/MediaTLSHelper"
OUTPUT_DIR="${1:-$ROOT_DIR/.build/media-tls-helper}"
OUTPUT_NAME="ChaturbateDVRMediaTLSHelper"

mkdir -p "$OUTPUT_DIR"
cd "$HELPER_DIR"
go build -trimpath -buildvcs=false -ldflags="-s -w" -o "$OUTPUT_DIR/$OUTPUT_NAME" .
chmod +x "$OUTPUT_DIR/$OUTPUT_NAME"
