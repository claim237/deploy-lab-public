#!/usr/bin/env bash
# Usage: metric_gate.sh --color <blue|green> --sha <sha> --weight <0-100>
# Exit 0 = pass, non-zero = fail (caller should rollback).
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

COLOR=""
SHA=""
WEIGHT=""

usage() {
  cat <<'EOF'
Usage: metric_gate.sh --color blue|green --sha <sha> --weight <0-100>
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --color) COLOR="${2:-}"; shift 2 ;;
    --sha) SHA="${2:-}"; shift 2 ;;
    --weight) WEIGHT="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

case "${COLOR}" in blue|green) ;; *) die "invalid --color" ;; esac
[[ -n "${SHA}" ]] || die "--sha is required"
[[ "${WEIGHT}" =~ ^[0-9]+$ ]] || die "invalid --weight"

require_cmd curl
require_cmd python3

if [[ "${METRIC_GATE_DISABLED:-0}" == "1" ]]; then
  log "metric gate disabled (METRIC_GATE_DISABLED=1)"
  exit 0
fi

FAIL_CLOSED="${METRIC_GATE_FAIL_CLOSED:-1}"
WEBHOOK_URL="${N8N_METRIC_WEBHOOK_URL:-}"
SECRET="${N8N_METRIC_WEBHOOK_SECRET:-}"

if [[ -z "${WEBHOOK_URL}" || -z "${SECRET}" ]]; then
  log "metric gate skipped (N8N_METRIC_WEBHOOK_URL / N8N_METRIC_WEBHOOK_SECRET unset)"
  exit 0
fi

MAX_ERROR_RATE="${CANARY_MAX_ERROR_RATE:-0.05}"
MAX_P95_MS="${CANARY_MAX_P95_MS:-500}"

payload="$(
  COLOR="${COLOR}" SHA="${SHA}" WEIGHT="${WEIGHT}" \
  MAX_ERROR_RATE="${MAX_ERROR_RATE}" MAX_P95_MS="${MAX_P95_MS}" python3 - <<'PY'
import json, os
print(json.dumps({
    "color": os.environ["COLOR"],
    "sha": os.environ["SHA"],
    "weight": int(os.environ["WEIGHT"]),
    "max_error_rate": float(os.environ["MAX_ERROR_RATE"]),
    "max_p95_ms": float(os.environ["MAX_P95_MS"]),
}))
PY
)"

tmp_out="$(mktemp)"
tmp_code="$(mktemp)"
cleanup() { rm -f "${tmp_out}" "${tmp_code}"; }
trap cleanup EXIT

set +e
curl -sS -o "${tmp_out}" -w "%{http_code}" \
  -X POST "${WEBHOOK_URL}" \
  -H "Content-Type: application/json" \
  -H "X-Deploy-Lab-Secret: ${SECRET}" \
  --data "${payload}" \
  --max-time "${METRIC_GATE_TIMEOUT_SECONDS:-20}" \
  >"${tmp_code}"
curl_rc=$?
set -e

http_code="$(cat "${tmp_code}" 2>/dev/null || echo 000)"
body="$(cat "${tmp_out}" 2>/dev/null || true)"

if (( curl_rc != 0 )) || [[ "${http_code}" != 2* ]]; then
  log "metric gate unreachable http=${http_code} curl_rc=${curl_rc} body_bytes=${#body}"
  if [[ "${FAIL_CLOSED}" == "1" ]]; then
    die "metric gate unreachable (fail-closed)"
  fi
  log "WARNING: metric gate unreachable; continuing (fail-open)"
  exit 0
fi

if [[ -z "${body}" || "${body}" =~ ^[[:space:]]*$ ]]; then
  log "metric gate invalid response: empty body http=${http_code}"
  if [[ "${FAIL_CLOSED}" == "1" ]]; then
    die "metric gate empty response body (fail-closed) color=${COLOR} weight=${WEIGHT}"
  fi
  log "WARNING: metric gate empty body; continuing (fail-open)"
  exit 0
fi

parse_rc=0
parse_msg="$(
  BODY_FILE="${tmp_out}" python3 - <<'PY'
import json, os, sys

try:
    path = os.environ["BODY_FILE"]
    with open(path, encoding="utf-8") as f:
        raw = f.read()
    if not raw.strip():
        print("empty body")
        sys.exit(2)
    data = json.loads(raw)
    if not isinstance(data, dict):
        print("non-object JSON")
        sys.exit(2)
    passed = data.get("pass", data.get("ok", False))
    if not passed:
        err = data.get("error_rate")
        p95 = data.get("p95_ms")
        reason = data.get("reason", "gate returned pass=false")
        print(f"metric gate fail: {reason} error_rate={err} p95_ms={p95}")
        sys.exit(1)
    print("metric gate pass")
    sys.exit(0)
except json.JSONDecodeError as e:
    print(f"non-JSON body ({e.__class__.__name__})")
    sys.exit(2)
except OSError as e:
    print(f"unreadable body ({e.strerror})")
    sys.exit(2)
except Exception as e:
    print(f"parse error ({type(e).__name__})")
    sys.exit(2)
PY
)" || parse_rc=$?

case "${parse_rc}" in
  0)
    log "metric gate pass color=${COLOR} weight=${WEIGHT}"
    ;;
  1)
    log "${parse_msg}"
    die "metric gate failed for color=${COLOR} weight=${WEIGHT}"
    ;;
  *)
    log "metric gate invalid response: ${parse_msg:-parse failed} http=${http_code} body_bytes=${#body}"
    if [[ "${FAIL_CLOSED}" == "1" ]]; then
      die "metric gate non-JSON response (fail-closed) color=${COLOR} weight=${WEIGHT}"
    fi
    log "WARNING: metric gate non-JSON response; continuing (fail-open)"
    exit 0
    ;;
esac
