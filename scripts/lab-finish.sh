#!/usr/bin/env bash
# The last step of a run that started the lab: leave it in LAB_FINAL_STATE.
# on (the default) leaves the lab running; off stops it in reverse boot order.
# The snapshots are taken earlier, by stages 5 and 8.
set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"

usage() {
  cat <<'USAGE'
Usage: lab-finish.sh [--no-prompt] [--leave-off|--leave-running]

Applies LAB_FINAL_STATE (on or off) at the end of a run.
  --leave-off       Stop the lab, whatever LAB_FINAL_STATE says
  --leave-running   Leave the lab running, whatever LAB_FINAL_STATE says
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-prompt|--prompt) ;;
    --leave-off) LAB_CLI_FINAL_STATE=off ;;
    --leave-running) LAB_CLI_FINAL_STATE=on ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
  shift
done
export LAB_CLI_FINAL_STATE

load_config 0

if [[ "$LAB_FINAL_STATE" == "off" ]]; then
  log "Final state: off. Stopping the lab."
  "${SCRIPTS_DIR}/lab-ctl.sh" stop
else
  log "Final state: on. The lab is left running."
fi
