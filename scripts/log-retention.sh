#!/usr/bin/env bash
# log-retention.sh - 365-day retention for watchdog and metric logs
# Trims SMART history and an optional timestamped guard log, deletes rotated
# *.log.old files, and reports Docker json logs that have no Docker-level
# rotation. Live json-log truncation is off by default.
# Usage: log-retention.sh [--dry-run]
# Log:   /var/log/log-retention.log (override with LOG_FILE)
# State: /var/lib/linux-server-watchdogs/ (override with STATE_DIR)
# Requires: bash, awk, find, stat, date; optional: docker, gzip
#
#   1. SMART_HISTORY : drop rows older than RETENTION_DAYS, keep the header,
#      keep lines with unparseable timestamps, and always keep the most
#      recent row per drive.
#   2. GUARD_LOG     : optional timestamped log (for example a Tdarr guard
#      log). Drop lines older than RETENTION_DAYS. Keep lines without a
#      parseable timestamp. Skipped when GUARD_LOG is unset.
#   3. *.log.old     : delete rotated watchdog logs older than RETENTION_DAYS
#      in OLD_LOG_DIRS.
#   4. Docker json logs : for containers without max-size/max-file, report a
#      live log larger than DOCKER_MAX_BYTES. Truncation stays off unless
#      DOCKER_TRUNCATE_ENABLED=1. Truncating a live json log in place can
#      make "docker logs --tail" hang for that container. Prefer Docker log
#      limits (max-size / max-file on the daemon or the container). When
#      truncation is enabled, the script copies the live log aside (gzip)
#      and truncates it in place (copytruncate style; it never mv/renames a
#      live Docker log). Keep at most DOCKER_KEEP_COPIES saved copies per
#      container. Saved copies older than RETENTION_DAYS are deleted.
#      Containers that already have Docker rotation are skipped.

set -u
export LC_ALL=C

DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

RETENTION_DAYS="${RETENTION_DAYS:-365}"
LOG_FILE="${LOG_FILE:-/var/log/log-retention.log}"
STATE_DIR="${STATE_DIR:-/var/lib/linux-server-watchdogs}"
mkdir -p "$STATE_DIR" 2>/dev/null || STATE_DIR=/tmp   # fall back to /tmp only if the state directory cannot be created
SMART_HISTORY="${SMART_HISTORY:-$STATE_DIR/smart-history.tsv}"
# Optional. Leave unset to skip. Point this at a log whose lines start with
# "YYYY-MM-DD HH:MM:SS" if you keep a Tdarr (or similar) guard log.
GUARD_LOG="${GUARD_LOG:-}"
# Space-separated directories scanned for rotated *.log.old files.
OLD_LOG_DIRS="${OLD_LOG_DIRS:-/var/log}"
# Standard Docker data root. On TrueNAS SCALE, app container logs often live
# under /mnt/.ix-apps/docker/containers. Override DOCKER_ROOT if yours differs.
if [ -z "${DOCKER_ROOT:-}" ]; then
  if [ -d /var/lib/docker/containers ]; then
    DOCKER_ROOT=/var/lib/docker/containers
  elif [ -d /mnt/.ix-apps/docker/containers ]; then
    DOCKER_ROOT=/mnt/.ix-apps/docker/containers
  else
    DOCKER_ROOT=/var/lib/docker/containers
  fi
fi
DOCKER_ARCHIVE="${DOCKER_ARCHIVE:-$STATE_DIR/docker-log-archive}"
DOCKER_MAX_BYTES="${DOCKER_MAX_BYTES:-$((10 * 1024 * 1024))}"
DOCKER_KEEP_COPIES="${DOCKER_KEEP_COPIES:-2}"
# Live json-log truncation is OFF by default. Truncating a live Docker json
# log in place can make "docker logs --tail" hang for that container.
# Prefer Docker log limits. Set to 1 only if you accept in-place truncation.
DOCKER_TRUNCATE_ENABLED="${DOCKER_TRUNCATE_ENABLED:-0}"
LOCK_FILE="$STATE_DIR/log-retention.lock"

if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK_FILE"
  flock -n 9 || exit 0
fi

if [ "$DRY" -eq 0 ] && [ -f "$LOG_FILE" ] && [ "$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)" -gt 524288 ]; then
  mv -f "$LOG_FILE" "${LOG_FILE}.old"
fi

SUMMARY=()
note() { SUMMARY+=("$*"); }

CUTOFF_SMART=$(date -d "$RETENTION_DAYS days ago" '+%Y-%m-%d_%H:%M')
CUTOFF_GUARD=$(date -d "$RETENTION_DAYS days ago" '+%Y-%m-%d %H:%M:%S')

