#!/usr/bin/env bash
# Fail closed. A deploy does not start until a non-empty backup file exists.
#
# Choose one source, in this order:
#   1. BACKUP_HOOK   executable that receives the destination path as $1
#   2. DATABASE_URL  local pg_dump of that URL
#   3. COMPOSE_BACKUP=1  pg_dump through the compose Postgres service
set -euo pipefail

BACKUP_DIR="${BACKUP_DIR:-./backups}"
COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.yml}"
mkdir -p "$BACKUP_DIR"

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
out="${BACKUP_DIR}/backup-${stamp}.sql"

log() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
}

write_dump() {
  local attempt
  local partial="${out}.partial"
  rm -f "$partial"
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    if docker compose -f "$COMPOSE_FILE" exec -T postgres \
      pg_dump -U "${POSTGRES_USER:-deploy}" --no-owner "${POSTGRES_DB:-deploy}" >"$partial"; then
      mv "$partial" "$out"
      return 0
    fi
    log "pg_dump attempt ${attempt} failed"
    sleep "${BACKUP_RETRY_SECONDS:-2}"
  done
  rm -f "$partial"
  return 1
}

if [[ -n "${BACKUP_HOOK:-}" ]]; then
  if [[ ! -x "$BACKUP_HOOK" ]]; then
    log "BACKUP_HOOK is not executable: ${BACKUP_HOOK}"
    exit 1
  fi
  "$BACKUP_HOOK" "$out"
elif [[ -n "${DATABASE_URL:-}" ]]; then
  pg_dump --dbname="$DATABASE_URL" --no-owner --file="$out"
elif [[ "${COMPOSE_BACKUP:-0}" == "1" ]]; then
  write_dump
else
  log "Refusing to deploy without a backup. Set BACKUP_HOOK, DATABASE_URL, or COMPOSE_BACKUP=1."
  exit 1
fi

if [[ ! -s "$out" ]]; then
  log "Backup file is missing or empty: ${out}"
  exit 1
fi

log "backup wrote ${out}"
