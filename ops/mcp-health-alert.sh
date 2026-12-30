#!/usr/bin/env bash
# Cron wrapper for ops/mcp-health.py: Telegram alert when Gmail/Calendar/Drive stop working
# (e.g. expired/revoked Google connection in OneCLI). Silent when healthy.
# Alerts on first failure, repeats at most every 20h, and sends one "recovered" message.
set -u
NC="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
ALERT_ENV="${NANOCLAW_ALERT_ENV:-/home/nanoclaw/.config/nanoclaw/alert.env}"
STATE="$NC/logs/.mcp-health-state"   # "<last-alert-epoch>" while failing; absent when healthy
FLAKE_STATE="$NC/logs/.mcp-health-flake"   # per-service consecutive failing runs ("<svc> <n>")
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
  rm -f "$FLAKE_STATE"
  if [ -f "$STATE" ]; then rm -f "$STATE"; alert "Google services (Gmail/Calendar/Drive) are healthy again."; fi
  exit 0
fi

# Almost every failure here is transient: OneCLI token-expiry 401s / "Invalid Credentials", the
# scope-403 flake (Calendar and Drive both match www.googleapis.com and the gateway sometimes injects
# the wrong bearer), and gateway blips (socket hang up, timeouts). Real problems (revoked or expired
# connection, disabled API, OneCLI down) stay broken. So for ANY failure:
#   1. re-probe each failing service up to RETRIES times, RETRY_GAP apart; any pass = transient, drop it;
#   2. count consecutive runs a service is still failing after retries (per service);
#   3. alert only when a service has failed ALERT_RUNS runs in a row (hourly cron => ~3h).
RETRIES=3; RETRY_GAP=60; ALERT_RUNS=3
if [ "$rc" -eq 2 ]; then failing="probe"
else failing=$(printf '%s\n' "$out" | awk '$1=="[mcp-health]" && / FAIL/ {print $2}' | sort -u | tr '\n' ' '); fi
still=""
for svc in $failing; do
  ok=0
  if [ "$svc" != "probe" ]; then
    for i in $(seq 1 "$RETRIES"); do
      sleep "$RETRY_GAP"
      if python3 "$NC/ops/mcp-health.py" --only "$svc" >/dev/null 2>&1; then ok=$i; break; fi
    done
    echo "$(date '+%F %T') $svc failed: retry $([ "$ok" -gt 0 ] && echo "passed on attempt $ok (transient)" || echo "failed all $RETRIES attempts")"
  fi
  [ "$ok" -eq 0 ] && still="$still $svc"
done
prev=$(cat "$FLAKE_STATE" 2>/dev/null || true)   # lines "<svc> <consecutive failing runs>"
: > "$FLAKE_STATE.new"; persistent=""
for svc in $still; do
  n=$(( $(printf '%s\n' "$prev" | awk -v s="$svc" '$1==s{print $2}') + 1 ))
  echo "$svc $n" >> "$FLAKE_STATE.new"
  [ "$n" -ge "$ALERT_RUNS" ] && persistent="$persistent $svc"
done
mv "$FLAKE_STATE.new" "$FLAKE_STATE"; [ -s "$FLAKE_STATE" ] || rm -f "$FLAKE_STATE"
if [ -z "$persistent" ]; then
  echo "$(date '+%F %T') failure not persistent (still failing after retries:${still:- none}; alert at $ALERT_RUNS consecutive runs) — not alerting"
  exit 0
fi
out=$(printf '%s\n' "$out" | grep -E "^\[mcp-health\] +($(echo $persistent | tr ' ' '|')) |cannot run" || printf '%s\n' "$out")

fails=$(printf '%s\n' "$out" | grep -E 'FAIL|could not|cannot run' | cut -c1-300 | head -5)
last=$(cat "$STATE" 2>/dev/null || echo 0)
if [ $((now - last)) -ge $((20 * 3600)) ]; then
  echo "$now" > "$STATE"
  alert "Google health check FAILED (exit $rc). Reconnect Google in the OneCLI web UI, then run: python3 ops/mcp-health.py
$fails"
else
  echo "$(date '+%F %T') still failing (exit $rc), alert suppressed"
fi
exit "$rc"
