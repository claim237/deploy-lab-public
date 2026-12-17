#!/usr/bin/env bash
# Usage: import-n8n-workflow.sh [--workflow path] [--no-activate]
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

WORKFLOW="${SCRIPT_DIR}/../n8n/canary-metric-gate.workflow.json"
ACTIVATE=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --workflow) WORKFLOW="${2:-}"; shift 2 ;;
    --no-activate) ACTIVATE=0; shift ;;
    -h|--help)
      echo "Usage: import-n8n-workflow.sh [--workflow path] [--no-activate]"
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
done

[[ -f "${WORKFLOW}" ]] || die "workflow file missing: ${WORKFLOW}"
require_cmd curl
require_cmd python3
load_dotenv
require_n8n_secrets

N8N_PORT="${N8N_PORT:-5678}"
BASE_URL="${N8N_API_BASE:-http://${TAILSCALE_IP}:${N8N_PORT}}"

if [[ -z "${N8N_API_KEY:-}" ]]; then
  die "set N8N_API_KEY in ${ENV_FILE} (n8n → Settings → API) to import workflows"
fi

log "importing workflow into n8n at ${BASE_URL} (credentials not logged)"

tmp_list="$(mktemp)"
tmp_body="$(mktemp)"
tmp_out="$(mktemp)"
cleanup() { rm -f "${tmp_list}" "${tmp_body}" "${tmp_out}"; }
trap cleanup EXIT

list_code="$(
  curl -sS -o "${tmp_list}" -w "%{http_code}" \
    -H "X-N8N-API-KEY: ${N8N_API_KEY}" \
    "${BASE_URL}/api/v1/workflows?limit=250" \
    --max-time 30
)"
[[ "${list_code}" == 2* ]] || die "n8n workflow list failed http=${list_code}"

python3 - "${WORKFLOW}" "${tmp_list}" "${tmp_body}" <<'PY'
import json, sys

wf_path, list_path, out_path = sys.argv[1:4]
with open(wf_path, encoding="utf-8") as f:
    wf = json.load(f)
name = wf.get("name", "deploy-lab canary metric gate")
payload = {
    "name": name,
    "nodes": wf["nodes"],
    "connections": wf["connections"],
    "settings": wf.get("settings") or {},
}
with open(list_path, encoding="utf-8") as f:
    listing = json.load(f)
data = listing.get("data", listing) if isinstance(listing, dict) else listing
if not isinstance(data, list):
    data = []
matches = [w for w in data if isinstance(w, dict) and w.get("name") == name]
ids = [str(w["id"]) for w in matches if w.get("id") is not None]
with open(out_path, "w", encoding="utf-8") as f:
    json.dump({"name": name, "payload": payload, "ids": ids}, f)
PY

WF_NAME="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["name"])' "${tmp_body}")"
EXISTING_IDS=()
while IFS= read -r id; do
  [[ -n "${id}" ]] && EXISTING_IDS+=("${id}")
done < <(python3 -c 'import json,sys; print("\n".join(json.load(open(sys.argv[1]))["ids"]))' "${tmp_body}")
PAYLOAD="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["payload"]))' "${tmp_body}")"

workflow_id=""
if ((${#EXISTING_IDS[@]} > 0)); then
  workflow_id="${EXISTING_IDS[0]}"
  log "updating existing workflow name=${WF_NAME} id=${workflow_id}"
  http_code="$(
    curl -sS -o "${tmp_out}" -w "%{http_code}" \
      -X PUT "${BASE_URL}/api/v1/workflows/${workflow_id}" \
      -H "Content-Type: application/json" \
      -H "X-N8N-API-KEY: ${N8N_API_KEY}" \
      --data "${PAYLOAD}" \
      --max-time 30
  )"
  [[ "${http_code}" == 2* ]] || die "n8n workflow update failed http=${http_code}"

  if ((${#EXISTING_IDS[@]} > 1)); then
    for dup_id in "${EXISTING_IDS[@]:1}"; do
      [[ -n "${dup_id}" ]] || continue
      log "deleting duplicate workflow id=${dup_id}"
      del_code="$(
        curl -sS -o /dev/null -w "%{http_code}" \
          -X DELETE "${BASE_URL}/api/v1/workflows/${dup_id}" \
          -H "X-N8N-API-KEY: ${N8N_API_KEY}" \
          --max-time 30
      )"
      [[ "${del_code}" == 2* || "${del_code}" == "404" ]] \
        || log "WARNING: duplicate delete http=${del_code} id=${dup_id}"
    done
  fi
else
  log "creating workflow name=${WF_NAME}"
  http_code="$(
    curl -sS -o "${tmp_out}" -w "%{http_code}" \
      -X POST "${BASE_URL}/api/v1/workflows" \
      -H "Content-Type: application/json" \
      -H "X-N8N-API-KEY: ${N8N_API_KEY}" \
      --data "${PAYLOAD}" \
      --max-time 30
  )"
  [[ "${http_code}" == 2* ]] || die "n8n workflow import failed http=${http_code}"
  workflow_id="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("id",""))' "${tmp_out}")"
  [[ -n "${workflow_id}" ]] || die "n8n create response missing workflow id"
fi

if [[ "${ACTIVATE}" == "1" ]]; then
  log "activating workflow id=${workflow_id}"
  act_code="$(
    curl -sS -o "${tmp_out}" -w "%{http_code}" \
      -X POST "${BASE_URL}/api/v1/workflows/${workflow_id}/activate" \
      -H "Content-Type: application/json" \
      -H "X-N8N-API-KEY: ${N8N_API_KEY}" \
      --data '{}' \
      --max-time 30
  )"
  if [[ "${act_code}" == 2* ]]; then
    log "n8n workflow active id=${workflow_id}"
  else
    log "WARNING: activate http=${act_code}; enable Active in the n8n UI if the webhook is inactive"
  fi
fi

log "n8n workflow imported id=${workflow_id}"
log "webhook path: /webhook/canary-metric-gate"
