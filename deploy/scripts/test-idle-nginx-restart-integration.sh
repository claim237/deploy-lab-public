#!/usr/bin/env bash
# Idle color stopped must not prevent nginx from starting or serving active.
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
export DEPLOY_ROOT="${DEPLOY_ROOT:-${REPO_ROOT}/deploy}"
COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-deploy-lab-idle-nginx-it}"
export COMPOSE_PROJECT_NAME
HTTP_PORT="${HTTP_PORT:-18085}"
TEST_IMAGE="${TEST_IMAGE:-ghcr.io/claim237/deploy-lab:idle-nginx-it}"
BLUE_VERSION="version-blue"
GREEN_VERSION="version-green"

# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

cleanup() {
  log "idle-nginx integration cleanup"
  compose down --remove-orphans >/dev/null 2>&1 || true
  rm -f "${DEPLOY_ROOT}/.env" "${DEPLOY_ROOT}/state.env"
}
trap cleanup EXIT

require_cmd docker
require_cmd curl
require_cmd python3

log "building ${TEST_IMAGE}"
docker build \
  --build-arg APP_VERSION=idle-nginx-it \
  -t "${TEST_IMAGE}" \
  "${REPO_ROOT}"

cat >"${DEPLOY_ROOT}/.env" <<EOF
TAILSCALE_IP=127.0.0.1
HTTP_PORT=${HTTP_PORT}
APP_IMAGE=${TEST_IMAGE}
APP_VERSION=idle-nginx-it
APP_IMAGE_BLUE=${TEST_IMAGE}
APP_IMAGE_GREEN=${TEST_IMAGE}
APP_VERSION_BLUE=${BLUE_VERSION}
APP_VERSION_GREEN=${GREEN_VERSION}
EOF
chmod 600 "${DEPLOY_ROOT}/.env"

write_state blue green ""
install -d -m 755 "${DEPLOY_ROOT}/nginx/upstreams"
write_upstream_split blue 100

# Guard: generated file must never contain static upstream hostnames.
! grep -qE 'server[[:space:]]+app_(blue|green):' "${UPSTREAM_FILE}" \
  || die "upstream file must not contain static app_* server lines"
! grep -qE 'upstream[[:space:]]+app_upstream' "${UPSTREAM_FILE}" \
  || die "upstream file must not define app_upstream"

load_dotenv
log "starting stack on 127.0.0.1:${HTTP_PORT}"
compose up -d --force-recreate

"${SCRIPT_DIR}/health.sh" \
  --target public \
  --color blue \
  --version "${BLUE_VERSION}" \
  --timeout 90

log "stopping idle app_green (simulates deploy failure cleanup)"
compose stop app_green

log "force-recreating nginx while idle is down"
compose up -d --no-deps --force-recreate nginx

# nginx must become healthy and keep serving active blue.
for _ in $(seq 1 30); do
  if compose exec -T nginx nginx -t >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
compose exec -T nginx nginx -t >/dev/null

"${SCRIPT_DIR}/health.sh" \
  --target public \
  --color blue \
  --version "${BLUE_VERSION}" \
  --timeout 30

# Also: reload path (deploy stop-idle then reload_nginx) must stay valid.
reload_nginx

"${SCRIPT_DIR}/health.sh" \
  --target public \
  --color blue \
  --version "${BLUE_VERSION}" \
  --timeout 15

log "idle-nginx restart integration OK"
