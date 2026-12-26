#!/usr/bin/env bash
# vpn-watchdog.sh - check that the VPN-routed app container exits through the VPN
# Stops the app if its public IP matches the host WAN IP. Other VPN faults
# get one wait cycle, then a restart, up to MAX_HEALS_PER_WINDOW in the window.
# Usage: vpn-watchdog.sh [--dry-run]
# Log:   /var/log/vpn-watchdog.log (override with LOG_FILE)
# State: /var/lib/linux-server-watchdogs/ (override with STATE_DIR)
# Requires: bash, docker, curl or wget (on host and inside containers)
#
# Edit VPN_CONTAINER and APP_CONTAINER (or set them in the environment) to
# match the containers on this host before you schedule the script.

set -u

# === Configuration ===
# gluetun is a generic Docker VPN client container. Change it if yours differs.
VPN_CONTAINER="${VPN_CONTAINER:-gluetun}"
# Placeholder name for the app that must send traffic through the VPN container.
APP_CONTAINER="${APP_CONTAINER:-app}"
LOG_FILE="${LOG_FILE:-/var/log/vpn-watchdog.log}"
STATE_DIR="${STATE_DIR:-/var/lib/linux-server-watchdogs}"   # lock, state, and heartbeat files (persistent, survives reboots)
mkdir -p "$STATE_DIR" 2>/dev/null || STATE_DIR=/tmp   # fall back to /tmp only if the state directory cannot be created
STATE_FILE="$STATE_DIR/vpn-watchdog.state"
LOCK_FILE="$STATE_DIR/vpn-watchdog.lock"
MAX_HEALS_PER_WINDOW="${MAX_HEALS_PER_WINDOW:-3}"
HEAL_WINDOW_SECS="${HEAL_WINDOW_SECS:-21600}" # 6 hours
DRY_RUN="${1:-}"

# Alerts. Healthy OK / DRY-RUN lines stay silent. Webhook is optional.
ALERT_STDERR="${ALERT_STDERR:-true}"
WEBHOOK_URL="${WEBHOOK_URL:-}"

# Heartbeat. One "OK: heartbeat" line per interval proves this watchdog still runs.
# A log with no recent heartbeat means cron or the script is broken. 0 disables it.
HEARTBEAT_HOURS="${HEARTBEAT_HOURS:-24}"
HEARTBEAT_FILE="$STATE_DIR/vpn-watchdog.heartbeat"

# Services that return the caller's public IPv4 address as plain text (space separated, tried in order).
IP_CHECK_URLS="${IP_CHECK_URLS:-https://api.ipify.org https://ifconfig.me/ip}"

if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK_FILE"
  flock -n 9 || exit 0
fi

json_escape() {
  local s="$1"
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  printf '%s' "$s"
}

