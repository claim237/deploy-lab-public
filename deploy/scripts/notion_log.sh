#!/usr/bin/env bash
# Append a deploy/canary result row to Notion. Skip with warning if unset.
# Usage:
#   notion_log.sh --sha <sha> --strategy blue-green|canary \
#     --result success|failure --rollback yes|no --duration <seconds>
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

SHA=""
STRATEGY=""
RESULT=""
ROLLBACK="no"
DURATION="0"

usage() {
  cat <<'EOF'
Usage: notion_log.sh --sha <sha> --strategy blue-green|canary \
  --result success|failure --rollback yes|no --duration <seconds>
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sha) SHA="${2:-}"; shift 2 ;;
    --strategy) STRATEGY="${2:-}"; shift 2 ;;
    --result) RESULT="${2:-}"; shift 2 ;;
    --rollback) ROLLBACK="${2:-}"; shift 2 ;;
    --duration) DURATION="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[[ -n "${SHA}" ]] || die "--sha is required"
case "${STRATEGY}" in blue-green|canary) ;; *) die "invalid --strategy" ;; esac
case "${RESULT}" in success|failure) ;; *) die "invalid --result" ;; esac
case "${ROLLBACK}" in yes|no) ;; *) die "invalid --rollback" ;; esac
[[ "${DURATION}" =~ ^[0-9]+$ ]] || die "invalid --duration"

require_cmd curl
require_cmd python3

# Prefer values already loaded via load_dotenv; allow late source of .env.
if [[ -z "${NOTION_TOKEN:-}" || -z "${NOTION_DEPLOY_DB_ID:-}" ]]; then
  if [[ -f "${ENV_FILE}" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "${ENV_FILE}"
    set +a
  fi
fi

if [[ -z "${NOTION_TOKEN:-}" || -z "${NOTION_DEPLOY_DB_ID:-}" ]]; then
  log "WARNING: Notion deploy log skipped (NOTION_TOKEN / NOTION_DEPLOY_DB_ID unset)"
  exit 0
fi

NOTION_API_BASE="${NOTION_API_BASE:-https://api.notion.com}"

body="$(
  SHA="${SHA}" STRATEGY="${STRATEGY}" RESULT="${RESULT}" \
  ROLLBACK="${ROLLBACK}" DURATION="${DURATION}" \
  NOTION_DEPLOY_DB_ID="${NOTION_DEPLOY_DB_ID}" python3 - <<'PY'
import json, os
from datetime import datetime, timezone

now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
db = os.environ["NOTION_DEPLOY_DB_ID"]
props = {
    "Name": {
        "title": [{"text": {"content": f"{os.environ['STRATEGY']} {os.environ['SHA'][:12]}"}}]
    },
    "Time": {"date": {"start": now}},
    "SHA": {"rich_text": [{"text": {"content": os.environ["SHA"]}}]},
    "Strategy": {"select": {"name": os.environ["STRATEGY"]}},
    "Result": {"select": {"name": os.environ["RESULT"]}},
    "Rollback": {"select": {"name": os.environ["ROLLBACK"]}},
    "Duration": {"number": int(os.environ["DURATION"])},
}
print(json.dumps({"parent": {"database_id": db}, "properties": props}))
PY
)"

set +e
# Token only in header; do not log body/response with token.
http_code="$(
  curl -sS -o /tmp/notion-log.out -w "%{http_code}" \
    -X POST "${NOTION_API_BASE}/v1/pages" \
    -H "Authorization: Bearer ${NOTION_TOKEN}" \
    -H "Notion-Version: 2022-06-28" \
    -H "Content-Type: application/json" \
    --data "${body}" \
    --max-time 20
)"
rc=$?
set -e
rm -f /tmp/notion-log.out

if (( rc != 0 )) || [[ "${http_code}" != 2* ]]; then
  log "WARNING: Notion deploy log failed http=${http_code:-?} rc=${rc}"
  exit 0
fi
log "notion deploy log written strategy=${STRATEGY} result=${RESULT}"
