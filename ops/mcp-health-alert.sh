#!/usr/bin/env bash
# Cron wrapper for ops/mcp-health.py: Telegram alert when Gmail/Calendar/Drive stop working
# (e.g. expired/revoked Google connection in OneCLI). Silent when healthy.
# Alerts on first failure, repeats at most every 20h, and sends one "recovered" message.
set -u
NC="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
ALERT_ENV="${NANOCLAW_ALERT_ENV:-/home/nanoclaw/.config/nanoclaw/alert.env}"
STATE="$NC/logs/.mcp-health-state"   # "<last-alert-epoch>" while failing; absent when healthy
FLAKE_STATE="$NC/logs/.mcp-health-flake"   # consecutive runs failing only with the OneCLI scope-403 flake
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

# Known OneCLI quirk (see README): Calendar and Drive are separate connections that both match
# www.googleapis.com; the gateway sometimes injects the wrong bearer, giving a spurious 403
# insufficientPermissions while the agents' real calls work. A real scope problem fails EVERY probe;
# the flake does not. So for that error alone, re-probe the failing services a few times: any pass
# means flake (no alert). If all attempts fail, alert only on the 2nd consecutive run (~2h at hourly
# cadence). Any other failure (401, invalid credentials, server exited, OneCLI down) alerts at once.
RETRIES=4; RETRY_GAP=60; SOFT_RUNS=2
soft_now=$(printf '%s\n' "$out" | grep -E 'FAIL.*\(insufficientPermissions\)' | awk '{print $2}' | sort -u | tr '\n' ' ')
hard=$(printf '%s\n' "$out" | grep -E 'FAIL|could not' | grep -vE 'FAIL.*\(insufficientPermissions\)' | head -5)
if [ -n "$soft_now" ] && [ -z "$hard" ] && [ "$rc" -ne 2 ]; then
  still=""
  for svc in $soft_now; do
    ok=0
    for i in $(seq 1 "$RETRIES"); do
      sleep "$RETRY_GAP"
      if python3 "$NC/ops/mcp-health.py" --only "$svc" >/dev/null 2>&1; then ok=$i; break; fi
    done
    echo "$(date '+%F %T') scope-403 on $svc: retry result: $([ "$ok" -gt 0 ] && echo "passed on attempt $ok" || echo "failed all $RETRIES attempts")"
    [ "$ok" -eq 0 ] && still="$still $svc"
  done
  if [ -z "$still" ]; then rm -f "$FLAKE_STATE"; echo "$(date '+%F %T') scope-403 was a flake — not alerting"; exit 0; fi
  soft_runs=$(( $(cat "$FLAKE_STATE" 2>/dev/null || echo 0) + 1 ))
  echo "$soft_runs" > "$FLAKE_STATE"
  if [ "$soft_runs" -lt "$SOFT_RUNS" ]; then
    echo "$(date '+%F %T') scope-403 persisted through retries on:$still (run $soft_runs/$SOFT_RUNS) — not alerting yet"
    exit 0
  fi
else
  rm -f "$FLAKE_STATE"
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
