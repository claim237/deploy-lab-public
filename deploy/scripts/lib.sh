#!/usr/bin/env bash
# Shared helpers for deploy-lab Blue-Green scripts.
# shellcheck shell=bash

set -euo pipefail

DEPLOY_ROOT="${DEPLOY_ROOT:-/opt/deploy-lab}"
COMPOSE_FILE="${COMPOSE_FILE:-${DEPLOY_ROOT}/docker-compose.yml}"
STATE_FILE="${STATE_FILE:-${DEPLOY_ROOT}/state.env}"
ENV_FILE="${ENV_FILE:-${DEPLOY_ROOT}/.env}"
ALERTS_FILE="${ALERTS_FILE:-${DEPLOY_ROOT}/alerts.env}"
UPSTREAM_FILE="${UPSTREAM_FILE:-${DEPLOY_ROOT}/nginx/upstreams/upstream-active.conf}"
IMAGE_REPO="${IMAGE_REPO:-ghcr.io/claim237/deploy-lab}"
# Safe public default for published ports (never 0.0.0.0).
# Production: set TAILSCALE_IP in .env to the real Tailscale address.
DEFAULT_TAILSCALE_IP="127.0.0.1"

log() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
}

die() {
  log "ERROR: $*"
  exit 1
}

require_cmd() {
  local cmd="$1"
  command -v "${cmd}" >/dev/null 2>&1 || die "missing required command: ${cmd}"
}

other_color() {
  case "$1" in
    blue) printf '%s\n' green ;;
    green) printf '%s\n' blue ;;
    *) die "invalid color: $1" ;;
  esac
}

load_state() {
  ACTIVE_COLOR="blue"
  PREVIOUS_COLOR="green"
  ACTIVE_SHA=""
  if [[ -f "${STATE_FILE}" ]]; then
    # shellcheck disable=SC1090
    source "${STATE_FILE}"
  fi
  case "${ACTIVE_COLOR}" in
    blue|green) ;;
    *) die "invalid ACTIVE_COLOR in state: ${ACTIVE_COLOR}" ;;
  esac
  if [[ -z "${PREVIOUS_COLOR:-}" ]]; then
    PREVIOUS_COLOR="$(other_color "${ACTIVE_COLOR}")"
  fi
  case "${PREVIOUS_COLOR}" in
    blue|green) ;;
    *) die "invalid PREVIOUS_COLOR in state: ${PREVIOUS_COLOR}" ;;
  esac
  # Surfaced for callers (deploy/rollback logging and summaries).
  export ACTIVE_COLOR PREVIOUS_COLOR ACTIVE_SHA
}

write_state() {
  local active="$1"
  local previous="$2"
  local sha="$3"
  local tmp
  tmp="$(mktemp "${STATE_FILE}.XXXXXX")"
  cat >"${tmp}" <<EOF
ACTIVE_COLOR=${active}
PREVIOUS_COLOR=${previous}
ACTIVE_SHA=${sha}
UPDATED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
  chmod 640 "${tmp}"
  mv -f "${tmp}" "${STATE_FILE}"
}

# Real argv only — safe under timeout/env/xargs (bash functions are not).
compose() {
  docker compose \
    --project-directory "${DEPLOY_ROOT}" \
    -f "${COMPOSE_FILE}" \
    --env-file "${ENV_FILE}" \
    "$@"
}

# Same as compose(), but with an exec-able timeout around docker (not a function name).
compose_timed() {
  local secs="$1"
  shift
  if ! command -v timeout >/dev/null 2>&1; then
    compose "$@"
    return $?
  fi
  timeout "${secs}" docker compose \
    --project-directory "${DEPLOY_ROOT}" \
    -f "${COMPOSE_FILE}" \
    --env-file "${ENV_FILE}" \
    "$@"
}

load_dotenv() {
  [[ -f "${ENV_FILE}" ]] || die "missing env file: ${ENV_FILE}"
  local mode
  mode="$(stat -c '%a' "${ENV_FILE}" 2>/dev/null || stat -f '%OLp' "${ENV_FILE}" 2>/dev/null || echo "")"
  if [[ -n "${mode}" && "${mode}" != "600" && "${mode}" != "0600" ]]; then
    log "WARNING: ${ENV_FILE} mode is ${mode} (expected 600)"
  fi
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
  TAILSCALE_IP="${TAILSCALE_IP:-${DEFAULT_TAILSCALE_IP}}"
  : "${TAILSCALE_IP:?TAILSCALE_IP must be set in ${ENV_FILE}}"
  : "${HTTP_PORT:?HTTP_PORT must be set in ${ENV_FILE}}"
  export TAILSCALE_IP HTTP_PORT
}

# Load Discord webhook URLs. Never log file contents.
load_alerts() {
  if [[ ! -f "${ALERTS_FILE}" ]]; then
    return 1
  fi
  local mode
  mode="$(stat -c '%a' "${ALERTS_FILE}" 2>/dev/null || stat -f '%OLp' "${ALERTS_FILE}" 2>/dev/null || echo "")"
  if [[ -n "${mode}" && "${mode}" != "600" && "${mode}" != "0600" ]]; then
    log "WARNING: ${ALERTS_FILE} mode is ${mode} (expected 600)"
  fi
  set -a
  # shellcheck disable=SC1090
  source "${ALERTS_FILE}"
  set +a
  return 0
}

