#!/usr/bin/env bash
# Stage 7 (client track): build the Windows 11 clients ticked in the menu
# (LAB_CLIENTS) from WindowsParent, once the servers are complete. Runs
# build-clients.sh, then verify-phase7.sh. With no clients to build it passes
# without changing anything.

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
Usage: phase7.sh [--kit ZIP] [--dest DIR]

Builds every client in LAB_CLIENTS that does not exist yet, and every client
named in LAB_REBUILD, then checks them.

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
log "Stage 7 — build the clients"
print_checklist

cd "$ROOT_DIR"
"${SCRIPTS_DIR}/build-clients.sh" --no-prompt
"${SCRIPTS_DIR}/verify-phase7.sh"

print_checklist
lab_status_ok
