#!/usr/bin/env bash
# Compose integration: switch.sh must flip public /healthz color.
# Catches Docker single-file bind-mount inode stale bugs.
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
export DEPLOY_ROOT="${DEPLOY_ROOT:-${REPO_ROOT}/deploy}"
COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-deploy-lab-switch-it}"
export COMPOSE_PROJECT_NAME
HTTP_PORT="${HTTP_PORT:-18082}"
TEST_IMAGE="${TEST_IMAGE:-ghcr.io/claim237/deploy-lab:switch-it}"
BLUE_VERSION="version-blue"
GREEN_VERSION="version-green"

# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

cleanup() {
  log "integration cleanup"
  compose down --remove-orphans >/dev/null 2>&1 || true
  rm -f "${DEPLOY_ROOT}/.env" "${DEPLOY_ROOT}/state.env"
}
trap cleanup EXIT

require_cmd docker
require_cmd curl
require_cmd python3

log "building ${TEST_IMAGE}"
docker build \
  --build-arg APP_VERSION=switch-it \
  -t "${TEST_IMAGE}" \
  "${REPO_ROOT}"

cat >"${DEPLOY_ROOT}/.env" <<EOF
TAILSCALE_IP=127.0.0.1
HTTP_PORT=${HTTP_PORT}
APP_IMAGE=${TEST_IMAGE}
APP_VERSION=switch-it
APP_IMAGE_BLUE=${TEST_IMAGE}
APP_IMAGE_GREEN=${TEST_IMAGE}
APP_VERSION_BLUE=${BLUE_VERSION}
APP_VERSION_GREEN=${GREEN_VERSION}
EOF
chmod 600 "${DEPLOY_ROOT}/.env"

write_state blue green ""
# Ensure default upstream is 100% blue before start.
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

log "switching to green (must become visible through nginx)"
"${SCRIPT_DIR}/switch.sh" --color green --weight 100

"${SCRIPT_DIR}/health.sh" \
  --target public \
  --color green \
  --version "${GREEN_VERSION}" \
  --timeout 30

# Prove in-place rewrite still works after first switch (same inode / dir mount).
"${SCRIPT_DIR}/switch.sh" --color blue --weight 100
"${SCRIPT_DIR}/health.sh" \
  --target public \
  --color blue \
  --version "${BLUE_VERSION}" \
  --timeout 30

log "integration OK: public /healthz follows switch.sh"
