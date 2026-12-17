#!/usr/bin/env bash
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
export DEPLOY_ROOT="${DEPLOY_ROOT:-${REPO_ROOT}/deploy}"
COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-deploy-lab-metric-gate-it}"
export COMPOSE_PROJECT_NAME
HTTP_PORT="${HTTP_PORT:-18086}"
MOCK_PORT="${MOCK_PORT:-18087}"
TEST_IMAGE="${TEST_IMAGE:-ghcr.io/claim237/deploy-lab:metric-gate-it}"
BLUE_VERSION="version-blue"
MOCK_PID=""
MOCK_DIR=""

# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

cleanup() {
  log "metric-gate integration cleanup"
  if [[ -n "${MOCK_PID}" ]]; then
    kill "${MOCK_PID}" >/dev/null 2>&1 || true
    wait "${MOCK_PID}" 2>/dev/null || true
  fi
  compose down --remove-orphans >/dev/null 2>&1 || true
  rm -f "${DEPLOY_ROOT}/.env" "${DEPLOY_ROOT}/state.env" "${DEPLOY_ROOT}/alerts.env"
  rm -rf "${MOCK_DIR}"
}
trap cleanup EXIT

require_cmd docker
require_cmd curl
require_cmd python3

if [[ "${SKIP_DOCKER_BUILD:-0}" == "1" ]]; then
  docker image inspect "${TEST_IMAGE}" >/dev/null 2>&1 \
    || die "SKIP_DOCKER_BUILD=1 but image missing: ${TEST_IMAGE}"
  log "reusing existing ${TEST_IMAGE}"
else
  log "building ${TEST_IMAGE}"
  docker build \
    --build-arg APP_VERSION=metric-gate-it \
    -t "${TEST_IMAGE}" \
    "${REPO_ROOT}"
fi

MOCK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/metric-gate-mock.XXXXXX")"
MODE_FILE="${MOCK_DIR}/mode"
echo pass >"${MODE_FILE}"
CALLS_FILE="${MOCK_DIR}/calls"
: >"${CALLS_FILE}"
DISCORD_CALLS="${MOCK_DIR}/discord_calls"
: >"${DISCORD_CALLS}"
NOTION_CALLS="${MOCK_DIR}/notion_calls"
: >"${NOTION_CALLS}"

python3 - "${MOCK_PORT}" "${MODE_FILE}" "${CALLS_FILE}" "${DISCORD_CALLS}" "${NOTION_CALLS}" <<'PY' &
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

port = int(sys.argv[1])
mode_file, calls_file, discord_file, notion_file = sys.argv[2:6]

class H(BaseHTTPRequestHandler):
    def _read(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n)

    def do_POST(self):
        body = self._read()
        if self.path.startswith("/webhook/canary-metric-gate"):
            secret = self.headers.get("X-Deploy-Lab-Secret", "")
            with open(calls_file, "a", encoding="utf-8") as f:
                f.write(f"secret_len={len(secret)}\n")
            mode = open(mode_file, encoding="utf-8").read().strip()
            if secret != "test-secret":
                raw = b'{"pass":false,"reason":"unauthorized"}'
                self.send_response(401)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
                return
            if mode == "down":
                raw = b'{"pass":false}'
                self.send_response(503)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
                return
            if mode == "empty":
                # Repro: n8n 200 + Content-Type JSON + empty body
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            if mode == "nonjson":
                raw = b"not-json"
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
                return
            passed = mode == "pass"
            payload = {"pass": passed, "error_rate": 0.0 if passed else 0.9, "p95_ms": 10, "reason": "ok" if passed else "mock_fail"}
            raw = json.dumps(payload).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
            return
        if self.path.startswith("/discord/"):
            with open(discord_file, "a", encoding="utf-8") as f:
                f.write(self.path + "\n")
            self.send_response(204)
            self.end_headers()
            return
        if self.path.startswith("/v1/pages"):
            with open(notion_file, "a", encoding="utf-8") as f:
                f.write("page\n")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"id":"mock"}')
            return
        self.send_response(404)
        self.end_headers()

    def log_message(self, fmt, *args):
        return

HTTPServer(("127.0.0.1", port), H).serve_forever()
PY
MOCK_PID=$!
sleep 0.5

cat >"${DEPLOY_ROOT}/.env" <<EOF
TAILSCALE_IP=127.0.0.1
HTTP_PORT=${HTTP_PORT}
APP_IMAGE=${TEST_IMAGE}
APP_VERSION=metric-gate-it
APP_IMAGE_BLUE=${TEST_IMAGE}
APP_IMAGE_GREEN=${TEST_IMAGE}
APP_VERSION_BLUE=${BLUE_VERSION}
APP_VERSION_GREEN=${BLUE_VERSION}
FAIL_HEALTHZ_BLUE=0
FAIL_HEALTHZ_GREEN=0
SKIP_OBS=1
SKIP_N8N=1
N8N_METRIC_WEBHOOK_URL=http://127.0.0.1:${MOCK_PORT}/webhook/canary-metric-gate
N8N_METRIC_WEBHOOK_SECRET=test-secret
METRIC_GATE_FAIL_CLOSED=1
NOTION_TOKEN=mock-token
NOTION_DEPLOY_DB_ID=00000000-0000-0000-0000-000000000001
NOTION_API_BASE=http://127.0.0.1:${MOCK_PORT}
EOF
chmod 600 "${DEPLOY_ROOT}/.env"

