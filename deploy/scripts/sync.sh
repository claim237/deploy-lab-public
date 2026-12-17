#!/usr/bin/env bash
# Sync repo deploy artifacts into DEPLOY_ROOT without overwriting .env or state.env.
# Usage: sync.sh --repo-deploy <path-to-checkout/deploy>
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

REPO_DEPLOY=""

usage() {
  cat <<'EOF'
Usage: sync.sh --repo-deploy <path-to-checkout/deploy>
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo-deploy)
      REPO_DEPLOY="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

[[ -n "${REPO_DEPLOY}" ]] || die "--repo-deploy is required"
[[ -d "${REPO_DEPLOY}" ]] || die "not a directory: ${REPO_DEPLOY}"
[[ -f "${REPO_DEPLOY}/docker-compose.yml" ]] || die "missing docker-compose.yml in ${REPO_DEPLOY}"

log "syncing ${REPO_DEPLOY} -> ${DEPLOY_ROOT} (preserving .env and state.env)"
install -d -m 750 "${DEPLOY_ROOT}"
install -d -m 750 \
  "${DEPLOY_ROOT}/nginx" \
  "${DEPLOY_ROOT}/nginx/upstreams" \
  "${DEPLOY_ROOT}/scripts" \
  "${DEPLOY_ROOT}/prometheus" \
  "${DEPLOY_ROOT}/n8n" \
  "${DEPLOY_ROOT}/systemd"

install -m 640 "${REPO_DEPLOY}/docker-compose.yml" "${DEPLOY_ROOT}/docker-compose.yml"

if [[ -f "${REPO_DEPLOY}/prometheus/prometheus.yml" ]]; then
  install -m 644 "${REPO_DEPLOY}/prometheus/prometheus.yml" \
    "${DEPLOY_ROOT}/prometheus/prometheus.yml"
fi
if [[ -d "${REPO_DEPLOY}/n8n" ]]; then
  shopt -s nullglob
  for src in "${REPO_DEPLOY}/n8n/"*; do
    install -m 644 "${src}" "${DEPLOY_ROOT}/n8n/$(basename "${src}")"
  done
  shopt -u nullglob
fi
if [[ -d "${REPO_DEPLOY}/systemd" ]]; then
  shopt -s nullglob
  for src in "${REPO_DEPLOY}/systemd/"*; do
    install -m 644 "${src}" "${DEPLOY_ROOT}/systemd/$(basename "${src}")"
  done
  shopt -u nullglob
fi

# --- nginx config pair (must stay consistent) ---
# M2 left static upstream{}. New nginx.conf needs $canary_slot from
# split_clients only (no classic server app_*:8000 — those resolve at
# start and crash when idle is stopped). If migrating while nginx is up,
# stop it briefly so a restart never sees M2 conf + split-only (or the
# reverse). Never emit a static app_upstream "compat" block.
LEGACY_UPSTREAM="${DEPLOY_ROOT}/nginx/upstream-active.conf"
if [[ -f "${LEGACY_UPSTREAM}" && ! -f "${UPSTREAM_FILE}" ]]; then
  install -d -m 755 "$(dirname "${UPSTREAM_FILE}")"
  install -m 644 "${LEGACY_UPSTREAM}" "${UPSTREAM_FILE}"
fi
rm -f "${LEGACY_UPSTREAM}"

if [[ ! -f "${UPSTREAM_FILE}" ]]; then
  install -m 644 \
    "${REPO_DEPLOY}/nginx/upstreams/upstream-active.conf" \
    "${UPSTREAM_FILE}"
fi

load_state
ACTIVE_FOR_MIGRATE="${ACTIVE_COLOR}"
NEEDS_MIGRATE=0
if upstream_needs_split_migrate; then
  NEEDS_MIGRATE=1
fi

NGINX_WAS_RUNNING=0
if [[ -f "${ENV_FILE}" ]] \
  && compose ps --status running --services 2>/dev/null | grep -qx nginx; then
  NGINX_WAS_RUNNING=1
fi

if (( NEEDS_MIGRATE == 1 && NGINX_WAS_RUNNING == 1 )); then
  log "stopping nginx for atomic M2→M3 config migrate (no static upstream)"
  compose stop nginx || true
  NGINX_WAS_RUNNING=0
  RESTART_NGINX_AFTER=1
else
  RESTART_NGINX_AFTER=0
fi

ensure_upstream_split_format "${ACTIVE_FOR_MIGRATE}"

# In-place write when the file already exists: `install` replaces the inode and
# breaks Docker single-file bind mounts (container then sees "No such file").
NGINX_CONF_DST="${DEPLOY_ROOT}/nginx/nginx.conf"
if [[ -f "${NGINX_CONF_DST}" ]]; then
  cat "${REPO_DEPLOY}/nginx/nginx.conf" >"${NGINX_CONF_DST}"
else
  install -m 644 "${REPO_DEPLOY}/nginx/nginx.conf" "${NGINX_CONF_DST}"
fi

# Refresh scripts from the repo (executable).
shopt -s nullglob
for src in "${REPO_DEPLOY}/scripts/"*.sh; do
  base="$(basename "${src}")"
  install -m 750 "${src}" "${DEPLOY_ROOT}/scripts/${base}"
done
shopt -u nullglob

if [[ ! -f "${ENV_FILE}" ]]; then
  die "missing ${ENV_FILE}; run scripts/setup-homeserver.sh first"
fi

if (( RESTART_NGINX_AFTER == 1 )); then
  log "starting nginx with migrated split_clients + M3 conf"
  compose up -d --no-deps nginx
elif compose ps --status running --services 2>/dev/null | grep -qx nginx; then
  log "nginx is running; reloading with migrated config pair"
  reload_nginx || log "WARNING: nginx reload failed; next compose recreate will pick up configs"
fi

log "sync complete"
