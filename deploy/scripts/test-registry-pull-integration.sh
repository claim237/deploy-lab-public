#!/usr/bin/env bash
# Exercise the real registry-pull path used by prepare_idle_image.
# Uses a local registry so CI does not need GHCR credentials.
# Also asserts compose_timed uses real `docker compose` (not a bash function).
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
export DEPLOY_ROOT="${DEPLOY_ROOT:-${REPO_ROOT}/deploy}"
COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-deploy-lab-registry-pull-it}"
export COMPOSE_PROJECT_NAME
HTTP_PORT="${HTTP_PORT:-18088}"
REGISTRY_PORT="${REGISTRY_PORT:-15000}"
TEST_IMAGE="${TEST_IMAGE:-ghcr.io/claim237/deploy-lab:registry-pull-it}"
PULL_SHA="aabbccddeeff01"
LOCAL_REPO="127.0.0.1:${REGISTRY_PORT}/deploy-lab"
REG_CID=""

# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/slot.sh"

cleanup() {
  log "registry-pull integration cleanup"
  compose down --remove-orphans >/dev/null 2>&1 || true
  if [[ -n "${REG_CID}" ]]; then
    docker rm -f "${REG_CID}" >/dev/null 2>&1 || true
  fi
  docker rmi "${LOCAL_REPO}:${PULL_SHA}" >/dev/null 2>&1 || true
  rm -f "${DEPLOY_ROOT}/.env" "${DEPLOY_ROOT}/state.env"
}
trap cleanup EXIT

require_cmd docker
require_cmd curl
require_cmd python3

# Guard against the homeserver failure mode: `timeout … compose` cannot exec a
# bash function. slot.sh must use compose_timed (real docker compose argv).
if grep -nE 'timeout[[:space:]]+[^#[:space:]]+[[:space:]]+compose[[:space:]]' \
  "${SCRIPT_DIR}/slot.sh"; then
  die "slot.sh still wraps bash function compose with timeout"
fi
if ! grep -q 'compose_timed' "${SCRIPT_DIR}/slot.sh"; then
  die "slot.sh missing compose_timed for registry pull"
fi
if command -v timeout >/dev/null 2>&1; then
  compose_timed 30 version >/dev/null \
    || die "compose_timed failed (expected real docker compose argv)"
  log "compose_timed ok (timeout + docker compose)"
else
  log "GNU timeout not present; compose_timed will fall back to compose()"
fi

if [[ "${SKIP_DOCKER_BUILD:-0}" == "1" ]]; then
  docker image inspect "${TEST_IMAGE}" >/dev/null 2>&1 \
    || die "SKIP_DOCKER_BUILD=1 but image missing: ${TEST_IMAGE}"
else
  log "building ${TEST_IMAGE}"
  docker build \
    --build-arg APP_VERSION=registry-pull-it \
    -t "${TEST_IMAGE}" \
    "${REPO_ROOT}"
fi

log "starting local registry on 127.0.0.1:${REGISTRY_PORT}"
REG_CID="$(docker run -d --rm \
  -p "127.0.0.1:${REGISTRY_PORT}:5000" \
  --name "deploy-lab-registry-it-${REGISTRY_PORT}" \
  registry:2)"

# Allow daemon to treat localhost registry as HTTP (GHA needs this; Docker Desktop usually ok).
if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
  log "configuring insecure-registries for CI"
  echo "{\"insecure-registries\":[\"127.0.0.1:${REGISTRY_PORT}\"]}" | sudo tee /etc/docker/daemon.json >/dev/null
  sudo systemctl restart docker
  # registry container died with dockerd restart — recreate
  REG_CID="$(docker run -d --rm \
    -p "127.0.0.1:${REGISTRY_PORT}:5000" \
    --name "deploy-lab-registry-it-${REGISTRY_PORT}" \
    registry:2)"
fi

for _ in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:${REGISTRY_PORT}/v2/" >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done
curl -fsS "http://127.0.0.1:${REGISTRY_PORT}/v2/" >/dev/null \
  || die "local registry not ready"

log "pushing ${LOCAL_REPO}:${PULL_SHA}"
docker tag "${TEST_IMAGE}" "${LOCAL_REPO}:${PULL_SHA}"
docker push "${LOCAL_REPO}:${PULL_SHA}"
# Force a real pull: drop the local tag/image id reference for that repo:tag.
docker rmi "${LOCAL_REPO}:${PULL_SHA}" >/dev/null

cat >"${DEPLOY_ROOT}/.env" <<EOF
TAILSCALE_IP=127.0.0.1
HTTP_PORT=${HTTP_PORT}
APP_IMAGE=${TEST_IMAGE}
APP_VERSION=registry-pull-it
APP_IMAGE_BLUE=${TEST_IMAGE}
APP_IMAGE_GREEN=${TEST_IMAGE}
APP_VERSION_BLUE=version-blue
APP_VERSION_GREEN=version-green
FAIL_HEALTHZ_BLUE=0
FAIL_HEALTHZ_GREEN=0
SKIP_OBS=1
SKIP_N8N=1
METRIC_GATE_DISABLED=1
EOF
chmod 600 "${DEPLOY_ROOT}/.env"

# Point IMAGE_REPO at the local registry for prepare_idle_image.
export IMAGE_REPO="${LOCAL_REPO}"

write_state blue green ""
install -d -m 755 "${DEPLOY_ROOT}/nginx/upstreams"
write_upstream_split blue 100

load_dotenv
log "starting base stack"
compose up -d --force-recreate socket-proxy app_blue app_green nginx

"${SCRIPT_DIR}/health.sh" \
  --target public \
  --color blue \
  --version version-blue \
  --timeout 90

log "prepare_idle_image must pull ${LOCAL_REPO}:${PULL_SHA} from registry"
COMPOSE_PULL_TIMEOUT_SECONDS=60 \
  prepare_idle_image "${PULL_SHA}" green

docker image inspect "${LOCAL_REPO}:${PULL_SHA}" >/dev/null \
  || die "expected image pulled locally after prepare_idle_image"

"${SCRIPT_DIR}/health.sh" \
  --target internal \
  --color green \
  --version "${PULL_SHA}" \
  --timeout 60

log "registry-pull integration OK"