notify_alert() {
  local line="$1"
  local host script msg payload
  if [ "$ALERT_STDERR" = "true" ]; then
    echo "$line" >&2
  fi
  [ -n "$WEBHOOK_URL" ] || return 0
  command -v curl >/dev/null 2>&1 || return 0
  host=$(hostname 2>/dev/null || printf '%s' "unknown")
  script=$(basename "$0")
  msg="[${host}] ${script}: ${line}"
  case "$WEBHOOK_URL" in
    *discord.com/api/webhooks/*|*discordapp.com/api/webhooks/*)
      payload=$(printf '{"content":"%s"}' "$(json_escape "$msg")")
      curl -fsS --max-time 10 -H 'Content-Type: application/json' -d "$payload" "$WEBHOOK_URL" >/dev/null 2>&1 || true
      ;;
    *hooks.slack.com/*)
      payload=$(printf '{"text":"%s"}' "$(json_escape "$msg")")
      curl -fsS --max-time 10 -H 'Content-Type: application/json' -d "$payload" "$WEBHOOK_URL" >/dev/null 2>&1 || true
      ;;
    *)
      curl -fsS --max-time 10 -d "$msg" "$WEBHOOK_URL" >/dev/null 2>&1 || true
      ;;
  esac
}

log() {
  local text="$*"
  local line
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
  line="$(date '+%Y-%m-%d %H:%M:%S %Z') ${text}"
  echo "$line" >> "$LOG_FILE"
  if [ "$DRY_RUN" = "--dry-run" ]; then
    echo "$text"
    return
  fi
  case "$text" in
    OK:*|DRY-RUN*) return ;;
  esac
  notify_alert "$line"
}

# Writes one "OK: heartbeat (...)" line per HEARTBEAT_HOURS (10 minute grace for cron jitter).
# OK lines are never sent as alerts. In dry-run it only reports that a heartbeat is due.
heartbeat() {
  local detail="$1" now last=0 interval
  [[ "$HEARTBEAT_HOURS" =~ ^[0-9]+$ ]] && [ "$HEARTBEAT_HOURS" -gt 0 ] || return 0
  if [ "$DRY_RUN" = "--dry-run" ]; then
    log "DRY-RUN heartbeat (every ${HEARTBEAT_HOURS}h): $detail"
    return 0
  fi
  now=$(date +%s)
  [ -f "$HEARTBEAT_FILE" ] && last=$(stat -c %Y "$HEARTBEAT_FILE" 2>/dev/null || echo 0)
  interval=$((HEARTBEAT_HOURS * 3600 - 600))
  if [ $((now - last)) -ge "$interval" ]; then
    log "OK: heartbeat ($detail)"
    : > "$HEARTBEAT_FILE" 2>/dev/null || true
  fi
}

if [ -f "$LOG_FILE" ] && [ "$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)" -gt 524288 ]; then
  mv -f "$LOG_FILE" "${LOG_FILE}.old"
fi

fetch_host_ip() {
  local ip="" url
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    return 1
  fi
  for url in $IP_CHECK_URLS; do
    if command -v curl >/dev/null 2>&1; then
      ip=$(curl -fsS --max-time 6 "$url" 2>/dev/null | tr -d '[:space:]')
    else
      ip=$(wget -qO- -T 6 "$url" 2>/dev/null | tr -d '[:space:]')
    fi
    if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "$ip"
      return 0
    fi
  done
  return 1
}

fetch_container_ip() {
  local cname="$1"
  local ip="" url
  for url in $IP_CHECK_URLS; do
    ip=$(docker exec "$cname" sh -c "curl -fsS --max-time 6 '$url' 2>/dev/null || wget -qO- -T 6 '$url' 2>/dev/null" 2>/dev/null | tr -d '[:space:]')
    if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "$ip"
      return 0
    fi
  done
  return 1
}

STRIKES=0
HEAL_COUNT=0
WINDOW_START=0
HOLD=0
# Parse assignments only. Never source the file: it lives in STATE_DIR and this script runs as root.
if [ -f "$STATE_FILE" ]; then
  while IFS='=' read -r key value; do
    case "$key" in
      STRIKES)
        [[ "$value" =~ ^[0-9]+$ ]] && STRIKES=$((10#$value))
        ;;
      HEAL_COUNT)
        [[ "$value" =~ ^[0-9]+$ ]] && HEAL_COUNT=$((10#$value))
        ;;
      WINDOW_START)
        [[ "$value" =~ ^[0-9]+$ ]] && WINDOW_START=$((10#$value))
        ;;
      HOLD)
        [[ "$value" =~ ^[01]$ ]] && HOLD=$((10#$value))
        ;;
    esac
  done < "$STATE_FILE"
fi

save_state() {
  [ "$DRY_RUN" = "--dry-run" ] && return 0   # a dry run must never change state
  cat > "$STATE_FILE" <<STATEEOF
STRIKES=$STRIKES
HEAL_COUNT=$HEAL_COUNT
WINDOW_START=$WINDOW_START
HOLD=$HOLD
STATEEOF
}

NOW=$(date +%s)
if [ "$WINDOW_START" -eq 0 ] || [ $((NOW - WINDOW_START)) -ge "$HEAL_WINDOW_SECS" ]; then
  WINDOW_START="$NOW"
  HEAL_COUNT=0
fi

VPN_RUNNING=$(docker inspect -f '{{.State.Running}}' "$VPN_CONTAINER" 2>/dev/null || echo "missing")
APP_RUNNING=$(docker inspect -f '{{.State.Running}}' "$APP_CONTAINER" 2>/dev/null || echo "missing")

APP_STATUS=$(docker inspect -f '{{.State.Status}}' "$APP_CONTAINER" 2>/dev/null || echo "missing")

# Recover a dependent container left in Created or Exited.
# Example: a heal recreates the app container while the VPN container is still unhealthy
# (WAN/ISP outage). Compose then refuses to start the app ("dependency failed to start:
# VPN container is unhealthy") and leaves it in Created. Nothing starts it after the VPN
# recovers, and the checks below skip any app that is not running.
# Only start it once the VPN container is running and healthy (or has no healthcheck),
# so a real WAN/VPN outage never causes repeated start attempts. Starts share the
# heal budget (MAX_HEALS_PER_WINDOW) to avoid thrashing.
if [ "$APP_STATUS" = "created" ] || [ "$APP_STATUS" = "exited" ]; then
  VPN_HEALTH=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$VPN_CONTAINER" 2>/dev/null || echo "missing")
  if [ "$HOLD" -eq 1 ]; then
    if [ "$DRY_RUN" = "--dry-run" ]; then
      log "DRY-RUN INFO: $APP_CONTAINER is $APP_STATUS but was stopped by this watchdog (leak or heal limit); leaving it stopped"
    fi
    heartbeat "$APP_CONTAINER $APP_STATUS; held stopped by watchdog"
  elif [ "$VPN_RUNNING" = "true" ] && { [ "$VPN_HEALTH" = "healthy" ] || [ "$VPN_HEALTH" = "none" ]; }; then
    if [ "$HEAL_COUNT" -ge "$MAX_HEALS_PER_WINDOW" ]; then
      log "ERROR: $APP_CONTAINER is $APP_STATUS while $VPN_CONTAINER is healthy, but reached max $MAX_HEALS_PER_WINDOW heals in $((HEAL_WINDOW_SECS/3600))h - not starting it again"
      heartbeat "$APP_CONTAINER $APP_STATUS; start limit reached"
      exit 0
    fi
    if [ "$DRY_RUN" = "--dry-run" ]; then
      log "DRY-RUN ACTION: $APP_CONTAINER is $APP_STATUS and $VPN_CONTAINER is running/$VPN_HEALTH - would start $APP_CONTAINER"
      exit 0
    fi
    HEAL_COUNT=$((HEAL_COUNT + 1))
    save_state
    log "ACTION (heal $HEAL_COUNT/$MAX_HEALS_PER_WINDOW): $APP_CONTAINER is $APP_STATUS while $VPN_CONTAINER is running/$VPN_HEALTH - starting $APP_CONTAINER"
    if docker start "$APP_CONTAINER" >> "$LOG_FILE" 2>&1; then
      sleep 5
      APP_STATUS=$(docker inspect -f '{{.State.Status}}' "$APP_CONTAINER" 2>/dev/null || echo "missing")
      log "OK: start requested for $APP_CONTAINER; current state=$APP_STATUS"
    else
      log "ERROR: docker start $APP_CONTAINER failed (state was $APP_STATUS)"
    fi
  else
    if [ "$DRY_RUN" = "--dry-run" ]; then
      log "DRY-RUN INFO: $APP_CONTAINER is $APP_STATUS but $VPN_CONTAINER is not healthy (running=$VPN_RUNNING health=$VPN_HEALTH); waiting"
    fi
    heartbeat "$APP_CONTAINER $APP_STATUS; $VPN_CONTAINER running=$VPN_RUNNING health=$VPN_HEALTH; waiting"
  fi
  exit 0
fi

if [ "$APP_RUNNING" != "true" ]; then
  if [ "$DRY_RUN" = "--dry-run" ]; then
    log "DRY-RUN INFO: $APP_CONTAINER is not running (state=$APP_STATUS); nothing to guard"
  fi
  heartbeat "$APP_CONTAINER not running (state=$APP_STATUS); nothing to guard"
  exit 0
fi

VPN_HEALTH=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$VPN_CONTAINER" 2>/dev/null || echo "missing")
VPN_ID=$(docker inspect -f '{{.Id}}' "$VPN_CONTAINER" 2>/dev/null || echo "")
APP_NETMODE=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$APP_CONTAINER" 2>/dev/null || echo "")
COMPOSE_DIR=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$APP_CONTAINER" 2>/dev/null || echo "")
COMPOSE_PROJECT=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$APP_CONTAINER" 2>/dev/null || echo "")
VPN_SERVICE=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$VPN_CONTAINER" 2>/dev/null || echo "$VPN_CONTAINER")
APP_SERVICE=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$APP_CONTAINER" 2>/dev/null || echo "$APP_CONTAINER")

HOST_IP=$(fetch_host_ip || echo "")
VPN_IP=$([ "$VPN_RUNNING" = "true" ] && fetch_container_ip "$VPN_CONTAINER" || echo "")
APP_IP=$(fetch_container_ip "$APP_CONTAINER" || echo "")

if [ -n "$HOST_IP" ] && [ -n "$APP_IP" ] && [ "$APP_IP" = "$HOST_IP" ]; then
  log "CRITICAL: VPN LEAK DETECTED! $APP_CONTAINER egress IP ($APP_IP) matches host WAN IP ($HOST_IP) - stopping $APP_CONTAINER immediately"
  if [ "$DRY_RUN" != "--dry-run" ]; then
    docker stop -t 15 "$APP_CONTAINER" >> "$LOG_FILE" 2>&1 || true
    HOLD=1   # do not auto-start an app this watchdog stopped on purpose
  fi
  STRIKES=0
  save_state
  exit 1
fi

PROBLEMS=()
if [ "$VPN_RUNNING" != "true" ]; then
  PROBLEMS+=("$VPN_CONTAINER not running")
elif [ "$VPN_HEALTH" = "unhealthy" ]; then
  PROBLEMS+=("$VPN_CONTAINER unhealthy")
fi

if [[ "$APP_NETMODE" == container:* ]]; then
  ATTACHED_TARGET="${APP_NETMODE#container:}"
  # Docker records either the name, the full id, or a short id prefix.
  same_netns=0
  if [ -n "$ATTACHED_TARGET" ] && [ "$ATTACHED_TARGET" = "$VPN_CONTAINER" ]; then
    same_netns=1
  elif [ -n "$ATTACHED_TARGET" ] && [ -n "$VPN_ID" ] && [[ "$VPN_ID" == "$ATTACHED_TARGET"* ]]; then
    same_netns=1
  fi
  if [ "$same_netns" -eq 0 ]; then
    PROBLEMS+=("$APP_CONTAINER attached to stale netns ($ATTACHED_TARGET != current $VPN_CONTAINER)")
  fi
fi

if [ -z "$VPN_IP" ]; then
  PROBLEMS+=("$VPN_CONTAINER has no egress IP")
fi
if [ -z "$APP_IP" ]; then
  PROBLEMS+=("$APP_CONTAINER has no egress IP")
elif [ -n "$VPN_IP" ] && [ "$APP_IP" != "$VPN_IP" ]; then
  PROBLEMS+=("IP mismatch ($APP_CONTAINER=$APP_IP vs $VPN_CONTAINER=$VPN_IP)")
fi

if [ "$HOLD" -ne 0 ]; then
  HOLD=0   # app is running and healthy again
fi

if [ "${#PROBLEMS[@]}" -eq 0 ]; then
  if [ "$STRIKES" -gt 0 ]; then
    log "OK: VPN stack recovered ($VPN_CONTAINER=$VPN_IP $APP_CONTAINER=$APP_IP); resetting strikes"
  elif [ "$DRY_RUN" = "--dry-run" ]; then
    log "DRY-RUN OK: $VPN_CONTAINER=$VPN_IP ($VPN_HEALTH), $APP_CONTAINER=$APP_IP, host=$HOST_IP (no leak)"
  fi
  if [ -n "$HOST_IP" ]; then LEAK_NOTE="leak check ok"; else LEAK_NOTE="leak check SKIPPED, host IP unavailable"; fi
  heartbeat "$VPN_CONTAINER $VPN_HEALTH, $APP_CONTAINER egress matches the VPN, $LEAK_NOTE"
  STRIKES=0
  save_state
  exit 0
fi

STRIKES=$((STRIKES + 1))
PROB_STR="${PROBLEMS[*]}"

if [ "$STRIKES" -lt 2 ]; then
  log "WARN (strike 1/2): VPN stack issue detected ($PROB_STR) - waiting one cycle before healing"
  save_state
  exit 0
fi

if [ "$HEAL_COUNT" -ge "$MAX_HEALS_PER_WINDOW" ]; then
  log "ERROR: VPN stack still degraded ($PROB_STR) but reached max $MAX_HEALS_PER_WINDOW heals in $((HEAL_WINDOW_SECS/3600))h - stopping $APP_CONTAINER for safety"
  if [ "$DRY_RUN" != "--dry-run" ]; then
    docker stop -t 15 "$APP_CONTAINER" >> "$LOG_FILE" 2>&1 || true
    HOLD=1   # do not auto-start an app this watchdog stopped on purpose
  fi
  STRIKES=0
  save_state
  exit 1
fi

HEAL_COUNT=$((HEAL_COUNT + 1))
STRIKES=0
save_state
log "ACTION (heal $HEAL_COUNT/$MAX_HEALS_PER_WINDOW): sustained VPN issue ($PROB_STR) - healing stack"

if [ "$DRY_RUN" != "--dry-run" ]; then
  if [ -n "$COMPOSE_DIR" ] && [ -d "$COMPOSE_DIR" ] && docker compose version >/dev/null 2>&1; then
    (cd "$COMPOSE_DIR" && docker compose ${COMPOSE_PROJECT:+-p "$COMPOSE_PROJECT"} restart "$VPN_SERVICE" && sleep 10 && docker compose ${COMPOSE_PROJECT:+-p "$COMPOSE_PROJECT"} up -d --force-recreate "$APP_SERVICE") >> "$LOG_FILE" 2>&1 || true
  else
    docker restart "$VPN_CONTAINER" >> "$LOG_FILE" 2>&1 || true
    sleep 10
    docker restart "$APP_CONTAINER" >> "$LOG_FILE" 2>&1 || true
  fi
fi
