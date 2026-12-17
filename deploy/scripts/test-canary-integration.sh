#!/usr/bin/env bash
# Fast canary integration: distribution per step + forced-fail auto-rollback.
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
export DEPLOY_ROOT="${DEPLOY_ROOT:-${REPO_ROOT}/deploy}"
COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-deploy-lab-canary-it}"
export COMPOSE_PROJECT_NAME
HTTP_PORT="${HTTP_PORT:-18083}"
TEST_IMAGE="${TEST_IMAGE:-ghcr.io/claim237/deploy-lab:canary-it}"
BLUE_VERSION="version-blue"
GREEN_VERSION="version-green"

# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

cleanup() {
  log "canary integration cleanup"
  compose down --remove-orphans >/dev/null 2>&1 || true
  rm -f "${DEPLOY_ROOT}/.env" "${DEPLOY_ROOT}/state.env"
}
trap cleanup EXIT

require_cmd docker
require_cmd curl
require_cmd python3

log "building ${TEST_IMAGE}"
docker build \
  --build-arg APP_VERSION=canary-it \
  -t "${TEST_IMAGE}" \
  "${REPO_ROOT}"

write_env() {
  cat >"${DEPLOY_ROOT}/.env" <<EOF
TAILSCALE_IP=127.0.0.1
HTTP_PORT=${HTTP_PORT}
APP_IMAGE=${TEST_IMAGE}
APP_VERSION=canary-it
APP_IMAGE_BLUE=${TEST_IMAGE}
APP_IMAGE_GREEN=${TEST_IMAGE}
APP_VERSION_BLUE=${BLUE_VERSION}
APP_VERSION_GREEN=${GREEN_VERSION}
FAIL_HEALTHZ_BLUE=0
FAIL_HEALTHZ_GREEN=0
SKIP_OBS=1
SKIP_N8N=1
EOF
  chmod 600 "${DEPLOY_ROOT}/.env"
}

write_env
write_state blue green ""
install -d -m 755 "${DEPLOY_ROOT}/nginx/upstreams"
cat >"${UPSTREAM_FILE}" <<'EOF'
# test fixture — 100% blue
split_clients "$request_id" $canary_slot {
    *      blue;
}
EOF

load_dotenv
log "starting stack on 127.0.0.1:${HTTP_PORT}"
compose up -d --force-recreate

"${SCRIPT_DIR}/health.sh" \
  --target public \
  --color blue \
  --version "${BLUE_VERSION}" \
  --timeout 90

log "=== fast canary success path ==="
# Idle is green; SHA must be hex. Tag the local image so pull/local inspect works.
CANARY_SHA="cafebabe"
docker tag "${TEST_IMAGE}" "${IMAGE_REPO}:${CANARY_SHA}"
update_env_pin APP_VERSION_GREEN "${CANARY_SHA}"
update_env_pin APP_IMAGE_GREEN "${IMAGE_REPO}:${CANARY_SHA}"
load_dotenv
compose up -d --no-deps --force-recreate app_green
write_state blue green ""

SKIP_N8N=1 METRIC_GATE_DISABLED=1 \
CANARY_BAKE_SECONDS=1 \
CANARY_SAMPLE_N=60 \
CANARY_MAX_ERROR_RATE=0.15 \
CANARY_MAX_P95_MS=2000 \
CANARY_DISTRIBUTION_TOLERANCE=30 \
CANARY_CHECK_DISTRIBUTION=1 \
  "${SCRIPT_DIR}/canary.sh" --sha "${CANARY_SHA}" --steps "10,50,100" --bake-seconds 1

"${SCRIPT_DIR}/health.sh" \
  --target public \
  --color green \
  --version "${CANARY_SHA}" \
  --timeout 30

load_state
[[ "${ACTIVE_COLOR}" == "green" ]] || die "expected ACTIVE_COLOR=green after canary"
[[ "${PREVIOUS_COLOR}" == "blue" ]] || die "expected PREVIOUS_COLOR=blue after canary"

log "=== forced failure auto-rollback ==="
# Recreate apps first (new IPs), then point traffic at blue and reload nginx
# so upstream DNS is fresh before the public health check.
docker tag "${TEST_IMAGE}" "${IMAGE_REPO}:aabbcc01"
docker tag "${TEST_IMAGE}" "${IMAGE_REPO}:deadbeef"
update_env_pin APP_IMAGE_BLUE "${IMAGE_REPO}:aabbcc01"
update_env_pin APP_IMAGE_GREEN "${IMAGE_REPO}:deadbeef"
update_env_pin APP_VERSION_BLUE "aabbcc01"
update_env_pin APP_VERSION_GREEN "deadbeef"
update_env_pin FAIL_HEALTHZ_BLUE 0
update_env_pin FAIL_HEALTHZ_GREEN 0
load_dotenv
compose up -d --no-deps --force-recreate app_blue app_green
write_state blue green "aabbcc01"
"${SCRIPT_DIR}/switch.sh" --color blue --weight 100

"${SCRIPT_DIR}/health.sh" --target public --color blue --version "aabbcc01" --timeout 60

set +e
SKIP_N8N=1 METRIC_GATE_DISABLED=1 \
CANARY_BAKE_SECONDS=1 \
CANARY_SAMPLE_N=40 \
CANARY_MAX_ERROR_RATE=0.05 \
CANARY_MAX_P95_MS=2000 \
CANARY_CHECK_DISTRIBUTION=0 \
CANARY_INJECT_FAIL=1 \
  "${SCRIPT_DIR}/canary.sh" --sha "deadbeef" --steps "10,50,100" --bake-seconds 1
fail_rc=$?
set -e
(( fail_rc != 0 )) || die "expected canary to fail when FAIL_HEALTHZ injected"

"${SCRIPT_DIR}/health.sh" \
  --target public \
  --color blue \
  --version "aabbcc01" \
  --timeout 30

log "canary integration OK (distribution + auto-rollback)"
