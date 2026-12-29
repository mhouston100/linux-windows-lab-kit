#!/usr/bin/env bash
# Stage 5 (server track): take each checked server's labkit-clean snapshot,
# shut down, then start the servers again. Afterwards the servers are
# complete, and the client track can start.
# Exit 0 when verify-phase5.sh passes.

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
Usage: phase5.sh [--kit ZIP] [--dest DIR]

Snapshots every server checked in stage 4 that has no labkit-clean snapshot
yet (lab-snapshot.sh auto servers), then checks the servers are complete.
LAB_SNAPSHOTS=off skips the snapshots.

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
log "Stage 5 — snapshot the servers"
print_checklist

cd "$ROOT_DIR"
"${SCRIPTS_DIR}/lab-snapshot.sh" auto servers
"${SCRIPTS_DIR}/verify-phase5.sh"

print_checklist
lab_status_ok
