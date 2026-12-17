#!/usr/bin/env bash
# Canary deploy: idle slot gets the new SHA, then nginx weights 10→50→100
# with bake windows and error/latency gates (+ n8n/Prometheus metric gate).
# On gate failure, restore 100% to the previous color.
# Usage:
#   canary.sh --sha <gitsha> [--steps 10,50,100] [--bake-seconds 60]
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/slot.sh"

SHA=""
STEPS_CSV="${CANARY_STEPS:-10,50,100}"
BAKE_SECONDS="${CANARY_BAKE_SECONDS:-60}"
SAMPLE_N="${CANARY_SAMPLE_N:-40}"
MAX_ERROR_RATE="${CANARY_MAX_ERROR_RATE:-0.05}"
MAX_P95_MS="${CANARY_MAX_P95_MS:-500}"
DIST_TOLERANCE="${CANARY_DISTRIBUTION_TOLERANCE:-25}"
CHECK_DISTRIBUTION="${CANARY_CHECK_DISTRIBUTION:-1}"

SWITCHED=0
IDLE=""
PREV_ACTIVE=""
STARTED_AT="${SECONDS}"
ROLLED_BACK="no"

usage() {
  cat <<'EOF'
Usage: canary.sh --sha <gitsha> [--steps 10,50,100] [--bake-seconds 60]
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sha)
      SHA="${2:-}"
      shift 2
      ;;
    --steps)
      STEPS_CSV="${2:-}"
      shift 2
      ;;
    --bake-seconds)
      BAKE_SECONDS="${2:-}"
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
[[ "${BAKE_SECONDS}" =~ ^[0-9]+$ ]] || die "invalid --bake-seconds"

require_cmd docker
require_cmd curl
require_cmd python3
load_dotenv
load_state

PREV_ACTIVE="${ACTIVE_COLOR}"
IDLE="$(other_color "${ACTIVE_COLOR}")"
IMAGE="${IMAGE_REPO}:${SHA}"
SERVICE="app_${IDLE}"