# Refuse to start n8n without encryption key + webhook shared secret.
# n8n ≥1.0 has no N8N_BASIC_AUTH_*; owner account is created on first UI visit.
require_n8n_secrets() {
  local missing=0
  [[ -n "${N8N_ENCRYPTION_KEY:-}" ]] || { log "ERROR: missing N8N_ENCRYPTION_KEY"; missing=1; }
  [[ -n "${N8N_METRIC_WEBHOOK_SECRET:-}" ]] || { log "ERROR: missing N8N_METRIC_WEBHOOK_SECRET"; missing=1; }
  if (( missing != 0 )); then
    die "refusing to start n8n without secrets (set in ${ENV_FILE}, mode 600)"
  fi
}

notify_discord() {
  local channel="$1"
  local message="$2"
  "${SCRIPT_DIR:-${DEPLOY_ROOT}/scripts}/alert.sh" \
    --channel "${channel}" \
    --message "${message}" || true
}

log_notion_deploy() {
  local sha="$1"
  local strategy="$2"
  local result="$3"
  local rollback="$4"
  local duration="$5"
  "${SCRIPT_DIR:-${DEPLOY_ROOT}/scripts}/notion_log.sh" \
    --sha "${sha}" \
    --strategy "${strategy}" \
    --result "${result}" \
    --rollback "${rollback}" \
    --duration "${duration}" || true
}

reload_nginx() {
  # Re-resolve upstream hostnames after container recreate / weight change.
  compose exec -T nginx nginx -t
  compose exec -T nginx nginx -s reload
  log "nginx reloaded"
}

# Write split_clients upstream file (M3 format). In-place truncate when possible.
# Never emit classic `upstream { server app_*:8000 }` — nginx resolves those at
# start/reload and crash-loops when an idle color container is stopped.
write_upstream_split() {
  local color="$1"
  local weight="${2:-100}"
  local other body

  case "${color}" in blue|green) ;; *) die "invalid color for upstream: ${color}" ;; esac
  [[ "${weight}" =~ ^[0-9]+$ ]] || die "invalid weight: ${weight}"
  (( weight >= 0 && weight <= 100 )) || die "weight out of range: ${weight}"
  other="$(other_color "${color}")"

  if (( weight >= 100 )); then
    body="    *      ${color};"
  elif (( weight <= 0 )); then
    body="    *      ${other};"
  else
    body="    ${weight}%  ${color};
    *      ${other};"
  fi

  install -d -m 755 "$(dirname "${UPSTREAM_FILE}")"
  # Write in place when the file exists (bind-mount inode); else create then chmod.
  if [[ -f "${UPSTREAM_FILE}" ]]; then
    cat >"${UPSTREAM_FILE}" <<EOF
# Generated by switch.sh — color=${color} weight=${weight}
split_clients "\$request_id" \$canary_slot {
${body}
}
EOF
  else
    local tmp
    tmp="$(mktemp)"
    cat >"${tmp}" <<EOF
# Generated by switch.sh — color=${color} weight=${weight}
split_clients "\$request_id" \$canary_slot {
${body}
}
EOF
    install -m 644 "${tmp}" "${UPSTREAM_FILE}"
    rm -f "${tmp}"
  fi
}

upstream_needs_split_migrate() {
  if [[ ! -f "${UPSTREAM_FILE}" ]]; then
    return 0
  fi
  # Any static upstream hostname must go — idle stop must not break nginx -t.
  if grep -qE 'upstream[[:space:]]+app_upstream' "${UPSTREAM_FILE}"; then
    return 0
  fi
  if grep -qE 'server[[:space:]]+app_(blue|green):' "${UPSTREAM_FILE}"; then
    return 0
  fi
  if ! grep -q 'split_clients' "${UPSTREAM_FILE}"; then
    return 0
  fi
  if ! grep -q 'canary_slot' "${UPSTREAM_FILE}"; then
    return 0
  fi
  return 1
}

# Idempotent: rewrite upstream-active.conf into split_clients from state.env.
# Must run BEFORE installing/starting a nginx.conf that references $canary_slot.
ensure_upstream_split_format() {
  local active="${1:-}"
  if [[ -z "${active}" ]]; then
    load_state
    active="${ACTIVE_COLOR}"
  fi
  case "${active}" in blue|green) ;; *) active="blue" ;; esac

  if upstream_needs_split_migrate; then
    log "migrating upstream-active.conf → split_clients (active=${active} weight=100)"
    write_upstream_split "${active}" 100
  fi
}

update_env_pin() {
  local key="$1"
  local value="$2"
  local tmp
  tmp="$(mktemp "${ENV_FILE}.XXXXXX")"
  if grep -q "^${key}=" "${ENV_FILE}"; then
    awk -v k="${key}" -v v="${value}" '
      BEGIN { done=0 }
      index($0, k "=") == 1 && !done { print k "=" v; done=1; next }
      { print }
      END { if (!done) print k "=" v }
    ' "${ENV_FILE}" >"${tmp}"
  else
    cat "${ENV_FILE}" >"${tmp}"
    printf '%s=%s\n' "${key}" "${value}" >>"${tmp}"
  fi
  chmod 600 "${tmp}"
  chown --reference="${ENV_FILE}" "${tmp}" 2>/dev/null || true
  mv -f "${tmp}" "${ENV_FILE}"
}
