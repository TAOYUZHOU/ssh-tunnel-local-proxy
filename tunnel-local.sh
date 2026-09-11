#!/usr/bin/env bash
# Run on YOUR LOCAL machine (where Clash / mixed-port proxy is running).
# Forwards local proxy port to a remote host via SSH reverse tunnel (-R).
#
# Usage:
#   cp config.example config.local   # edit REMOTE_HOST / REMOTE_PORT
#   ./tunnel-local.sh
#   ./tunnel-local.sh --background   # run in background (nohup)
#   ./tunnel-local.sh --no-retry     # single attempt, exit when the tunnel drops
#
# The reconnecting mode also rotates a healthy SSH process periodically. This
# bounds the lifetime of reverse-forwarding channels so a client-side socket
# leak cannot accumulate until the SSH process hits its fd limit.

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
SSH_HOST="${SSH_HOST:-}"
IDENTITY_FILE="${IDENTITY_FILE:-}"
LOCAL_PROXY_PORT="${LOCAL_PROXY_PORT:-7890}"
REMOTE_PROXY_PORT="${REMOTE_PROXY_PORT:-7890}"
RETRY_MIN_DELAY="${RETRY_MIN_DELAY:-5}"
RETRY_MAX_DELAY="${RETRY_MAX_DELAY:-60}"
TUNNEL_MAX_AGE_SECONDS="${TUNNEL_MAX_AGE_SECONDS:-21600}"
TUNNEL_POLL_INTERVAL_SECONDS="${TUNNEL_POLL_INTERVAL_SECONDS:-30}"
TUNNEL_SHUTDOWN_TIMEOUT_SECONDS="${TUNNEL_SHUTDOWN_TIMEOUT_SECONDS:-10}"
LOG_FILE="${LOG_FILE:-$SCRIPT_DIR/tunnel-local.log}"

usage() {
  cat <<EOF
Usage: CONFIG_FILE=./config.labwise.local $0 [--background] [--no-retry]

Options:
  --background   Detach with nohup, logging to LOG_FILE (or tunnel-local.log)
  --no-retry     Do not auto-reconnect; exit as soon as the tunnel drops

Environment / config.local keys:
  SSH_HOST (optional ~/.ssh/config alias; takes precedence over host/port)
  REMOTE_HOST REMOTE_PORT REMOTE_USER IDENTITY_FILE
  LOCAL_PROXY_PORT REMOTE_PROXY_PORT LOG_FILE
  RETRY_MIN_DELAY RETRY_MAX_DELAY TUNNEL_MAX_AGE_SECONDS
  TUNNEL_POLL_INTERVAL_SECONDS TUNNEL_SHUTDOWN_TIMEOUT_SECONDS

Prerequisites:
  1. Local proxy client listening on 127.0.0.1:\${LOCAL_PROXY_PORT}
     (Clash mixed-port, Surge enhanced mode, etc.)
  2. A config file with SSH_HOST, or REMOTE_HOST and REMOTE_PORT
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
  )
  if [[ -n "$IDENTITY_FILE" ]]; then
    # Expand ~ for convenience in config files
    local id="${IDENTITY_FILE/#\~/$HOME}"
    SSH_CMD+=(-i "$id" -o IdentitiesOnly=yes)
  fi
  if [[ -n "$SSH_HOST" ]]; then
    SSH_CMD+=("$SSH_HOST")
  else
    SSH_CMD+=(-p "$REMOTE_PORT" "${REMOTE_USER}@${REMOTE_HOST}")
  fi
}

# Return true while a child process exists and is not a zombie. The explicit
# zombie check keeps a fast-failing ssh from delaying the reconnect loop for a
# full poll interval.
process_is_running() {
  local pid="$1"
  local stat
  stat="$(ps -p "$pid" -o stat= 2>/dev/null | tr -d '[:space:]')"
  [[ -n "$stat" && "$stat" != Z* ]]
}

stop_tunnel_process() {
  local pid="$1"
  local deadline

  kill -TERM "$pid" 2>/dev/null || true
  deadline=$((SECONDS + TUNNEL_SHUTDOWN_TIMEOUT_SECONDS))
  while process_is_running "$pid" && (( SECONDS < deadline )); do
    sleep 1
  done

  if process_is_running "$pid"; then
    echo "[$(date '+%F %T')] SSH did not exit after ${TUNNEL_SHUTDOWN_TIMEOUT_SECONDS}s; sending KILL"
    kill -KILL "$pid" 2>/dev/null || true
  fi
}

# Run one SSH session, rotating it after TUNNEL_MAX_AGE_SECONDS even when the
# keepalive channel is healthy. This is a guardrail against leaked reverse
# forwarding channels. Set the value to 0 to disable scheduled rotation.
run_tunnel_once() {
  local started=$SECONDS
  local tunnel_pid

  "${SSH_CMD[@]}" &
  tunnel_pid=$!

  while process_is_running "$tunnel_pid"; do
    if (( TUNNEL_MAX_AGE_SECONDS > 0 && SECONDS - started >= TUNNEL_MAX_AGE_SECONDS )); then
      echo "[$(date '+%F %T')] scheduled tunnel rotation after ${TUNNEL_MAX_AGE_SECONDS}s"
      stop_tunnel_process "$tunnel_pid"
      wait "$tunnel_pid" 2>/dev/null || true
      return 0
    fi
    sleep "$TUNNEL_POLL_INTERVAL_SECONDS"
  done

  wait "$tunnel_pid"
}

# Reconnect loop. The relay in front of the remote sshd recycles idle TCP, so
# the tunnel may die on its own; ServerAliveInterval only detects that, it does
# not restore the forward.
#
# Backoff matters because the remote port stays bound by the previous session
# until its server-side keepalive expires, and ExitOnForwardFailure makes us
# exit immediately while it does.
run_tunnel_loop() {
  local delay="$RETRY_MIN_DELAY"

  while :; do
    local started=$SECONDS
    local rc=0
    run_tunnel_once || rc=$?
    local ran=$(( SECONDS - started ))

    if (( ran > 60 )); then
      delay="$RETRY_MIN_DELAY"
    fi
    if (( rc == 0 && TUNNEL_MAX_AGE_SECONDS > 0 && ran >= TUNNEL_MAX_AGE_SECONDS )); then
      echo "[$(date '+%F %T')] tunnel rotated after ${ran}s; reconnecting in ${delay}s"
    else
      echo "[$(date '+%F %T')] tunnel exited after ${ran}s (status ${rc}); reconnecting in ${delay}s"
    fi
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

  if [[ -z "$SSH_HOST" && ( -z "$REMOTE_HOST" || -z "$REMOTE_PORT" ) ]]; then
    echo "ERROR: Set SSH_HOST, or REMOTE_HOST and REMOTE_PORT, in $CONFIG_FILE" >&2
    exit 1
  fi

  check_local_proxy
  run_tunnel "$background" "$retry"
}

main "$@"
