#!/bin/bash
# baz-watch — detect "NanoClaw is up but the agent can't answer" and alert on Telegram.
#   baz-watch.sh [--dry-run]     (cron: every 10 min; also: baz watch)
#
# Checks (read-only, never restarts anything):
#   auth   most recent Anthropic /v1/messages call seen by the OneCLI gateway (last 60 min) was 401/403
#          and no 200 followed  -> the OneCLI "Anthropic" secret is bad (revoked/invalid token)
#   stuck  a message has been in 'processing' for > STUCK_MIN minutes in any session
# Alerts once per new failure, repeats every REALERT_H hours while it persists, and sends one
# "recovered" message when it clears. Tunables (ops.env): STUCK_MIN=25 REALERT_H=6 AUTH_WINDOW_MIN=60
set -uo pipefail
. "$(dirname "$(readlink -f "$0")")/lib.sh"

DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1
STUCK_MIN="${STUCK_MIN:-25}"; REALERT_H="${REALERT_H:-6}"; AUTH_WINDOW_MIN="${AUTH_WINDOW_MIN:-60}"
STATE="$BACKUP_DIR/.baz-watch-state"      # lines: <kind> <first_seen_epoch> <last_alert_epoch>
GATEWAY_LOG_FILE="${GATEWAY_LOG_FILE:-}"  # test hook: read gateway lines from a file instead of docker

log() { echo "[$(date '+%F %T')] $*"; }
tg() {
  [ -r "$ALERT_ENV" ] || return 0
  # shellcheck disable=SC1090
  ( . "$ALERT_ENV"; [ -n "${TG_BOT_TOKEN:-}" ] && [ -n "${TG_CHAT_ID:-}" ] || exit 0
    curl -s -m 15 "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
      -d chat_id="$TG_CHAT_ID" --data-urlencode text="$1" >/dev/null || true )
}

problems=()   # "kind|message"

# ---- auth check -------------------------------------------------------------------------------
if [ -n "$GATEWAY_LOG_FILE" ]; then lines=$(grep 'v1/messages' "$GATEWAY_LOG_FILE" | tail -40)
else lines=$(docker logs -t --tail 600 onecli 2>&1 | grep 'v1/messages' | tail -40); fi
if [ -n "$lines" ]; then
  last=$(echo "$lines" | tail -1)
  ts=${last%% *}; st=$(echo "$last" | grep -o 'status=[0-9]*' | tail -1 | cut -d= -f2)
  age=$(( $(date +%s) - $(date -d "${ts%.*}Z" +%s 2>/dev/null || echo 0) ))
  if [ "$age" -le $(( AUTH_WINDOW_MIN * 60 )) ] && { [ "$st" = 401 ] || [ "$st" = 403 ]; }; then
    problems+=("auth|Baz can't answer: Anthropic calls are failing with HTTP $st (last ${age}s ago). The OneCLI 'Anthropic' secret is probably revoked/invalid — replace it (claude setup-token), then 'baz start'.")
  fi
else
  log "auth: no recent /v1/messages traffic seen (idle or log rotated) — not treated as a failure"
fi

# ---- stuck check ------------------------------------------------------------------------------
stuck=$(python3 - "$NANOCLAW_HOME/data/v2-sessions" "$STUCK_MIN" <<'PY'
import sqlite3, glob, sys, datetime
root, lim = sys.argv[1], int(sys.argv[2]); now = datetime.datetime.utcnow(); n = 0; worst = 0
for p in glob.glob(f"{root}/*/*/outbound.db"):
    try:
        o = sqlite3.connect(f"file:{p}?mode=ro", uri=True, timeout=5)
        for (t,) in o.execute("select status_changed from processing_ack where status='processing'"):
            d = datetime.datetime.fromisoformat(t.replace("Z", "").replace("T", " ").split(".")[0])
            m = (now - d).total_seconds() / 60
            if m > lim: n += 1; worst = max(worst, int(m))
    except Exception:
        pass
print(f"{n} {worst}")
PY
)
read -r sn sworst <<<"$stuck"
[ "${sn:-0}" -gt 0 ] && problems+=("stuck|$sn message(s) stuck in 'processing' for up to ${sworst} min (limit ${STUCK_MIN}). Baz may be hung — check 'baz logs' and the agent container log.")

# ---- state machine: alert on new, re-alert on persistence, announce recovery -------------------
now=$(date +%s); touch "$STATE" 2>/dev/null
declare -A first last
while read -r k f l; do [ -n "${k:-}" ] && { first[$k]=$f; last[$k]=$l; }; done < "$STATE"
newstate=""; active=" "
for pr in "${problems[@]:-}"; do
  [ -n "$pr" ] || continue
  kind=${pr%%|*}; msg=${pr#*|}; active+="$kind "
  f=${first[$kind]:-$now}; l=${last[$kind]:-0}
  if [ "$l" -eq 0 ] || [ $(( now - l )) -ge $(( REALERT_H * 3600 )) ]; then
    log "ALERT[$kind]: $msg"; [ $DRY -eq 1 ] || tg "baz-watch: $msg"; l=$now
  else log "still failing [$kind] (alert already sent $(( (now - l) / 60 )) min ago)"; fi
  newstate+="$kind $f $l"$'\n'
done
for kind in "${!first[@]}"; do
  case "$active" in *" $kind "*) ;; *)
    log "RECOVERED[$kind] after $(( (now - first[$kind]) / 60 )) min"
    [ $DRY -eq 1 ] || tg "baz-watch: '$kind' problem cleared after $(( (now - first[$kind]) / 60 )) min — Baz looks healthy again." ;;
  esac
done
[ $DRY -eq 1 ] || printf '%s' "$newstate" > "$STATE"
[ ${#problems[@]} -eq 0 ] && log "ok: auth fine, nothing stuck"
exit 0
