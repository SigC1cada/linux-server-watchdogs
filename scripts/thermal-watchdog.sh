#!/usr/bin/env bash
# thermal-watchdog.sh - CPU, HDD, and NVMe thermal protection for Linux / TrueNAS SCALE
# Checks temperatures on a 5 minute cron schedule. Two redline samples stop running
# containers; sustained heat after cooldown powers the host off.
# Usage: thermal-watchdog.sh [--dry-run]
# Log:   /var/log/thermal-watchdog.log (override with LOG_FILE)
# State: /var/lib/linux-server-watchdogs/ (override with STATE_DIR)
# Requires: bash, smartmontools (smartctl); optional: lm-sensors (sensors), docker

set -u

# === Configuration (Celsius) ===
# Redline thresholds (trigger protection)
CPU_MAX="${CPU_MAX:-90}"
HDD_MAX="${HDD_MAX:-55}"
NVME_MAX="${NVME_MAX:-75}"

# Safe-to-restart hysteresis thresholds (at or below these, containers may restart)
CPU_SAFE="${CPU_SAFE:-75}"
HDD_SAFE="${HDD_SAFE:-48}"
NVME_SAFE="${NVME_SAFE:-65}"

# Probation window after one-shot auto-recovery (seconds; default 2 hours)
# If the server redlines again during probation, it powers off immediately.
PROBATION_SECS="${PROBATION_SECS:-7200}"

# Log & runtime state paths
LOG_FILE="${LOG_FILE:-/var/log/thermal-watchdog.log}"
STATE_DIR="${STATE_DIR:-/var/lib/linux-server-watchdogs}"   # lock, state, and heartbeat files (persistent, survives reboots)
mkdir -p "$STATE_DIR" 2>/dev/null || STATE_DIR=/tmp   # fall back to /tmp only if the state directory cannot be created
STATE_FILE="$STATE_DIR/thermal-watchdog.state"
STOPPED_LIST="$STATE_DIR/thermal-watchdog-stopped"
LOCK_FILE="$STATE_DIR/thermal-watchdog.lock"
DRY_RUN="${1:-}"

# Alerts. Healthy OK / DRY-RUN lines stay silent. Webhook is optional.
ALERT_STDERR="${ALERT_STDERR:-true}"
WEBHOOK_URL="${WEBHOOK_URL:-}"

# Heartbeat. One "OK: heartbeat" line per interval proves this watchdog still runs.
# A log with no recent heartbeat means cron or the script is broken. 0 disables it.
HEARTBEAT_HOURS="${HEARTBEAT_HOURS:-24}"
HEARTBEAT_FILE="$STATE_DIR/thermal-watchdog.heartbeat"

# Prevent overlapping cron runs if docker stop takes a while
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

# Rotate log if > 512 KB
if [ -f "$LOG_FILE" ] && [ "$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)" -gt 524288 ]; then
  mv -f "$LOG_FILE" "${LOG_FILE}.old"
fi

HOT_REASONS=()
WARM_REASONS=()