cat >"${DEPLOY_ROOT}/alerts.env" <<EOF
DISCORD_WEBHOOK_DOWN=http://127.0.0.1:${MOCK_PORT}/discord/DOWN
DISCORD_WEBHOOK_TEMP=http://127.0.0.1:${MOCK_PORT}/discord/TEMP
DISCORD_WEBHOOK_DISK=http://127.0.0.1:${MOCK_PORT}/discord/DISK
EOF
chmod 600 "${DEPLOY_ROOT}/alerts.env"

write_state blue green ""
install -d -m 755 "${DEPLOY_ROOT}/nginx/upstreams"
write_upstream_split blue 100

load_dotenv
log "starting app stack (no obs profile)"
compose up -d --force-recreate socket-proxy app_blue app_green nginx

"${SCRIPT_DIR}/health.sh" --target public --color blue --version "${BLUE_VERSION}" --timeout 90

log "=== metric_gate pass ==="
echo pass >"${MODE_FILE}"
"${SCRIPT_DIR}/metric_gate.sh" --color green --sha cafebabe --weight 10

log "=== metric_gate forced fail ==="
echo fail >"${MODE_FILE}"
set +e
fail_out="$("${SCRIPT_DIR}/metric_gate.sh" --color green --sha cafebabe --weight 10 2>&1)"
fail_rc=$?
set -e
(( fail_rc != 0 )) || die "expected metric gate fail"
[[ "${fail_out}" != *Traceback* ]] || die "forced fail logged a Python traceback"

log "=== metric_gate empty body fail-closed ==="
echo empty >"${MODE_FILE}"
set +e
empty_out="$("${SCRIPT_DIR}/metric_gate.sh" --color green --sha cafebabe --weight 10 2>&1)"
empty_rc=$?
set -e
(( empty_rc != 0 )) || die "expected fail-closed on empty body"
[[ "${empty_out}" == *"empty"* ]] || die "expected empty-body log line, got: ${empty_out}"
[[ "${empty_out}" != *Traceback* ]] || die "empty body logged a Python traceback"
[[ "${empty_out}" != *test-secret* ]] || die "secret leaked in empty-body logs"

log "=== metric_gate non-JSON body fail-closed ==="
echo nonjson >"${MODE_FILE}"
set +e
nonjson_out="$("${SCRIPT_DIR}/metric_gate.sh" --color green --sha cafebabe --weight 10 2>&1)"
nonjson_rc=$?
set -e
(( nonjson_rc != 0 )) || die "expected fail-closed on non-JSON body"
[[ "${nonjson_out}" == *"non-JSON"* || "${nonjson_out}" == *"invalid response"* ]] \
  || die "expected non-JSON log line, got: ${nonjson_out}"
[[ "${nonjson_out}" != *Traceback* ]] || die "non-JSON logged a Python traceback"

log "=== metric_gate unreachable fail-closed ==="
echo down >"${MODE_FILE}"
set +e
"${SCRIPT_DIR}/metric_gate.sh" --color green --sha cafebabe --weight 50
down_rc=$?
set -e
(( down_rc != 0 )) || die "expected fail-closed on unreachable mock"

log "=== canary rollback when metric gate fails ==="
echo pass >"${MODE_FILE}"
CANARY_SHA="cafebabe01"
docker tag "${TEST_IMAGE}" "${IMAGE_REPO}:${CANARY_SHA}"
update_env_pin APP_IMAGE_GREEN "${IMAGE_REPO}:${CANARY_SHA}"
update_env_pin APP_VERSION_GREEN "${CANARY_SHA}"
load_dotenv
compose up -d --no-deps --force-recreate app_green
write_state blue green ""

echo fail >"${MODE_FILE}"
set +e
SKIP_OBS=1 SKIP_N8N=1 \
CANARY_BAKE_SECONDS=1 \
CANARY_SAMPLE_N=20 \
CANARY_MAX_ERROR_RATE=0.2 \
CANARY_MAX_P95_MS=2000 \
CANARY_CHECK_DISTRIBUTION=0 \
  "${SCRIPT_DIR}/canary.sh" --sha "${CANARY_SHA}" --steps "10" --bake-seconds 1
canary_rc=$?
set -e
(( canary_rc != 0 )) || die "expected canary to rollback on metric gate fail"

"${SCRIPT_DIR}/health.sh" --target public --color blue --version "${BLUE_VERSION}" --timeout 30

[[ -s "${DISCORD_CALLS}" ]] || die "expected discord mock calls"
grep -q DOWN "${DISCORD_CALLS}" || die "expected DOWN channel hit"

"${SCRIPT_DIR}/alert.sh" --channel TEMP --message "metric-gate-it temp probe"
grep -q TEMP "${DISCORD_CALLS}" || die "expected TEMP discord call"

load_dotenv
"${SCRIPT_DIR}/notion_log.sh" \
  --sha cafebabe01 \
  --strategy canary \
  --result failure \
  --rollback yes \
  --duration 3
[[ -s "${NOTION_CALLS}" ]] || die "expected notion mock call"

log "metric-gate integration OK"
