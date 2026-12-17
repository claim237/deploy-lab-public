#!/usr/bin/env bash
# Wait for /healthz to report expected version and color.
# Usage:
#   health.sh --target internal --color green --version SHA [--timeout 90]
#   health.sh --target public --color green --version SHA [--timeout 30]
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

TARGET="internal"
COLOR=""
VERSION=""
TIMEOUT_SEC=90
INTERVAL_SEC=2

usage() {
  cat <<'EOF'
Usage: health.sh --target internal|public --color blue|green --version SHA [--timeout SEC]
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target)
      TARGET="${2:-}"
      shift 2
      ;;
    --color)
      COLOR="${2:-}"
      shift 2
      ;;
    --version)
      VERSION="${2:-}"
      shift 2
      ;;
    --timeout)
      TIMEOUT_SEC="${2:-}"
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

[[ -n "${COLOR}" ]] || die "--color is required"
[[ -n "${VERSION}" ]] || die "--version is required"
case "${COLOR}" in blue|green) ;; *) die "invalid --color" ;; esac
case "${TARGET}" in internal|public) ;; *) die "invalid --target" ;; esac

require_cmd docker
require_cmd python3
load_dotenv

fetch_healthz() {
  if [[ "${TARGET}" == "internal" ]]; then
    # Hit the slot over the compose network from inside its own container.
    compose exec -T "app_${COLOR}" curl -fsS "http://127.0.0.1:8000/healthz"
  else
    curl -fsS --max-time 5 "http://${TAILSCALE_IP}:${HTTP_PORT}/healthz"
  fi
}

check_payload() {
  local body="$1"
  COLOR="${COLOR}" VERSION="${VERSION}" python3 -c '
import json, os, sys
data = json.loads(sys.stdin.read())
want_color = os.environ["COLOR"]
want_version = os.environ["VERSION"]
ok = (
    data.get("status") == "ok"
    and data.get("color") == want_color
    and data.get("version") == want_version
)
sys.exit(0 if ok else 1)
' <<<"${body}"
}

log "waiting for ${TARGET} healthz color=${COLOR} version=${VERSION} (timeout=${TIMEOUT_SEC}s)"
deadline=$((SECONDS + TIMEOUT_SEC))
last_err="no response yet"
while (( SECONDS < deadline )); do
  if body="$(fetch_healthz 2>/dev/null)"; then
    if check_payload "${body}"; then
      log "healthz ok: ${body}"
      printf '%s\n' "${body}"
      exit 0
    fi
    last_err="unexpected payload: ${body}"
  else
    last_err="fetch failed"
  fi
  sleep "${INTERVAL_SEC}"
done

die "health check timed out (${TARGET} color=${COLOR} version=${VERSION}): ${last_err}"
