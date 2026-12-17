#!/usr/bin/env bash
# Instant rollback: switch nginx back to PREVIOUS_COLOR if that slot is healthy.
# Usage: rollback.sh
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

STARTED_AT="${SECONDS}"

require_cmd docker
require_cmd curl
require_cmd python3
load_dotenv
load_state

TARGET="${PREVIOUS_COLOR}"
[[ -n "${TARGET}" ]] || die "PREVIOUS_COLOR missing from state"
case "${TARGET}" in blue|green) ;; *) die "invalid PREVIOUS_COLOR" ;; esac

# Resolve expected version from the target slot's env pin.
load_dotenv
if [[ "${TARGET}" == "blue" ]]; then
  EXPECTED_VERSION="${APP_VERSION_BLUE:-}"
else
  EXPECTED_VERSION="${APP_VERSION_GREEN:-}"
fi
[[ -n "${EXPECTED_VERSION}" ]] || die "no APP_VERSION for rollback target ${TARGET}"

log "rollback start from=${ACTIVE_COLOR} to=${TARGET} version=${EXPECTED_VERSION}"

compose up -d --no-deps "app_${TARGET}"

"${SCRIPT_DIR}/health.sh" \
  --target internal \
  --color "${TARGET}" \
  --version "${EXPECTED_VERSION}" \
  --timeout 90

"${SCRIPT_DIR}/switch.sh" --color "${TARGET}" --weight 100

"${SCRIPT_DIR}/health.sh" \
  --target public \
  --color "${TARGET}" \
  --version "${EXPECTED_VERSION}" \
  --timeout 60

write_state "${TARGET}" "${ACTIVE_COLOR}" "${EXPECTED_VERSION}"

elapsed=$((SECONDS - STARTED_AT))
log "rollback success active=${TARGET} previous=${ACTIVE_COLOR} sha=${EXPECTED_VERSION} elapsed=${elapsed}s"
notify_discord DOWN "rollback SUCCESS to=${TARGET} sha=${EXPECTED_VERSION} elapsed=${elapsed}s"
log_notion_deploy "${EXPECTED_VERSION}" blue-green success yes "${elapsed}"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "## deploy-lab rollback"
    echo ""
    echo "| Field | Value |"
    echo "| --- | --- |"
    echo "| New active | \`${TARGET}\` |"
    echo "| Previous | \`${ACTIVE_COLOR}\` |"
    echo "| Version | \`${EXPECTED_VERSION}\` |"
    echo "| Elapsed | ${elapsed}s |"
  } >>"${GITHUB_STEP_SUMMARY}"
fi