IFS=',' read -r -a STEPS <<<"${STEPS_CSV}"
(( ${#STEPS[@]} > 0 )) || die "empty --steps"

SUCCESS=0

revert_traffic() {
  log "canary failed; restoring 100% to previous color=${PREV_ACTIVE}"
  "${SCRIPT_DIR}/switch.sh" --color "${PREV_ACTIVE}" --weight 100 || true
  SWITCHED=0
  ROLLED_BACK="yes"
}

fail_canary() {
  local msg="$1"
  if (( SWITCHED == 1 )); then
    revert_traffic
  fi
  if [[ -n "${IDLE}" ]]; then
    log "stopping idle color=${IDLE}"
    compose stop "${SERVICE}" || true
  fi
  elapsed=$((SECONDS - STARTED_AT))
  notify_discord DOWN "canary FAILURE sha=${SHA} idle=${IDLE} rollback=${ROLLED_BACK}: ${msg}"
  log_notion_deploy "${SHA}" canary failure "${ROLLED_BACK}" "${elapsed}"
  trap - ERR EXIT
  die "${msg}"
}

cleanup_on_failure() {
  if (( SUCCESS == 1 )); then
    return 0
  fi
  if (( SWITCHED == 1 )); then
    revert_traffic
  fi
  if [[ -n "${IDLE}" ]]; then
    log "stopping idle color=${IDLE}"
    compose stop "${SERVICE}" || true
  fi
  elapsed=$((SECONDS - STARTED_AT))
  notify_discord DOWN "canary FAILURE sha=${SHA} idle=${IDLE} rollback=${ROLLED_BACK}"
  log_notion_deploy "${SHA}" canary failure "${ROLLED_BACK}" "${elapsed}"
}
trap cleanup_on_failure ERR EXIT

notify_discord DOWN "canary START sha=${SHA} active=${PREV_ACTIVE} idle=${IDLE} steps=${STEPS_CSV}"
log "canary start sha=${SHA} active=${PREV_ACTIVE} idle=${IDLE} steps=${STEPS_CSV} bake=${BAKE_SECONDS}s"

prepare_stack_base
prepare_idle_image "${SHA}" "${IDLE}"

"${SCRIPT_DIR}/health.sh" \
  --target internal \
  --color "${IDLE}" \
  --version "${SHA}" \
  --timeout 120

# Test hook: after idle is known-healthy, flip FAIL_HEALTHZ so the first
# public gate observes errors and must auto-rollback.
if [[ "${CANARY_INJECT_FAIL:-0}" == "1" ]]; then
  log "CANARY_INJECT_FAIL=1 — enabling FAIL_HEALTHZ on ${IDLE}"
  if [[ "${IDLE}" == "blue" ]]; then
    update_env_pin FAIL_HEALTHZ_BLUE 1
  else
    update_env_pin FAIL_HEALTHZ_GREEN 1
  fi
  load_dotenv
  compose up -d --no-deps --force-recreate "${SERVICE}"
  reload_nginx
  sleep 2
fi

run_gate() {
  local weight="$1"
  local url="http://${TAILSCALE_IP}:${HTTP_PORT}/healthz"
  local args=(--url "${url}" --n "${SAMPLE_N}" --json)
  if [[ "${CHECK_DISTRIBUTION}" == "1" ]]; then
    args+=(--expect-canary-pct "${weight}" --canary-color "${IDLE}")
  fi

  local report
  set +e
  CANARY_DISTRIBUTION_TOLERANCE="${DIST_TOLERANCE}" \
    report="$("${SCRIPT_DIR}/sample-distribution.sh" "${args[@]}")"
  local rc=$?
  set -e
  printf '%s\n' "${report}"

  if ! python3 - "${report}" "${MAX_ERROR_RATE}" "${MAX_P95_MS}" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
max_err = float(sys.argv[2])
max_p95 = float(sys.argv[3])
if d["error_rate"] > max_err:
    raise SystemExit(f"error_rate {d['error_rate']} > {max_err}")
if d["p95_ms"] > max_p95:
    raise SystemExit(f"p95_ms {d['p95_ms']} > {max_p95}")
PY
  then
    fail_canary "canary error/latency gate failed at weight=${weight}"
  fi

  # rc==2 means distribution mismatch when CHECK_DISTRIBUTION=1
  if (( rc == 2 )); then
    fail_canary "canary distribution gate failed at weight=${weight}"
  fi
  if (( rc != 0 )); then
    fail_canary "canary sample failed rc=${rc}"
  fi

  # Prometheus / n8n metric gate (fail-closed by default when configured).
  if ! "${SCRIPT_DIR}/metric_gate.sh" \
    --color "${IDLE}" \
    --sha "${SHA}" \
    --weight "${weight}"; then
    fail_canary "canary metric gate failed at weight=${weight}"
  fi
}

for weight in "${STEPS[@]}"; do
  [[ "${weight}" =~ ^[0-9]+$ ]] || die "invalid step weight: ${weight}"
  (( weight >= 0 && weight <= 100 )) || die "step weight out of range: ${weight}"

  log "canary step weight=${weight}% → color=${IDLE}"
  "${SCRIPT_DIR}/switch.sh" --color "${IDLE}" --weight "${weight}"
  SWITCHED=1

  log "bake ${BAKE_SECONDS}s at weight=${weight}"
  sleep "${BAKE_SECONDS}"

  log "gate at weight=${weight}"
  run_gate "${weight}"
done

write_state "${IDLE}" "${PREV_ACTIVE}" "${SHA}"
SUCCESS=1
trap - ERR EXIT

elapsed=$((SECONDS - STARTED_AT))
log "canary success active=${IDLE} previous=${PREV_ACTIVE} sha=${SHA} elapsed=${elapsed}s"
notify_discord DOWN "canary SUCCESS sha=${SHA} active=${IDLE} elapsed=${elapsed}s"
log_notion_deploy "${SHA}" canary success no "${elapsed}"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "## deploy-lab canary"
    echo ""
    echo "| Field | Value |"
    echo "| --- | --- |"
    echo "| SHA | \`${SHA}\` |"
    echo "| Image | \`${IMAGE}\` |"
    echo "| New active | \`${IDLE}\` |"
    echo "| Previous | \`${PREV_ACTIVE}\` |"
    echo "| Steps | \`${STEPS_CSV}\` |"
    echo "| Bake seconds | ${BAKE_SECONDS} |"
    echo "| Elapsed | ${elapsed}s |"
  } >>"${GITHUB_STEP_SUMMARY}"
fi
