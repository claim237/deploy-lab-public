#!/usr/bin/env bash
# Host CPU temperature + disk usage → Discord TEMP/DISK (deduplicated).
# Intended for systemd timer. Thresholds from env (defaults below).
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

DEDUP_FILE="${HOST_MONITOR_STATE_FILE:-${DEPLOY_ROOT}/host-monitor.state}"
TEMP_C_THRESHOLD="${HOST_TEMP_C_THRESHOLD:-80}"
DISK_PCT_THRESHOLD="${HOST_DISK_PCT_THRESHOLD:-85}"
DEDUP_SECONDS="${HOST_MONITOR_DEDUP_SECONDS:-1800}"

require_cmd python3

load_dotenv || true

now_epoch="$(date -u +%s)"
read_last() {
  local key="$1"
  [[ -f "${DEDUP_FILE}" ]] || return 1
  awk -F= -v k="${key}" '$1==k {print $2; exit}' "${DEDUP_FILE}" 2>/dev/null || true
}

write_last() {
  local key="$1"
  local val="$2"
  local tmp
  tmp="$(mktemp)"
  if [[ -f "${DEDUP_FILE}" ]]; then
    awk -F= -v k="${key}" -v v="${val}" '
      BEGIN { done=0 }
      $1==k { print k "=" v; done=1; next }
      NF { print }
      END { if (!done) print k "=" v }
    ' "${DEDUP_FILE}" >"${tmp}"
  else
    printf '%s=%s\n' "${key}" "${val}" >"${tmp}"
  fi
  install -d -m 750 "$(dirname "${DEDUP_FILE}")"
  install -m 640 "${tmp}" "${DEDUP_FILE}"
  rm -f "${tmp}"
}

should_alert() {
  local key="$1"
  local last
  last="$(read_last "${key}" || true)"
  [[ -z "${last}" ]] && return 0
  (( now_epoch - last >= DEDUP_SECONDS ))
}

# --- temperature (°C) ---
temp_c=""
if [[ -r /sys/class/thermal/thermal_zone0/temp ]]; then
  raw="$(cat /sys/class/thermal/thermal_zone0/temp)"
  if [[ "${raw}" =~ ^[0-9]+$ ]]; then
    temp_c=$((raw / 1000))
  fi
elif command -v sensors >/dev/null 2>&1; then
  temp_c="$(sensors -u 2>/dev/null | awk '/temp[0-9]+_input:/ {printf "%d\n", $2; exit}')"
fi

if [[ -n "${temp_c}" && "${temp_c}" =~ ^[0-9]+$ ]]; then
  if (( temp_c >= TEMP_C_THRESHOLD )); then
    if should_alert "last_temp_alert"; then
      "${SCRIPT_DIR}/alert.sh" --channel TEMP \
        --message "CPU temperature ${temp_c}C >= ${TEMP_C_THRESHOLD}C"
      write_last "last_temp_alert" "${now_epoch}"
    else
      log "temp alert suppressed (dedup) temp_c=${temp_c}"
    fi
  fi
else
  log "host temperature unavailable; skipping TEMP check"
fi

# --- disk % for / ---
disk_pct="$(
  python3 - <<'PY'
import shutil
usage = shutil.disk_usage("/")
print(int(usage.used * 100 / usage.total))
PY
)"

if [[ "${disk_pct}" =~ ^[0-9]+$ ]] && (( disk_pct >= DISK_PCT_THRESHOLD )); then
  if should_alert "last_disk_alert"; then
    "${SCRIPT_DIR}/alert.sh" --channel DISK \
      --message "Root disk usage ${disk_pct}% >= ${DISK_PCT_THRESHOLD}%"
    write_last "last_disk_alert" "${now_epoch}"
  else
    log "disk alert suppressed (dedup) disk_pct=${disk_pct}"
  fi
fi

log "host-monitor ok temp_c=${temp_c:-na} disk_pct=${disk_pct}"
