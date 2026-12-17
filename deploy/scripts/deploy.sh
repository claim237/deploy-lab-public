#!/usr/bin/env bash
# Blue-Green deploy: roll the IDLE color to a new image SHA, health-check,
# switch traffic, keep the previous color running for instant rollback.
# Usage:
#   deploy.sh --sha <gitsha>
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/slot.sh"

SHA=""
SWITCHED=0
IDLE=""
PREV_ACTIVE=""
STARTED_AT="${SECONDS}"
ROLLED_BACK="no"

usage() {
  cat <<'EOF'
Usage: deploy.sh --sha <gitsha>
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sha)
      SHA="${2:-}"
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

[[ -n "${SHA}" ]] || die "--sha is required"
[[ "${SHA}" =~ ^[0-9a-fA-F]{7,40}$ ]] || die "invalid sha: ${SHA}"

require_cmd docker
require_cmd curl
require_cmd python3
load_dotenv
load_state

PREV_ACTIVE="${ACTIVE_COLOR}"
IDLE="$(other_color "${ACTIVE_COLOR}")"
IMAGE="${IMAGE_REPO}:${SHA}"
SERVICE="app_${IDLE}"

SUCCESS=0

revert_traffic() {
  log "reverting traffic to previous color=${PREV_ACTIVE}"
  "${SCRIPT_DIR}/switch.sh" --color "${PREV_ACTIVE}" --weight 100 || true
  SWITCHED=0
  ROLLED_BACK="yes"
}

cleanup_on_failure() {
  if (( SUCCESS == 1 )); then
    return 0
  fi
  if (( SWITCHED == 1 )); then
    revert_traffic
  fi
  if [[ -n "${IDLE}" ]]; then
    log "deploy failed; stopping idle color=${IDLE}"
    compose stop "${SERVICE}" || true
  fi
  elapsed=$((SECONDS - STARTED_AT))
  notify_discord DOWN "deploy FAILURE sha=${SHA} idle=${IDLE} rollback=${ROLLED_BACK}"
  log_notion_deploy "${SHA}" blue-green failure "${ROLLED_BACK}" "${elapsed}"
}
trap cleanup_on_failure ERR EXIT

notify_discord DOWN "deploy START sha=${SHA} active=${ACTIVE_COLOR} idle=${IDLE}"
log "deploy start sha=${SHA} active=${ACTIVE_COLOR} idle=${IDLE}"

prepare_stack_base
prepare_idle_image "${SHA}" "${IDLE}"

"${SCRIPT_DIR}/health.sh" \
  --target internal \
  --color "${IDLE}" \
  --version "${SHA}" \
  --timeout 120

"${SCRIPT_DIR}/switch.sh" --color "${IDLE}" --weight 100
SWITCHED=1

if ! "${SCRIPT_DIR}/health.sh" \
  --target public \
  --color "${IDLE}" \
  --version "${SHA}" \
  --timeout 60; then
  cleanup_on_failure
  trap - ERR EXIT
  die "public health check failed after switch"
fi

write_state "${IDLE}" "${PREV_ACTIVE}" "${SHA}"
SUCCESS=1
trap - ERR EXIT

elapsed=$((SECONDS - STARTED_AT))
log "deploy success active=${IDLE} previous=${PREV_ACTIVE} sha=${SHA} elapsed=${elapsed}s"
notify_discord DOWN "deploy SUCCESS sha=${SHA} active=${IDLE} elapsed=${elapsed}s"
log_notion_deploy "${SHA}" blue-green success no "${elapsed}"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "## deploy-lab Blue-Green"
    echo ""
    echo "| Field | Value |"
    echo "| --- | --- |"
    echo "| SHA | \`${SHA}\` |"
    echo "| Image | \`${IMAGE}\` |"
    echo "| New active | \`${IDLE}\` |"
    echo "| Previous | \`${PREV_ACTIVE}\` |"
    echo "| Elapsed | ${elapsed}s |"
  } >>"${GITHUB_STEP_SUMMARY}"
fi
