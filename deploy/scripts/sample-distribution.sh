#!/usr/bin/env bash
# Sample public /healthz through nginx and report color mix / errors / p95.
# Usage:
#   sample-distribution.sh [--url URL] [--n 40] [--expect-canary-pct 10] [--canary-color green] [--json]
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

N="${CANARY_SAMPLE_N:-40}"
URL=""
EXPECT_PCT=""
CANARY_COLOR=""
TOLERANCE="${CANARY_DISTRIBUTION_TOLERANCE:-25}"
JSON_OUT=0

usage() {
  cat <<'EOF'
Usage: sample-distribution.sh [--url URL] [--n N] [--expect-canary-pct PCT] [--canary-color blue|green] [--json]
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --url)
      URL="${2:-}"
      shift 2
      ;;
    --n)
      N="${2:-}"
      shift 2
      ;;
    --expect-canary-pct)
      EXPECT_PCT="${2:-}"
      shift 2
      ;;
    --canary-color)
      CANARY_COLOR="${2:-}"
      shift 2
      ;;
    --json)
      JSON_OUT=1
      shift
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

require_cmd curl
require_cmd python3

if [[ -z "${URL}" ]]; then
  load_dotenv
  URL="http://${TAILSCALE_IP}:${HTTP_PORT}/healthz"
fi

[[ "${N}" =~ ^[1-9][0-9]*$ ]] || die "invalid --n"

SAMPLES="$(mktemp)"
RESULT="$(mktemp)"
trap 'rm -f "${SAMPLES}" "${RESULT}"' EXIT
: >"${SAMPLES}"

i=0
while (( i < N )); do
  hdr="$(mktemp)"
  # Portable timing (macOS date lacks %N).
  read -r code latency_ms < <(
    python3 - "${URL}" "${hdr}" <<'PY'
import subprocess, sys, time
url, hdr = sys.argv[1], sys.argv[2]
start = time.perf_counter()
try:
    p = subprocess.run(
        ["curl", "-sS", "-o", "/dev/null", "-D", hdr, "-w", "%{http_code}",
         "--max-time", "5", url],
        check=False, capture_output=True, text=True,
    )
    code = (p.stdout or "000").strip() or "000"
except OSError:
    code = "000"
ms = max(0, int((time.perf_counter() - start) * 1000))
print(code, ms)
PY
  )
  served="$(awk 'BEGIN{IGNORECASE=1} tolower($1)=="x-served-by:" {gsub(/\r/,"",$2); print $2; exit}' "${hdr}")"
  rm -f "${hdr}"
  printf '%s %s %s\n' "${code}" "${latency_ms}" "${served:-unknown}" >>"${SAMPLES}"
  i=$((i + 1))
done

N="${N}" EXPECT_PCT="${EXPECT_PCT}" CANARY_COLOR="${CANARY_COLOR}" TOLERANCE="${TOLERANCE}" \
  python3 - "${SAMPLES}" "${RESULT}" <<'PY'
import json, math, os, sys
from collections import Counter

src, dst = sys.argv[1], sys.argv[2]
rows = []
with open(src, encoding="utf-8") as fh:
    for line in fh:
        parts = line.strip().split(" ", 2)
        if len(parts) < 3:
            continue
        code, ms, color = parts[0], int(parts[1]), parts[2]
        rows.append((int(code), ms, color))

n = len(rows) or 1
errors = sum(1 for code, _, _ in rows if code < 200 or code >= 300)
latencies = sorted(ms for _, ms, _ in rows)
idx = min(len(latencies) - 1, max(0, math.ceil(0.95 * len(latencies)) - 1)) if latencies else 0
p95 = latencies[idx] if latencies else 0
colors = Counter(color for _, _, color in rows)
error_rate = errors / n

expect = os.environ.get("EXPECT_PCT") or ""
canary = os.environ.get("CANARY_COLOR") or ""
tolerance = float(os.environ.get("TOLERANCE") or "25")
dist_ok = True
observed_pct = None
if expect and canary:
    observed = colors.get(canary, 0)
    observed_pct = 100.0 * observed / n
    want = float(expect)
    dist_ok = abs(observed_pct - want) <= tolerance

out = {
    "n": n,
    "error_count": errors,
    "error_rate": round(error_rate, 4),
    "p95_ms": p95,
    "colors": dict(colors),
    "observed_canary_pct": None if observed_pct is None else round(observed_pct, 2),
    "expected_canary_pct": float(expect) if expect else None,
    "distribution_ok": dist_ok,
}
with open(dst, "w", encoding="utf-8") as fh:
    json.dump(out, fh)
print(json.dumps(out))
sys.exit(0 if dist_ok else 2)
PY
rc=$?

if (( JSON_OUT == 0 )); then
  python3 - "${RESULT}" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
print(
    f"samples={d['n']} errors={d['error_count']} "
    f"error_rate={d['error_rate']} p95_ms={d['p95_ms']}",
    file=sys.stderr,
)
print("colors:", " ".join(f"{k}={v}" for k, v in sorted(d["colors"].items())), file=sys.stderr)
if d.get("expected_canary_pct") is not None:
    print(
        f"canary_pct observed={d['observed_canary_pct']} "
        f"expected={d['expected_canary_pct']} ok={d['distribution_ok']}",
        file=sys.stderr,
    )
PY
fi

exit "${rc}"
