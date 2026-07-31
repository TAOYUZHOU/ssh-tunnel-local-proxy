#!/usr/bin/env bash
# Run on YOUR LOCAL machine (where Clash / mixed-port proxy is running).
# Forwards local proxy port to a remote host via SSH reverse tunnel (-R).
#
# Usage:
#   cp config.example config.local   # edit REMOTE_HOST / REMOTE_PORT
#   ./tunnel-local.sh
#   ./tunnel-local.sh --background   # run in background (nohup)
#   ./tunnel-local.sh --no-retry     # single attempt, exit when the tunnel drops

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-$SCRIPT_DIR/config.local}"

if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

# Backward-compatible aliases (older config.local used AUTODL_*)
REMOTE_HOST="${REMOTE_HOST:-${AUTODL_HOST:-}}"
REMOTE_PORT="${REMOTE_PORT:-${AUTODL_PORT:-}}"
REMOTE_USER="${REMOTE_USER:-${AUTODL_USER:-root}}"
IDENTITY_FILE="${IDENTITY_FILE:-}"
LOCAL_PROXY_PORT="${LOCAL_PROXY_PORT:-7890}"
REMOTE_PROXY_PORT="${REMOTE_PROXY_PORT:-7890}"
RETRY_MIN_DELAY="${RETRY_MIN_DELAY:-5}"
RETRY_MAX_DELAY="${RETRY_MAX_DELAY:-60}"
LOG_FILE="${LOG_FILE:-$SCRIPT_DIR/tunnel-local.log}"

usage() {
  cat <<EOF
Usage: CONFIG_FILE=./config.labwise.local $0 [--background] [--no-retry]

Options:
  --background   Detach with nohup, logging to LOG_FILE (or tunnel-local.log)
  --no-retry     Do not auto-reconnect; exit as soon as the tunnel drops

Environment / config.local keys:
  REMOTE_HOST REMOTE_PORT REMOTE_USER IDENTITY_FILE
  LOCAL_PROXY_PORT REMOTE_PROXY_PORT LOG_FILE

Prerequisites:
  1. Local proxy client listening on 127.0.0.1:\${LOCAL_PROXY_PORT}
     (Clash mixed-port, Surge enhanced mode, etc.)
  2. A config file with REMOTE_HOST and REMOTE_PORT
     (default: ./config.local; override with CONFIG_FILE=...)

After the tunnel is up, on the REMOTE host run:
  ~/bin/proxy-server.sh on --persist
EOF
}

check_local_proxy() {
  if ! (echo >/dev/tcp/127.0.0.1/"$LOCAL_PROXY_PORT") 2>/dev/null; then
    echo "ERROR: Local proxy not listening on 127.0.0.1:${LOCAL_PROXY_PORT}" >&2
    echo "       Start Clash (or your client) first, then retry." >&2
    exit 1
  fi
  echo "OK: Local proxy reachable at 127.0.0.1:${LOCAL_PROXY_PORT}"
}

build_ssh_cmd() {
  SSH_CMD=(
    ssh
    -CNg
    -R "${REMOTE_PROXY_PORT}:127.0.0.1:${LOCAL_PROXY_PORT}"
    -o "ServerAliveInterval=30"
    -o "ServerAliveCountMax=3"
    -o "ExitOnForwardFailure=yes"
    -o "TCPKeepAlive=yes"
    -o "ConnectTimeout=15"
    -p "$REMOTE_PORT"
  )
  if [[ -n "$IDENTITY_FILE" ]]; then
    # Expand ~ for convenience in config files
    local id="${IDENTITY_FILE/#\~/$HOME}"
    SSH_CMD+=(-i "$id" -o IdentitiesOnly=yes)
  fi
  SSH_CMD+=("${REMOTE_USER}@${REMOTE_HOST}")
}

# Reconnect loop. The relay in front of the remote sshd recycles idle TCP, so
# the tunnel dies on its own every so often; ServerAliveInterval only detects
# that, it does not restore the forward.
#
# Backoff matters because the remote port stays bound by the previous session
# until its server-side keepalive expires, and ExitOnForwardFailure makes us
# exit immediately while it does.
run_tunnel_loop() {
  local delay="$RETRY_MIN_DELAY"

  while :; do
    local started=$SECONDS
    "${SSH_CMD[@]}" || true
    local ran=$(( SECONDS - started ))

    if (( ran > 60 )); then
      delay="$RETRY_MIN_DELAY"
    fi
    echo "[$(date '+%F %T')] tunnel exited after ${ran}s; reconnecting in ${delay}s"
    sleep "$delay"
    delay=$(( delay * 2 ))
    (( delay > RETRY_MAX_DELAY )) && delay="$RETRY_MAX_DELAY"
  done
}

run_tunnel() {
  local bg="${1:-false}"
  local retry="${2:-true}"

  build_ssh_cmd

  echo "Tunnel: remote 127.0.0.1:${REMOTE_PROXY_PORT} -> local 127.0.0.1:${LOCAL_PROXY_PORT}"
  echo "SSH: ${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_PORT}"
  echo "Auto-reconnect: ${retry}"
  echo ""
  echo "Keep this terminal open (or use --background). On the remote host, run:"
  echo "  ./proxy-server.sh on"
  echo ""

  if [[ "$bg" == "true" ]]; then
    local log_file="$LOG_FILE"
    mkdir -p "$(dirname "$log_file")" 2>/dev/null || true
    if [[ "$retry" == "true" ]]; then
      ( trap '' HUP; run_tunnel_loop >>"$log_file" 2>&1 ) &
    else
      nohup "${SSH_CMD[@]}" >>"$log_file" 2>&1 &
    fi
    echo "Background tunnel started (pid $!). Log: $log_file"
  elif [[ "$retry" == "true" ]]; then
    run_tunnel_loop
  else
    exec "${SSH_CMD[@]}"
  fi
}

main() {
  local background=false
  local retry=true

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h|--help) usage; exit 0 ;;
      --background) background=true ;;
      --no-retry) retry=false ;;
      *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
    esac
    shift
  done

  if [[ -z "$REMOTE_HOST" || -z "$REMOTE_PORT" ]]; then
    echo "ERROR: Set REMOTE_HOST and REMOTE_PORT in $CONFIG_FILE" >&2
    exit 1
  fi

  check_local_proxy
  run_tunnel "$background" "$retry"
}

main "$@"