atomic_replace_if_unchanged() {
  local target="$1" tmp="$2" snap_size="$3" cur_size
  cur_size=$(stat -c%s "$target" 2>/dev/null || echo -1)
  if [ "$cur_size" != "$snap_size" ]; then
    rm -f "$tmp"; return 2
  fi
  if [ ! -s "$tmp" ]; then
    rm -f "$tmp"; return 3
  fi
  chown --reference="$target" "$tmp" 2>/dev/null || true
  chmod --reference="$target" "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$target"
}

trim_smart_history() {
  local f="$SMART_HISTORY" tmp before after snap kept_hdr devs_before devs_after
  [ -f "$f" ] || { note "smart-history:missing"; return; }
  snap=$(stat -c%s "$f")
  before=$(wc -l < "$f")
  tmp=$(mktemp "$(dirname "$f")/.smart-history.XXXXXX") || { note "smart-history:mktemp-failed"; return; }
  awk -F'\t' -v cutoff="$CUTOFF_SMART" '
    function parseable(s) { return s ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_[0-9][0-9]:[0-9][0-9]/ }
    { line[NR] = $0 }
    NR == 1 && /^#/ { header = 1; next }
    !parseable($1) { next }
    { if (!($2 in last) || $1 >= lastdate[$2]) { last[$2] = NR; lastdate[$2] = $1 } }
    END {
      for (i = 1; i <= NR; i++) {
        split(line[i], c, "\t")
        keep = 0
        if (i == 1 && header) keep = 1
        else if (!parseable(c[1])) keep = 1
        else if (c[1] >= cutoff) keep = 1
        else if (last[c[2]] == i) keep = 1
        if (keep) print line[i]
      }
    }' "$f" > "$tmp"
  after=$(wc -l < "$tmp")
  kept_hdr=1
  if head -1 "$f" | grep -q '^#' && ! head -1 "$tmp" | grep -q '^#'; then kept_hdr=0; fi
  devs_before=$(awk -F'\t' '!/^#/ {print $2}' "$f" | sort -u)
  devs_after=$(awk -F'\t' '!/^#/ {print $2}' "$tmp" | sort -u)
  if [ "$kept_hdr" -ne 1 ] || [ "$devs_before" != "$devs_after" ] || [ "$after" -eq 0 ]; then
    rm -f "$tmp"; note "smart-history:validation-failed(unchanged)"; return
  fi
  if [ "$after" -eq "$before" ]; then
    rm -f "$tmp"; note "smart-history:${before}lines(nothing>${RETENTION_DAYS}d)"; return
  fi
  if [ "$DRY" -eq 1 ]; then
    rm -f "$tmp"; note "smart-history:dry-run(${before}->${after}lines)"; return
  fi
  if atomic_replace_if_unchanged "$f" "$tmp" "$snap"; then
    note "smart-history:trimmed(${before}->${after}lines)"
  else
    note "smart-history:skipped(changed-during-run)"
  fi
}

trim_guard_log() {
  local f="$GUARD_LOG" tmp before after snap
  if [ -z "$f" ]; then
    note "guard-log:unset"
    return
  fi
  [ -f "$f" ] || { note "guard-log:missing"; return; }
  snap=$(stat -c%s "$f")
  before=$(wc -l < "$f")
  tmp=$(mktemp "$(dirname "$f")/.guard.XXXXXX") || { note "guard-log:mktemp-failed"; return; }
  awk -v cutoff="$CUTOFF_GUARD" '
    {
      ts = substr($0, 1, 19)
      if (ts ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]$/ && ts < cutoff) next
      print
    }' "$f" > "$tmp"
  after=$(wc -l < "$tmp")
  if [ "$after" -eq "$before" ]; then
    rm -f "$tmp"; note "guard-log:${before}lines(nothing>${RETENTION_DAYS}d)"; return
  fi
  if [ "$DRY" -eq 1 ]; then
    rm -f "$tmp"; note "guard-log:dry-run(${before}->${after}lines)"; return
  fi
  if [ ! -s "$tmp" ]; then
    # Every line was older than RETENTION_DAYS: leave an empty log with same owner/mode.
    : > "$tmp"
    chown --reference="$f" "$tmp" 2>/dev/null || true
    chmod --reference="$f" "$tmp" 2>/dev/null || true
    if [ "$(stat -c%s "$f")" = "$snap" ]; then mv -f "$tmp" "$f"; note "guard-log:trimmed(${before}->0lines)"; else rm -f "$tmp"; note "guard-log:skipped(changed-during-run)"; fi
    return
  fi
  if atomic_replace_if_unchanged "$f" "$tmp" "$snap"; then
    note "guard-log:trimmed(${before}->${after}lines)"
  else
    note "guard-log:skipped(changed-during-run)"
  fi
}

