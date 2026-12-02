#!/usr/bin/env bash
# Exercises the cutover decisions with stub docker and curl binaries.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
source "${ROOT}/scripts/deploy.sh"

fail() {
  printf 'FAIL %s\n' "$*" >&2
  exit 1
}

assert_eq() {
  if [[ "$1" != "$2" ]]; then
    fail "expected [$2] got [$1] ($3)"
  fi
}

assert_file_contains() {
  if ! grep -q "$2" "$1"; then
    fail "$3: $1 does not contain $2"
  fi
}

assert_file_not_contains() {
  if [[ -f "$1" ]] && grep -q "$2" "$1"; then
    fail "$3: $1 contains $2"
  fi
}

setup_case() {
  WORK="$(mktemp -d)"
  BIN="${WORK}/bin"
  mkdir -p "$BIN" "${WORK}/backups" "${WORK}/state"
  STATE_DIR="${WORK}/state"
  UPSTREAM_FILE="${WORK}/upstream.conf"
  COMPOSE_FILE="${ROOT}/docker-compose.yml"
  BACKUP_SCRIPT="${ROOT}/scripts/pre-deploy-backup.sh"
  BACKUP_DIR="${WORK}/backups"
  BACKUP_HOOK="${WORK}/hook.sh"
  HEALTH_ATTEMPTS=3
  HEALTH_DELAY_SECONDS=0
  DRAIN_SECONDS=0
  NGINX_RELOAD_ATTEMPTS=2
  NGINX_RELOAD_DELAY_SECONDS=0
  DOCKER_LOG="${WORK}/docker.log"
  CURL_LOG="${WORK}/curl.log"
  FAIL_HEALTH=0
  FAIL_NGINX_RELOAD=0
  FAIL_BACKUP=0
  export STATE_DIR UPSTREAM_FILE COMPOSE_FILE BACKUP_SCRIPT BACKUP_DIR BACKUP_HOOK
  export HEALTH_ATTEMPTS HEALTH_DELAY_SECONDS DRAIN_SECONDS
  export NGINX_RELOAD_ATTEMPTS NGINX_RELOAD_DELAY_SECONDS
  export DOCKER_LOG CURL_LOG FAIL_HEALTH FAIL_NGINX_RELOAD FAIL_BACKUP
  export PATH="${BIN}:${PATH}"
  cat >"${BIN}/docker" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$DOCKER_LOG"
if [ "${FAIL_NGINX_RELOAD:-0}" = "1" ]; then
  case "$*" in
    *"nginx -s reload"*) exit 1 ;;
  esac
fi
exit 0
EOF
  cat >"${BIN}/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$CURL_LOG"
if [ "${FAIL_HEALTH:-0}" = "1" ]; then
  exit 1
fi
exit 0
EOF
  cat >"$BACKUP_HOOK" <<'EOF'
#!/bin/sh
if [ "${FAIL_BACKUP:-0}" = "1" ]; then
  exit 1
fi
printf '%s\n' "-- backup" > "$1"
EOF
  chmod 755 "${BIN}/docker" "${BIN}/curl" "$BACKUP_HOOK"
  printf '%s\n' "upstream app_upstream { server app-blue:8080; }" >"$UPSTREAM_FILE"
  : >"$DOCKER_LOG"
  : >"$CURL_LOG"
}

run_deploy() {
  set +e
  (
    set -euo pipefail
    deploy "$1"
  )
  RESULT=$?
  set -euo pipefail
}

setup_case
run_deploy "zero-downtime-deploy:local"
assert_eq "$RESULT" "0" "first deploy exits 0"
assert_file_contains "$UPSTREAM_FILE" "app-blue:8080" "first upstream"
assert_eq "$(tr -d '[:space:]' <"${STATE_DIR}/active-color")" "blue" "first color"
assert_file_not_contains "$DOCKER_LOG" "stop app-" "first deploy does not drain"

