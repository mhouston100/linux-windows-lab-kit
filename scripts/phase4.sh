#!/usr/bin/env bash
# Stage 4 (server track): check health, start the servers in dependency order,
# check each one (running, domain trust) and record that it was checked. The
# servers are left running; stage 5 snapshots them.
# Day-to-day control is lab-ctl.sh (start/stop/status).
# Exit 0 when verify-phase4.sh passes.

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
Usage: phase4.sh [--kit ZIP] [--dest DIR]

Runs verify-phase4.sh: lab-ctl health, an ordered start of the servers, and
their checks. The servers are left running.

Day-to-day:
  ./scripts/lab-ctl.sh start          # ordered start with waits
  ./scripts/lab-ctl.sh start --no-wait
  ./scripts/lab-ctl.sh stop
  ./scripts/lab-ctl.sh status
  ./scripts/lab-ctl.sh health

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
log "Stage 4 — start and check the servers"
log "This step powers the servers on and leaves them running."
print_checklist

cd "$ROOT_DIR"
"${SCRIPTS_DIR}/verify-phase4.sh"

print_checklist
lab_status_ok
