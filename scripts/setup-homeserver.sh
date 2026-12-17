#!/usr/bin/env bash
# One-time (idempotent) homeserver bootstrap for deploy-lab.
# Run on the Ubuntu 24.04 homeserver as the server admin user with sudo:
#   sudo -E bash scripts/setup-homeserver.sh
# shellcheck shell=bash

set -euo pipefail

REPO_URL="${REPO_URL:-https://github.com/claim237/deploy-lab}"
DEPLOY_USER="${DEPLOY_USER:-ghdeploy}"
DEPLOY_HOME="${DEPLOY_HOME:-/var/lib/ghdeploy}"
DEPLOY_ROOT="${DEPLOY_ROOT:-/opt/deploy-lab}"
RUNNER_ROOT="${RUNNER_ROOT:-/opt/ghrunner-deploylab}"
RUNNER_VERSION="${RUNNER_VERSION:-2.338.2}"
RUNNER_SHA256="${RUNNER_SHA256:-baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40}"
RUNNER_NAME="${RUNNER_NAME:-homeserver-deploylab}"
RUNNER_LABELS="${RUNNER_LABELS:-deploy-lab}"
HTTP_PORT="${HTTP_PORT:-8082}"

log() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
}

die() {
  log "ERROR: $*"
  exit 1
}

[[ "$(id -u)" -eq 0 ]] || die "run as root (sudo -E bash scripts/setup-homeserver.sh)"

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

require_cmd curl
require_cmd tar
require_cmd sha256sum
require_cmd useradd
require_cmd install
require_cmd docker
require_cmd tailscale

if ! docker compose version >/dev/null 2>&1; then
  die "docker compose plugin is required"
fi

log "ensuring system user ${DEPLOY_USER}"
if id -u "${DEPLOY_USER}" >/dev/null 2>&1; then
  log "user ${DEPLOY_USER} already exists"
else
  useradd \
    --system \
    --create-home \
    --home-dir "${DEPLOY_HOME}" \
    --shell /usr/sbin/nologin \
    "${DEPLOY_USER}"
fi

usermod -aG docker "${DEPLOY_USER}"

log "ensuring deploy directory ${DEPLOY_ROOT}"
install -d -m 750 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" "${DEPLOY_ROOT}"
install -d -m 750 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
  "${DEPLOY_ROOT}/nginx" \
  "${DEPLOY_ROOT}/scripts"

ENV_FILE="${DEPLOY_ROOT}/.env"
if [[ -f "${ENV_FILE}" ]]; then
  log ".env already exists; leaving unchanged"
else
  TS_IP="$(tailscale ip -4 | head -n1 | tr -d '[:space:]')"
  [[ -n "${TS_IP}" ]] || die "could not resolve Tailscale IPv4 (tailscale ip -4)"
  tmp="$(mktemp)"
  cat >"${tmp}" <<EOF
TAILSCALE_IP=${TS_IP}
HTTP_PORT=${HTTP_PORT}
APP_IMAGE=ghcr.io/claim237/deploy-lab:main
APP_VERSION=main
APP_IMAGE_BLUE=ghcr.io/claim237/deploy-lab:main
APP_IMAGE_GREEN=ghcr.io/claim237/deploy-lab:main
APP_VERSION_BLUE=main
APP_VERSION_GREEN=main
EOF
  install -m 600 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" "${tmp}" "${ENV_FILE}"
  rm -f "${tmp}"
  log "wrote ${ENV_FILE} with TAILSCALE_IP=${TS_IP} HTTP_PORT=${HTTP_PORT}"
fi

STATE_FILE="${DEPLOY_ROOT}/state.env"
if [[ ! -f "${STATE_FILE}" ]]; then
  tmp="$(mktemp)"
  cat >"${tmp}" <<'EOF'
ACTIVE_COLOR=blue
PREVIOUS_COLOR=green
ACTIVE_SHA=
UPDATED_AT=
EOF
  install -m 640 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" "${tmp}" "${STATE_FILE}"
  rm -f "${tmp}"
  log "wrote initial ${STATE_FILE}"
fi

log "ensuring runner directory ${RUNNER_ROOT}"
install -d -m 750 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" "${RUNNER_ROOT}"

ARCHIVE="actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz"
ARCHIVE_URL="https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/${ARCHIVE}"
ARCHIVE_PATH="${RUNNER_ROOT}/${ARCHIVE}"