setup_case
printf '%s\n' "blue" >"${STATE_DIR}/active-color"
printf '%s\n' "zero-downtime-deploy:previous" >"${STATE_DIR}/active-image"
run_deploy "ghcr.io/example/zero-downtime-deploy:sha-abc123"
assert_eq "$RESULT" "0" "second deploy exits 0"
assert_file_contains "$UPSTREAM_FILE" "app-green:8080" "second upstream"
assert_eq "$(tr -d '[:space:]' <"${STATE_DIR}/active-color")" "green" "second color"
assert_eq "$(tr -d '[:space:]' <"${STATE_DIR}/active-image")" "ghcr.io/example/zero-downtime-deploy:sha-abc123" "active image"
assert_eq "$(tr -d '[:space:]' <"${STATE_DIR}/previous-image")" "zero-downtime-deploy:previous" "previous image"
assert_file_contains "$DOCKER_LOG" "stop app-blue" "old color is drained"
assert_file_contains "$CURL_LOG" "127.0.0.1:${GREEN_PORT}/health" "green health url"
assert_file_contains "$CURL_LOG" "127.0.0.1:${PROXY_PORT}/health" "proxy health url"

setup_case
printf '%s\n' "blue" >"${STATE_DIR}/active-color"
export FAIL_HEALTH=1
run_deploy "zero-downtime-deploy:bad"
assert_eq "$RESULT" "1" "health failure exits 1"
assert_file_contains "$UPSTREAM_FILE" "app-blue:8080" "upstream unchanged after health failure"
assert_file_not_contains "$UPSTREAM_FILE" "app-green" "green never receives traffic"
assert_eq "$(tr -d '[:space:]' <"${STATE_DIR}/active-color")" "blue" "active color unchanged"
assert_file_contains "$DOCKER_LOG" "stop app-green" "failed color is removed"
assert_file_not_contains "$DOCKER_LOG" "stop app-blue" "live color is not stopped"
if [[ -f "${STATE_DIR}/active-image" ]]; then
  fail "health failure recorded an image"
fi

setup_case
export FAIL_BACKUP=1
run_deploy "zero-downtime-deploy:local"
assert_eq "$RESULT" "1" "backup failure exits 1"
if [[ -s "$DOCKER_LOG" ]]; then
  fail "backup failure started a container: $(cat "$DOCKER_LOG")"
fi
assert_file_contains "$UPSTREAM_FILE" "app-blue:8080" "upstream unchanged after backup failure"

setup_case
printf '%s\n' "blue" >"${STATE_DIR}/active-color"
export FAIL_NGINX_RELOAD=1
run_deploy "zero-downtime-deploy:reload"
assert_eq "$RESULT" "1" "reload failure exits 1"
assert_file_contains "$UPSTREAM_FILE" "app-blue:8080" "upstream restored"
assert_file_not_contains "$UPSTREAM_FILE" "app-green" "green upstream was reverted"
assert_eq "$(tr -d '[:space:]' <"${STATE_DIR}/active-color")" "blue" "color unchanged after reload failure"
assert_file_contains "$DOCKER_LOG" "stop app-green" "new color removed after reload failure"
assert_file_not_contains "$DOCKER_LOG" "stop app-blue" "live color kept after reload failure"

setup_case
run_deploy "not a valid image"
assert_eq "$RESULT" "1" "bad image exits 1"
if [[ -s "$DOCKER_LOG" ]]; then
  fail "bad image reached docker"
fi

# Backup script, independent of the cutover.
empty_hook="${WORK}/empty-hook.sh"
cat >"$empty_hook" <<'EOF'
#!/bin/sh
: > "$1"
exit 0
EOF
chmod 755 "$empty_hook"
set +e
BACKUP_HOOK="$empty_hook" BACKUP_DIR="${WORK}/backups" "$BACKUP_SCRIPT"
empty_code=$?
set -euo pipefail
assert_eq "$empty_code" "1" "empty backup is rejected"

unset BACKUP_HOOK
set +e
env -u BACKUP_HOOK -u DATABASE_URL -u COMPOSE_BACKUP BACKUP_DIR="${WORK}/backups" "$BACKUP_SCRIPT"
missing_code=$?
set -euo pipefail
assert_eq "$missing_code" "1" "missing backup source is rejected"

printf '%s\n' "cutover decisions passed"
