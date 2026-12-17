#!/usr/bin/env bash
# Shared idle-slot prepare helpers for deploy.sh / canary.sh.
# shellcheck shell=bash

prepare_stack_base() {
  # Never start/recreate nginx until upstream defines $canary_slot.
  ensure_upstream_split_format
  compose up -d socket-proxy
  compose up -d --force-recreate nginx
  # Observability sidecars (prometheus always; n8n only with secrets).
  prepare_observability
}

prepare_observability() {
  if [[ "${SKIP_OBS:-0}" == "1" ]]; then
    log "SKIP_OBS=1 — skipping prometheus/n8n"
    return 0
  fi
  # Profile "obs" = prometheus + nginx-exporter (+ n8n only with "n8n" profile).
  compose --profile obs up -d nginx-exporter prometheus || true
  if [[ "${SKIP_N8N:-0}" == "1" ]]; then
    log "SKIP_N8N=1 — not starting n8n"
    return 0
  fi
  if [[ -z "${N8N_ENCRYPTION_KEY:-}" || -z "${N8N_METRIC_WEBHOOK_SECRET:-}" ]]; then
    if [[ "${REQUIRE_N8N:-0}" == "1" ]]; then
      require_n8n_secrets
    fi
    log "WARNING: n8n secrets missing; skipping n8n start"
    return 0
  fi
  require_n8n_secrets
  compose --profile obs --profile n8n up -d n8n
}

prepare_idle_image() {
  local sha="$1"
  local idle="$2"
  local image="${IMAGE_REPO}:${sha}"

  if [[ "${idle}" == "blue" ]]; then
    update_env_pin APP_IMAGE_BLUE "${image}"
    update_env_pin APP_VERSION_BLUE "${sha}"
    update_env_pin FAIL_HEALTHZ_BLUE "${FAIL_HEALTHZ_BLUE:-0}"
  else
    update_env_pin APP_IMAGE_GREEN "${image}"
    update_env_pin APP_VERSION_GREEN "${sha}"
    update_env_pin FAIL_HEALTHZ_GREEN "${FAIL_HEALTHZ_GREEN:-0}"
  fi
  load_dotenv

  log "pulling and recreating app_${idle} with ${image}"
  # Bound the registry wait so offline/local tags do not hang forever.
  # Must use compose_timed (real `docker compose` argv) — `timeout compose`
  # cannot exec a bash function.
  pull_ok=0
  if compose_timed "${COMPOSE_PULL_TIMEOUT_SECONDS:-45}" pull "app_${idle}"; then
    pull_ok=1
  elif docker image inspect "${image}" >/dev/null 2>&1; then
    log "registry pull failed/timed out; using local image ${image}"
    pull_ok=1
  fi
  if (( pull_ok != 1 )); then
    die "image not available locally or in registry: ${image}"
  fi
  compose up -d --no-deps --pull never --force-recreate "app_${idle}"
  # App recreate gets a new Docker IP; refresh nginx so classic caches (if any)
  # and connections pick up the new address immediately.
  reload_nginx
}
