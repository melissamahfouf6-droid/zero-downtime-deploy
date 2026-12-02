#!/usr/bin/env bash
# Blue/green cutover.
#
# The color recorded in STATE_DIR is the one Nginx is sending traffic to.
# This script starts the other color, and only rewrites the upstream after
# /health succeeds. A failed health check or a failed reload removes the new
# container and leaves the previous color in place.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_DIR="${STATE_DIR:-${ROOT}/.deploy-state}"
COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.yml}"
UPSTREAM_FILE="${UPSTREAM_FILE:-nginx/upstream.conf}"
BACKUP_SCRIPT="${BACKUP_SCRIPT:-scripts/pre-deploy-backup.sh}"
HEALTH_ATTEMPTS="${HEALTH_ATTEMPTS:-30}"
HEALTH_DELAY_SECONDS="${HEALTH_DELAY_SECONDS:-2}"
DRAIN_SECONDS="${DRAIN_SECONDS:-5}"
BLUE_PORT="${BLUE_PORT:-18081}"
GREEN_PORT="${GREEN_PORT:-18082}"
PROXY_PORT="${PROXY_PORT:-8091}"
NGINX_RELOAD_ATTEMPTS="${NGINX_RELOAD_ATTEMPTS:-10}"
NGINX_RELOAD_DELAY_SECONDS="${NGINX_RELOAD_DELAY_SECONDS:-1}"
PULL_POLICY="${PULL_POLICY:-missing}"

log() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
}

die() {
  log "ERROR: $*"
  exit 1
}

compose() {
  docker compose -f "$COMPOSE_FILE" "$@"
}

port_for() {
  case "$1" in
    blue) printf '%s\n' "$BLUE_PORT" ;;
    green) printf '%s\n' "$GREEN_PORT" ;;
    *) return 1 ;;
  esac
}

other_color() {
  case "$1" in
    blue) printf '%s\n' green ;;
    green) printf '%s\n' blue ;;
    *) return 1 ;;
  esac
}

read_active() {
  if [[ -f "${STATE_DIR}/active-color" ]]; then
    tr -d '[:space:]' <"${STATE_DIR}/active-color"
  fi
}

valid_image() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_./:-]{0,255}$ ]]
}

write_upstream() {
  local color="$1"
  local tmp
  tmp="$(mktemp)"
  cat >"$tmp" <<EOF
upstream app_upstream {
    server app-${color}:8080;
    keepalive 16;
}
EOF
  # Redirect onto the existing path. install and mv replace the inode, and a
  # running Nginx container would keep the file that was mounted at start.
  cat "$tmp" >"$UPSTREAM_FILE"
  chmod 0644 "$UPSTREAM_FILE"
  rm -f "$tmp"
}

poll_health() {
  local url="$1"
  local attempt
  for ((attempt = 1; attempt <= HEALTH_ATTEMPTS; attempt++)); do
    if curl -fsS --max-time 2 "$url" >/dev/null; then
      log "health ok ${url} attempt ${attempt}"
      return 0
    fi
    log "health not ready ${url} attempt ${attempt}/${HEALTH_ATTEMPTS}"
    if ((attempt < HEALTH_ATTEMPTS)); then
      sleep "$HEALTH_DELAY_SECONDS"
    fi
  done
  return 1
}

start_color() {
  local color="$1"
  local image="$2"
  export APP_VERSION="$image"
  if [[ "$color" == "blue" ]]; then
    export BLUE_IMAGE="$image"
  else
    export GREEN_IMAGE="$image"
  fi
  compose up -d --pull "$PULL_POLICY" --no-deps --force-recreate "app-${color}"
}

stop_color() {
  local color="$1"
  compose stop "app-${color}"
  compose rm -f "app-${color}"
}

upstream_matches_container() {
  local inside
  inside="$(compose exec -T nginx cat /etc/nginx/upstream.conf 2>/dev/null || true)"
  [[ -n "$inside" && "$inside" == "$(cat "$UPSTREAM_FILE")" ]]
}