# 1. CPU temperature (Intel 'Package id 0:', AMD 'Tctl:'/'Tdie:', fallback to /sys/class/thermal)
CPU_TEMP=""
if command -v sensors >/dev/null 2>&1; then
  CPU_TEMP=$(sensors 2>/dev/null | awk '
    /Package id 0:/ {gsub(/[+°C]/,"",$4); printf "%d\n", $4; exit}
    /Tctl:|Tdie:/   {gsub(/[+°C]/,"",$2); printf "%d\n", $2; exit}
  ')
fi
if ! [[ "${CPU_TEMP:-}" =~ ^[0-9]+$ ]]; then
  MAX_ZONE=0
  for z in /sys/class/thermal/thermal_zone*/temp; do
    [ -r "$z" ] || continue
    v=$(cat "$z" 2>/dev/null || echo 0)
    if [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -gt 1000 ]; then
      c=$((v / 1000))
      [ "$c" -gt "$MAX_ZONE" ] && [ "$c" -lt 150 ] && MAX_ZONE="$c"
    fi
  done
  [ "$MAX_ZONE" -gt 0 ] && CPU_TEMP="$MAX_ZONE"
fi
if [[ "${CPU_TEMP:-}" =~ ^[0-9]+$ ]]; then
  [ "$CPU_TEMP" -ge "$CPU_MAX" ] && HOT_REASONS+=("CPU=${CPU_TEMP}C(>=${CPU_MAX}C)")
  [ "$CPU_TEMP" -gt "$CPU_SAFE" ] && WARM_REASONS+=("CPU=${CPU_TEMP}C")
fi

# 2. HDD temperatures (SATA & SAS; -n standby avoids waking sleeping drives)
HDD_SUMMARY=""
for d in /dev/sd[a-z] /dev/sd[a-z][a-z]; do
  [ -b "$d" ] || continue
  t=$(smartctl -n standby -A "$d" 2>/dev/null | awk '
    /Temperature_Celsius|Airflow_Temperature_Cel/ {print $10; exit}
    /Current Drive Temperature:/ {print $4; exit}
  ')
  if [[ "${t:-}" =~ ^[0-9]+$ ]]; then
    HDD_SUMMARY+="$(basename "$d")=${t}C "
    [ "$t" -ge "$HDD_MAX" ] && HOT_REASONS+=("$(basename "$d")=${t}C(>=${HDD_MAX}C)")
    [ "$t" -gt "$HDD_SAFE" ] && WARM_REASONS+=("$(basename "$d")=${t}C")
  fi
done

# 3. NVMe temperatures (matches nvme0n1, nvme1n1, etc., skips partitions p1/p2)
NVME_SUMMARY=""
for d in /dev/nvme[0-9]*n[0-9]*; do
  [[ "$d" == *p[0-9]* ]] && continue
  [ -b "$d" ] || continue
  t=$(smartctl -A "$d" 2>/dev/null | awk '/^Temperature:/ {print $2; exit}')
  if [[ "${t:-}" =~ ^[0-9]+$ ]]; then
    NVME_SUMMARY+="$(basename "$d")=${t}C "
    [ "$t" -ge "$NVME_MAX" ] && HOT_REASONS+=("$(basename "$d")=${t}C(>=${NVME_MAX}C)")
    [ "$t" -gt "$NVME_SAFE" ] && WARM_REASONS+=("$(basename "$d")=${t}C")
  fi
done

# Blind check: with no readable temperature at all this watchdog protects nothing.
if [ -z "${CPU_TEMP:-}" ] && [ -z "$HDD_SUMMARY" ] && [ -z "$NVME_SUMMARY" ]; then
  log "ERROR: no temperature sensor could be read (sensors, thermal zones, smartctl); thermal protection is blind"
  exit 1
fi

# Load state: STAGE (normal|warn|cooldown|probation), COOLDOWN_TICKS, PROBATION_UNTIL.
# Parse assignments only. Never source the file: it lives in STATE_DIR and this script runs as root.
STAGE="normal"
COOLDOWN_TICKS=0
PROBATION_UNTIL=0
if [ -f "$STATE_FILE" ]; then
  while IFS='=' read -r key value; do
    case "$key" in
      STAGE)
        case "$value" in
          normal|warn|cooldown|probation) STAGE="$value" ;;
        esac
        ;;
      COOLDOWN_TICKS)
        [[ "$value" =~ ^[0-9]+$ ]] && COOLDOWN_TICKS=$((10#$value))
        ;;
      PROBATION_UNTIL)
        [[ "$value" =~ ^[0-9]+$ ]] && PROBATION_UNTIL=$((10#$value))
        ;;
    esac
  done < "$STATE_FILE"
fi

save_state() {
  [ "$DRY_RUN" = "--dry-run" ] && return 0   # a dry run must never change state
  cat > "$STATE_FILE" <<STATEEOF
STAGE=$STAGE
COOLDOWN_TICKS=$COOLDOWN_TICKS
PROBATION_UNTIL=$PROBATION_UNTIL
STATEEOF
}

stop_running_containers() {
  command -v docker >/dev/null 2>&1 || return 0
  mapfile -t RUNNING < <(docker ps --format '{{.Names}}' 2>/dev/null || true)
  if [ "${#RUNNING[@]}" -gt 0 ]; then
    printf '%s\n' "${RUNNING[@]}" > "$STOPPED_LIST"
    docker stop -t 30 "${RUNNING[@]}" >> "$LOG_FILE" 2>&1 || true
  fi
}

graceful_poweroff() {
  local reason="$1"
  log "CRITICAL: $reason - stopping any running containers and powering off server"
  if [ "$DRY_RUN" != "--dry-run" ]; then
    if command -v docker >/dev/null 2>&1; then
      mapfile -t RUNNING < <(docker ps -q 2>/dev/null || true)
      if [ "${#RUNNING[@]}" -gt 0 ]; then
        docker stop -t 30 "${RUNNING[@]}" >> "$LOG_FILE" 2>&1 || true
      fi
    fi
    sync
    if command -v systemctl >/dev/null 2>&1; then
      systemctl poweroff
    else
      /sbin/poweroff
    fi
  fi
}

NOW=$(date +%s)
IS_HOT=0
[ "${#HOT_REASONS[@]}" -gt 0 ] && IS_HOT=1
IS_HEALTHY=0
[ "${#WARM_REASONS[@]}" -eq 0 ] && IS_HEALTHY=1
REASON_STR="${HOT_REASONS[*]}"

# End probation when the window has elapsed and the host is not redlining.
# A warm reading below redline does not extend the window.
if [ "$STAGE" = "probation" ] && [ "$NOW" -ge "$PROBATION_UNTIL" ] && [ "$IS_HOT" -eq 0 ]; then
  log "OK: probation passed with healthy temps (CPU=${CPU_TEMP:-n/a}C ${HDD_SUMMARY}${NVME_SUMMARY}); returning to normal watch"
  STAGE="normal"
  COOLDOWN_TICKS=0
  PROBATION_UNTIL=0
  save_state
fi

case "$STAGE" in
  normal)
    if [ "$IS_HOT" -eq 1 ]; then
      log "WARN (strike 1): redline detected ($REASON_STR) - watching for sustained heat"
      STAGE="warn"
      save_state
    elif [ "$DRY_RUN" = "--dry-run" ]; then
      log "DRY-RUN OK (stage=normal): CPU=${CPU_TEMP:-n/a}C ${HDD_SUMMARY}${NVME_SUMMARY}"
    fi
    ;;

  warn)
    if [ "$IS_HOT" -eq 1 ]; then
      log "ACTION (strike 2): sustained redline ($REASON_STR) - stopping running containers for cooldown"
      if [ "$DRY_RUN" != "--dry-run" ]; then
        stop_running_containers
      fi
      STAGE="cooldown"
      COOLDOWN_TICKS=0
      save_state
    else
      log "OK: brief spike cleared (CPU=${CPU_TEMP:-n/a}C ${HDD_SUMMARY}${NVME_SUMMARY}); back to normal"
      STAGE="normal"
      save_state
    fi
    ;;

  cooldown)
    COOLDOWN_TICKS=$((COOLDOWN_TICKS + 1))
    if [ "$IS_HOT" -eq 1 ]; then
      graceful_poweroff "still redlining during cooldown ($REASON_STR)"
    elif [ "$IS_HEALTHY" -eq 1 ]; then
      log "RECOVERY: temps cooled to healthy (CPU=${CPU_TEMP:-n/a}C ${HDD_SUMMARY}${NVME_SUMMARY}) - restarting stopped containers under probation"
      if [ "$DRY_RUN" != "--dry-run" ] && [ -s "$STOPPED_LIST" ] && command -v docker >/dev/null 2>&1; then
        while IFS= read -r c; do
          if [ -n "$c" ]; then
            docker start "$c" >> "$LOG_FILE" 2>&1 || true
          fi
        done < "$STOPPED_LIST"
        rm -f "$STOPPED_LIST"
      fi
      STAGE="probation"
      COOLDOWN_TICKS=0
      PROBATION_UNTIL=$((NOW + PROBATION_SECS))
      save_state
    elif [ "$COOLDOWN_TICKS" -ge 2 ]; then
      graceful_poweroff "failed to cool down to safe temps after 10m with containers stopped (${WARM_REASONS[*]})"
    else
      log "COOLDOWN: below redline but still warm (${WARM_REASONS[*]}) - waiting one more 5m cycle"
      save_state
    fi
    ;;

  probation)
    if [ "$IS_HOT" -eq 1 ]; then
      graceful_poweroff "redlined again during post-recovery probation ($REASON_STR)"
    elif [ "$DRY_RUN" = "--dry-run" ]; then
      log "DRY-RUN OK (stage=probation): CPU=${CPU_TEMP:-n/a}C ${HDD_SUMMARY}${NVME_SUMMARY}"
    fi
    ;;
esac

heartbeat "stage=$STAGE CPU=${CPU_TEMP:-n/a}C ${HDD_SUMMARY}${NVME_SUMMARY}"
