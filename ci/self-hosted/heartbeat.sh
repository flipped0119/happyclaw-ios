#!/bin/bash
# Heartbeat for the self-hosted Mac runner. Run every 30 s by a LaunchAgent on the Mac.
#
# Reads the runner's status from the GitHub API with the Mac user's own `gh` login and checks
# that the local runner process is alive, then writes the repository variable HC_MINI_RUNNER as
# {"online":bool,"busy":bool,"ts":<unix seconds>} when the value changed or at least once a
# minute. `.github/workflows/pick-runner.yml` reads that variable, so the workflows need no
# token: the GitHub login never leaves the Mac.
#
# GitHub API use: one GET per run (120/h) plus at most one variable write per minute.
set -uo pipefail

REPO="${HC_HEARTBEAT_REPO:-flipped0119/happyclaw-apple}"
RUNNER_NAME="${HC_HEARTBEAT_RUNNER_NAME:-flippedmini-hc-apple}"
RUNNER_DIR="${HC_HEARTBEAT_RUNNER_DIR:-$HOME/actions-runner-happyclaw-apple}"
VARIABLE="${HC_HEARTBEAT_VARIABLE:-HC_MINI_RUNNER}"
STATE_FILE="${HC_HEARTBEAT_STATE:-$RUNNER_DIR/.heartbeat-state}"
LOG_FILE="${HC_HEARTBEAT_LOG:-$HOME/Library/Logs/hc-apple-runner-heartbeat.log}"
REFRESH_SECONDS="${HC_HEARTBEAT_REFRESH:-55}"
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

log() {
  # Keep the log small: rotate once it passes 1 MB.
  if [ -f "$LOG_FILE" ] && [ "$(stat -f %z "$LOG_FILE" 2>/dev/null || echo 0)" -gt 1048576 ]; then
    mv -f "$LOG_FILE" "$LOG_FILE.1"
  fi
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG_FILE"
}

# Only one heartbeat at a time (a slow API call must not overlap the next run).
LOCK_DIR="$RUNNER_DIR/.heartbeat.lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  if [ -n "$(find "$LOCK_DIR" -maxdepth 0 -mmin +2 2>/dev/null)" ]; then
    rm -rf "$LOCK_DIR"; mkdir "$LOCK_DIR" 2>/dev/null || exit 0
  else
    exit 0
  fi
fi
trap 'rm -rf "$LOCK_DIR"' EXIT

local_alive=false
if pgrep -f "$RUNNER_DIR/bin/Runner.Listener" >/dev/null 2>&1; then
  local_alive=true
fi

api_status=""
if body="$(gh api "repos/$REPO/actions/runners?per_page=100" 2>&1)"; then
  api_status="$(jq -r --arg n "$RUNNER_NAME" \
    '[.runners[]? | select(.name == $n)] | if length == 0 then "missing" else (.[0] | "\(.status) \(.busy)") end' \
    <<< "$body" 2>/dev/null || true)"
fi

online=false
busy=false
case "$api_status" in
  "online true") online=$local_alive; busy=true ;;
  "online false") online=$local_alive ;;
  "offline "*|missing) online=false ;;
  *)
    # API unavailable: report offline only when the local process is gone, otherwise write
    # nothing and let the variable go stale (the picker then falls back to GitHub-hosted).
    if [ "$local_alive" = true ]; then
      log "runner status unavailable from the API; not updating"
      exit 0
    fi
    ;;
esac

now="$(date +%s)"
prev_online="" prev_busy="" prev_ts=0
if [ -f "$STATE_FILE" ]; then
  read -r prev_online prev_busy prev_ts < "$STATE_FILE" || true
fi
case "$prev_ts" in ''|*[!0-9]*) prev_ts=0 ;; esac

if [ "$online" = "$prev_online" ] && [ "$busy" = "$prev_busy" ] && [ $((now - prev_ts)) -lt "$REFRESH_SECONDS" ]; then
  exit 0
fi

value="{\"online\":$online,\"busy\":$busy,\"ts\":$now}"
if gh variable set "$VARIABLE" --repo "$REPO" --body "$value" >/dev/null 2>&1; then
  printf '%s %s %s\n' "$online" "$busy" "$now" > "$STATE_FILE"
  if [ "$online" != "$prev_online" ] || [ "$busy" != "$prev_busy" ]; then
    log "online=$online busy=$busy (api=${api_status:-error} local=$local_alive)"
  fi
else
  log "failed to write $VARIABLE"
fi
exit 0