if [[ ! -x "${RUNNER_ROOT}/run.sh" ]]; then
  log "downloading actions/runner v${RUNNER_VERSION}"
  curl -fsSL -o "${ARCHIVE_PATH}" "${ARCHIVE_URL}"
  echo "${RUNNER_SHA256}  ${ARCHIVE_PATH}" | sha256sum -c -
  tar -xzf "${ARCHIVE_PATH}" -C "${RUNNER_ROOT}"
  rm -f "${ARCHIVE_PATH}"
  chown -R "${DEPLOY_USER}:${DEPLOY_USER}" "${RUNNER_ROOT}"
else
  log "runner binaries already present in ${RUNNER_ROOT}"
fi

if [[ ! -f "${RUNNER_ROOT}/.runner" ]]; then
  echo
  echo "Registration token source:"
  echo "  GitHub → ${REPO_URL} → Settings → Actions → Runners → New self-hosted runner"
  echo "  Copy the registration token (short-lived)."
  echo
  # Do not echo the token. Keep it in a shell variable only.
  RUNNER_TOKEN=""
  read -rsp "Paste runner registration token (input hidden): " RUNNER_TOKEN
  echo
  [[ -n "${RUNNER_TOKEN}" ]] || die "empty registration token"

  log "registering runner name=${RUNNER_NAME} labels=${RUNNER_LABELS}"
  # Token lives in env for the child only; not written to disk or shell history.
  sudo -u "${DEPLOY_USER}" \
    env HOME="${DEPLOY_HOME}" RUNNER_TOKEN="${RUNNER_TOKEN}" \
    bash -c 'set -euo pipefail
      cd "$1"
      ./config.sh \
        --url "$2" \
        --token "${RUNNER_TOKEN}" \
        --name "$3" \
        --labels "$4" \
        --work _work \
        --unattended \
        --replace
    ' bash "${RUNNER_ROOT}" "${REPO_URL}" "${RUNNER_NAME}" "${RUNNER_LABELS}"

  unset RUNNER_TOKEN
else
  log "runner already configured (.runner present); skipping registration"
fi

log "installing and starting runner service as ${DEPLOY_USER}"
cd "${RUNNER_ROOT}"
if [[ ! -f ./svc.sh ]]; then
  die "svc.sh missing under ${RUNNER_ROOT}"
fi

# svc.sh install is idempotent enough with --replace style reconfigure above.
./svc.sh install "${DEPLOY_USER}" || true
./svc.sh start

echo
echo "=== setup-homeserver complete ==="
echo
echo "Next steps:"
echo "  1. Confirm the runner is Online:"
echo "       ${REPO_URL}/settings/actions/runners"
echo "  2. Merge a change to main (CI must push the image to GHCR), or run workflow_dispatch on 'cd'."
echo "  3. First deploy will sync compose into ${DEPLOY_ROOT}, update the IDLE color, then switch traffic."
echo "  4. Verify:"
echo "       source ${ENV_FILE}"
echo "       curl -fsS \"http://\${TAILSCALE_IP}:\${HTTP_PORT}/healthz\""
echo "  5. Emergency rollback: Actions → rollback → Run workflow"
echo
ALERTS_FILE="${DEPLOY_ROOT}/alerts.env"
if [[ ! -f "${ALERTS_FILE}" ]]; then
  install -m 600 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" /dev/null "${ALERTS_FILE}"
  log "created empty ${ALERTS_FILE} (mode 600) — fill DISCORD_WEBHOOK_DOWN/TEMP/DISK without echoing values"
fi

echo "Security reminders:"
echo "  - Runner user ${DEPLOY_USER} is nologin and dedicated to this private repo."
echo "  - ${ENV_FILE} and ${ALERTS_FILE} are mode 600; do not commit them."
echo "  - For Milestone 4 set N8N_ENCRYPTION_KEY and N8N_METRIC_WEBHOOK_* in .env."
echo "  - After first n8n start, open http://\$TAILSCALE_IP:\$N8N_PORT on Tailscale (or the Serve HTTPS URL if N8N_PUBLIC_URL is set) and create the owner account immediately."
  echo "  - Optional Tailscale Serve: https://<TAILSCALE_HOSTNAME>:8443 → http://\$TAILSCALE_IP:5678; set N8N_PUBLIC_URL / N8N_HOST / N8N_PROTOCOL=https / N8N_PROXY_HOPS=1. Keep N8N_METRIC_WEBHOOK_URL on http://\$TAILSCALE_IP:5678/webhook/..."
echo "  - Publish ports only on TAILSCALE_IP (never 0.0.0.0)."
echo "  - CD never runs on pull_request."
echo
