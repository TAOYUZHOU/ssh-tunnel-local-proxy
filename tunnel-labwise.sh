#!/usr/bin/env bash
# Convenience wrapper: reverse-tunnel Clash → labwise EC2 :7890
# Run on your Mac (Clash must already listen on 127.0.0.1:7890).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export CONFIG_FILE="${CONFIG_FILE:-$SCRIPT_DIR/config.labwise.local}"
export LOG_FILE="${LOG_FILE:-$SCRIPT_DIR/tunnel-labwise.log}"
exec "$SCRIPT_DIR/tunnel-local.sh" "$@"
