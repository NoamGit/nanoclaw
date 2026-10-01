#!/usr/bin/env bash
# Cron wrapper for ops/mcp-health.py: Telegram alert when Gmail/Calendar/Drive stop working
# (e.g. expired/revoked Google connection in OneCLI). Silent when healthy.
# Alerts on first failure, repeats at most every 20h, and sends one "recovered" message.
set -u
NC="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
ALERT_ENV="${NANOCLAW_ALERT_ENV:-/home/nanoclaw/.config/nanoclaw/alert.env}"
STATE="$NC/logs/.mcp-health-state"   # "<last-alert-epoch>" while failing; absent when healthy
mkdir -p "$NC/logs"

alert() {
  echo "$(date '+%F %T') ALERT: $*"
  [ -r "$ALERT_ENV" ] || return 0
  ( . "$ALERT_ENV"
    [ -n "${TG_BOT_TOKEN:-}" ] && [ -n "${TG_CHAT_ID:-}" ] || exit 0
    curl -s -m 15 "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
      -d chat_id="$TG_CHAT_ID" --data-urlencode text="nanoclaw: $*" >/dev/null ) || true
}

out=$(python3 "$NC/ops/mcp-health.py" 2>&1); rc=$?
now=$(date +%s)

if [ "$rc" -eq 0 ]; then
  if [ -f "$STATE" ]; then rm -f "$STATE"; alert "Google services (Gmail/Calendar/Drive) are healthy again."; fi
  exit 0
fi

fails=$(printf '%s\n' "$out" | grep -E 'FAIL|could not' | cut -c1-300 | head -5)
last=$(cat "$STATE" 2>/dev/null || echo 0)
if [ $((now - last)) -ge $((20 * 3600)) ]; then
  echo "$now" > "$STATE"
  alert "Google health check FAILED (exit $rc). Reconnect Google in the OneCLI web UI, then run: python3 ops/mcp-health.py
$fails"
else
  echo "$(date '+%F %T') still failing (exit $rc), alert suppressed"
fi
exit "$rc"
