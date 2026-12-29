#!/usr/bin/env bash
# Stage 6 (client track): the client disk. When a client is to be built,
# extract and convert WindowsParent (client-disk.sh). With no client to build
# nothing is extracted or converted. Needs the servers complete (stage 5).
# Exit 0 when verify-phase6.sh passes.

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
Usage: phase6.sh [--kit ZIP] [--dest DIR]

Extracts and converts WindowsParent when a client is to be built (LAB_CLIENTS,
or a client named for a rebuild). Otherwise nothing is done.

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
hv_load
log "Stage 6 — the client disk"
print_checklist

lab_rebuild_names >/dev/null
lab_wanted_clients >/dev/null
mapfile -t targets < <(lab_client_targets)
if [[ "${#targets[@]}" -eq 0 ]]; then
  log "No clients to build: WindowsParent is not extracted or converted."
else
  lab_require_servers_complete
  log "Clients to build: ${targets[*]}"
  cd "$ROOT_DIR"
  "${SCRIPTS_DIR}/client-disk.sh" --no-prompt
fi
"${SCRIPTS_DIR}/verify-phase6.sh"
"${SCRIPTS_DIR}/tidy-work.sh"

print_checklist
lab_status_ok
