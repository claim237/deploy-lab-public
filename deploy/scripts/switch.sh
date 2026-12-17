#!/usr/bin/env bash
# Rewrite upstream-active.conf (split_clients) and reload nginx.
# Usage:
#   switch.sh --color blue                 # 100% blue
#   switch.sh --color green --weight 10    # 10% green / 90% other (canary)
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

COLOR=""
WEIGHT=100

usage() {
  cat <<'EOF'
Usage: switch.sh --color blue|green [--weight 0-100]
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --color)
      COLOR="${2:-}"
      shift 2
      ;;
    --weight)
      WEIGHT="${2:-}"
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
case "${COLOR}" in blue|green) ;; *) die "invalid --color" ;; esac
[[ "${WEIGHT}" =~ ^[0-9]+$ ]] || die "invalid --weight"
(( WEIGHT >= 0 && WEIGHT <= 100 )) || die "--weight must be 0-100"

require_cmd docker
load_dotenv

OTHER="$(other_color "${COLOR}")"
log "switching upstream color=${COLOR} weight=${WEIGHT} (other=${OTHER} weight=$((100 - WEIGHT)))"

write_upstream_split "${COLOR}" "${WEIGHT}"

compose exec -T nginx cat /etc/nginx/upstreams/upstream-active.conf | grep -q "color=${COLOR}" \
  || die "nginx container does not see updated upstream-active.conf (bind-mount stale?)"

reload_nginx