reload_nginx() {
  local attempt
  compose up -d --no-deps --pull missing nginx
  for ((attempt = 1; attempt <= NGINX_RELOAD_ATTEMPTS; attempt++)); do
    if compose exec -T nginx nginx -s reload; then
      if upstream_matches_container; then
        return 0
      fi
      # The container is still serving the file from before this deploy.
      log "nginx is serving a stale upstream file; recreating the proxy"
      compose up -d --no-deps --force-recreate --pull missing nginx
      return 0
    fi
    log "nginx reload attempt ${attempt}/${NGINX_RELOAD_ATTEMPTS} failed"
    if ((attempt < NGINX_RELOAD_ATTEMPTS)); then
      sleep "$NGINX_RELOAD_DELAY_SECONDS"
    fi
  done
  return 1
}

restore_upstream() {
  local backup="$1"
  if [[ -n "$backup" && -f "$backup" ]]; then
    cat "$backup" >"$UPSTREAM_FILE"
    chmod 0644 "$UPSTREAM_FILE"
    reload_nginx || log "restored upstream file; nginx reload still failing"
  fi
}

deploy() {
  local image="$1"
  if ! valid_image "$image"; then
    die "image reference contains unsupported characters"
  fi

  mkdir -p "$STATE_DIR"
  # Hold the lock for the rest of this process, including the drain sleep.
  exec 9>"${STATE_DIR}/deploy.lock"
  if ! flock -n 9; then
    die "another deploy is holding ${STATE_DIR}/deploy.lock"
  fi

  local active target
  active="$(read_active)"
  case "$active" in
    "") target="blue" ;;
    blue | green) target="$(other_color "$active")" ;;
    *) die "active color is not blue or green: ${active}" ;;
  esac

  log "backup check before starting app-${target}"
  "$BACKUP_SCRIPT"

  log "starting app-${target} from ${image}"
  start_color "$target" "$image"

  local port url
  port="$(port_for "$target")"
  url="http://127.0.0.1:${port}/health"
  if ! poll_health "$url"; then
    log "health failed for app-${target}; previous color stays live (${active:-none})"
    stop_color "$target" || log "could not remove failed app-${target}"
    return 1
  fi

  local backup=""
  if [[ -f "$UPSTREAM_FILE" ]]; then
    backup="$(mktemp)"
    cp "$UPSTREAM_FILE" "$backup"
  fi
  write_upstream "$target"
  if ! reload_nginx; then
    log "nginx reload failed; reverting upstream and removing app-${target}"
    restore_upstream "$backup"
    stop_color "$target" || log "could not remove app-${target} after reload failure"
    return 1
  fi

  local proxy_url
  proxy_url="http://127.0.0.1:${PROXY_PORT}/health"
  if ! poll_health "$proxy_url"; then
    log "proxy health failed for app-${target}; reverting and leaving ${active:-none} live"
    restore_upstream "$backup"
    stop_color "$target" || log "could not remove app-${target} after proxy failure"
    return 1
  fi

  printf '%s\n' "$target" >"${STATE_DIR}/active-color"
  if [[ -f "${STATE_DIR}/active-image" ]]; then
    cp "${STATE_DIR}/active-image" "${STATE_DIR}/previous-image"
  fi
  printf '%s\n' "$image" >"${STATE_DIR}/active-image"
  log "traffic is on app-${target}"

  if [[ -n "$active" ]]; then
    log "draining app-${active} for ${DRAIN_SECONDS}s"
    sleep "$DRAIN_SECONDS"
    # Traffic has already moved. A drain failure must not switch it back.
    if ! stop_color "$active"; then
      log "traffic remains on app-${target}; draining app-${active} failed"
      return 1
    fi
  fi
}

main() {
  cd "$ROOT"
  if [[ -f .env ]]; then
    set -a
    # shellcheck disable=SC1091
    source .env
    set +a
  fi
  if [[ $# -ne 1 ]]; then
    printf '%s\n' "usage: scripts/deploy.sh <image>" >&2
    exit 2
  fi
  deploy "$1"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
