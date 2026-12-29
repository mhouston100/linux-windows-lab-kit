#!/usr/bin/env bash
# The last step of a run that started the lab. First the VMs built and
# checked in this run get their labkit-clean snapshot, shut down
# (lab-snapshot.sh auto; LAB_SNAPSHOTS=off skips it). Then the lab is left in
# LAB_FINAL_STATE: on (the default) starts again whatever the snapshot shut
# down and leaves every VM running; off stops the lab in reverse boot order.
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
hv_load

running_before=()
while IFS= read -r name; do
  hv_vm_exists "$name" && [[ "$(hv_vm_state "$name")" == running ]] && running_before+=("$name")
done < <(lab_all_vm_names)

"${SCRIPTS_DIR}/lab-snapshot.sh" auto || warn "The labkit-clean snapshots did not finish"

if [[ "$LAB_FINAL_STATE" == "on" ]]; then
  for name in ${running_before[@]+"${running_before[@]}"}; do
    if [[ "$(hv_vm_state "$name")" != running ]]; then
      log "Starting the lab again after the snapshots"
      "${SCRIPTS_DIR}/lab-ctl.sh" start --no-wait
      break
    fi
  done
fi

if [[ "$LAB_FINAL_STATE" == "off" ]]; then
  log "Final state: off. Stopping the lab."
  "${SCRIPTS_DIR}/lab-ctl.sh" stop
else
  log "Final state: on. The lab is left running."
fi
