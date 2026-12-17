#!/usr/bin/env bash
# Discord alerts. Webhook URLs live in alerts.env (mode 600) — never print them.
# Usage: alert.sh --channel DOWN|TEMP|DISK --message "text"
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

CHANNEL=""
MESSAGE=""

usage() {
  cat <<'EOF'
Usage: alert.sh --channel DOWN|TEMP|DISK --message <text>
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --channel)
      CHANNEL="${2:-}"
      shift 2
      ;;
    --message)
      MESSAGE="${2:-}"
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

case "${CHANNEL}" in
  DOWN|TEMP|DISK) ;;
  *) die "invalid --channel (want DOWN|TEMP|DISK)" ;;
esac
[[ -n "${MESSAGE}" ]] || die "--message is required"

require_cmd curl
require_cmd python3

if ! load_alerts; then
  log "alert skipped (alerts.env unavailable)"
  exit 0
fi

url_var="DISCORD_WEBHOOK_${CHANNEL}"
webhook_url="${!url_var:-}"
if [[ -z "${webhook_url}" ]]; then
  log "alert skipped (no webhook configured for ${CHANNEL})"
  exit 0
fi

# Build JSON without embedding the webhook URL in logs or argv beyond curl.
payload="$(MESSAGE="${MESSAGE}" CHANNEL="${CHANNEL}" python3 - <<'PY'
import json, os
print(json.dumps({
    "content": f"[deploy-lab/{os.environ['CHANNEL']}] {os.environ['MESSAGE'][:1800]}"
}))
PY
)"

# Do not log webhook_url or curl verbose output.
set +e
curl -fsS -X POST \
  -H "Content-Type: application/json" \
  --data "${payload}" \
  --max-time 10 \
  "${webhook_url}" >/dev/null 2>&1
rc=$?
set -e

if (( rc != 0 )); then
  log "WARNING: discord alert delivery failed channel=${CHANNEL} rc=${rc}"
  exit 0
fi
log "discord alert sent channel=${CHANNEL}"
