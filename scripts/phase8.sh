#!/usr/bin/env bash
# Stage 8 (client track): take each checked client's labkit-clean snapshot,
# shut down, then start it again if it was running.
# Exit 0 when verify-phase8.sh passes.

set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"
# shellcheck source=lib/cli.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/cli.sh"
# shellcheck source=lib/status.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/status.sh"

lab_install_exit_trap

usage() {
  cat <<EOF
Usage: phase8.sh [--kit ZIP] [--dest DIR]

Snapshots every client checked in stage 7 that has no labkit-clean snapshot
yet (lab-snapshot.sh auto clients). LAB_SNAPSHOTS=off skips the snapshots.

$(lab_path_help)
EOF
}

parse_lab_cli "$@"
eval "$(lab_cli_restore_eval)"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --no-prompt|--prompt) ;;
    *) die "Unknown option: $1" ;;
  esac
  shift
done

load_config 0
require_virtio_iso
log "Stage 8 — snapshot the clients"
print_checklist

cd "$ROOT_DIR"
"${SCRIPTS_DIR}/lab-snapshot.sh" auto clients
"${SCRIPTS_DIR}/verify-phase8.sh"

print_checklist
lab_status_ok