prune_old_rotated() {
  local d n=0 f
  local -a old_dirs=()
  # Word-split the space-separated directory list on purpose.
  # shellcheck disable=SC2206
  old_dirs=($OLD_LOG_DIRS)
  for d in "${old_dirs[@]}"; do
    [ -d "$d" ] || continue
    while IFS= read -r -d '' f; do
      n=$((n + 1))
      [ "$DRY" -eq 1 ] || rm -f "$f"
    done < <(find "$d" -maxdepth 1 -type f -name '*.log.old' -mtime +"$RETENTION_DAYS" -print0 2>/dev/null)
  done
  note "log.old:${n}-older-than-${RETENTION_DAYS}d$([ "$DRY" -eq 1 ] && echo '(dry-run)')"
}

prune_archive_copies() {
  local name="$1" n=0 old
  [ -d "$DOCKER_ARCHIVE" ] || return 0
  while IFS= read -r old; do
    [ -n "$old" ] || continue
    n=$((n + 1))
    if [ "$n" -gt "$DOCKER_KEEP_COPIES" ]; then
      rm -f "$old"
    fi
  done < <(find "$DOCKER_ARCHIVE" -maxdepth 1 -type f -name "${name}-*.log.gz" -printf '%T@\t%p\n' 2>/dev/null | sort -nr | cut -f2-)
}

cap_docker_logs() {
  local dir id name logfile cfg size rotated=0 skipped_cfg=0 checked=0 saved pruned=0 f
  [ -d "$DOCKER_ROOT" ] || { note "docker:root-missing"; return; }
  command -v docker >/dev/null 2>&1 || { note "docker:cli-missing"; return; }
  if [ "$DRY" -eq 0 ] && [ "$DOCKER_TRUNCATE_ENABLED" = "1" ]; then
    mkdir -p "$DOCKER_ARCHIVE"
  fi
  for dir in "$DOCKER_ROOT"/*/; do
    [ -d "$dir" ] || continue
    id=$(basename "$dir")
    logfile="$dir/${id}-json.log"
    [ -f "$logfile" ] || continue
    cfg=$(docker inspect -f '{{.HostConfig.LogConfig.Config}}' "$id" 2>/dev/null) || continue
    name=$(docker inspect -f '{{.Name}}' "$id" 2>/dev/null | sed 's#^/##')
    [ -n "$name" ] || name="$id"
    checked=$((checked + 1))
    case "$cfg" in
      *max-size*|*max-file*) skipped_cfg=$((skipped_cfg + 1)); continue ;;
    esac
    size=$(stat -c%s "$logfile" 2>/dev/null || echo 0)
    [ "$size" -gt "$DOCKER_MAX_BYTES" ] || continue
    if [ "$DOCKER_TRUNCATE_ENABLED" != "1" ]; then
      note "docker:${name}=over-limit($((size / 1024 / 1024))MiB,truncate-disabled)"
      continue
    fi
    rotated=$((rotated + 1))
    if [ "$DRY" -eq 1 ]; then note "docker:${name}=would-rotate($((size / 1024 / 1024))MiB)"; continue; fi
    saved="$DOCKER_ARCHIVE/${name}-$(date '+%Y%m%d-%H%M%S').log.gz"
    if gzip -c "$logfile" > "$saved.tmp" 2>/dev/null && mv -f "$saved.tmp" "$saved"; then
      truncate -s 0 "$logfile"
      prune_archive_copies "$name"
    else
      rm -f "$saved.tmp"; note "docker:${name}=copy-failed"
    fi
  done
  if [ -d "$DOCKER_ARCHIVE" ]; then
    while IFS= read -r -d '' f; do
      pruned=$((pruned + 1)); [ "$DRY" -eq 1 ] || rm -f "$f"
    done < <(find "$DOCKER_ARCHIVE" -maxdepth 1 -type f -name '*.log.gz' -mtime +"$RETENTION_DAYS" -print0 2>/dev/null)
  fi
  note "docker:${checked}checked,${skipped_cfg}docker-rotated,${rotated}capped,${pruned}archive-expired"
}

trim_smart_history
trim_guard_log
prune_old_rotated
cap_docker_logs

line="$(date '+%Y-%m-%d %H:%M:%S %Z') $([ "$DRY" -eq 1 ] && echo 'DRY-RUN ')retention ${RETENTION_DAYS}d: ${SUMMARY[*]}"
if [ "$DRY" -eq 0 ]; then
  echo "$line" >> "$LOG_FILE"
fi
echo "$line"
exit 0
