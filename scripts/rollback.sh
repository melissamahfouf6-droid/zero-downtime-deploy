#!/usr/bin/env bash
# Deploy the previously recorded image through the same health-checked path.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_DIR="${STATE_DIR:-${ROOT}/.deploy-state}"

if [[ ! -s "${STATE_DIR}/previous-image" ]]; then
  printf '%s\n' "No previous image is recorded in ${STATE_DIR}/previous-image" >&2
  exit 1
fi

image="$(tr -d '[:space:]' <"${STATE_DIR}/previous-image")"
exec "${ROOT}/scripts/deploy.sh" "$image"
