#!/usr/bin/env bash
# Stage 4 checkpoint: lab-ctl health, then start the servers in boot order,
# check that each is running and trusts the domain, and record VerifiedDate
# for each server built since its last check. Sets servers-checked.ok.

set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"

load_config 0
hv_load

failed=0
check() {
  local desc="$1"; shift
  if "$@"; then printf '  [OK]   %s\n' "$desc"; else printf '  [FAIL] %s\n' "$desc"; failed=1; fi
}

log "Stage 4 verification"

check "boot-order.tsv" test -f "${ROOT_DIR}/config/boot-order.tsv"
check "lab-ctl.sh executable" test -x "${SCRIPTS_DIR}/lab-ctl.sh"

# Health (VMs registered, disks, nets) — does not require running
if "${SCRIPTS_DIR}/lab-ctl.sh" health; then
  printf '  [OK]   lab-ctl health\n'
else
  printf '  [FAIL] lab-ctl health\n'
  failed=1
fi

# VirtualBox and libvirt skip the settle time here; the guest service wait
# still runs. Proxmox keeps it: the first start installs the guest agent and
# restarts the domain controller, and the next guest must not boot while the
# controller is still coming back.
start_args=(--no-wait --servers)
if [[ "${HYPERVISOR:-virtualbox}" == "proxmox" ]]; then
  start_args=(--servers)
  log "Start: the servers in boot order, with the settle times"
else
  log "Start: the servers in boot order"
fi
if "${SCRIPTS_DIR}/lab-ctl.sh" start ${start_args[@]+"${start_args[@]}"}; then
  printf '  [OK]   servers started\n'
  marker_set "${MARKERS_DIR}/servers-started.done"
else
  printf '  [FAIL] servers start\n'
  failed=1
fi

# Every server should now be running.
while IFS= read -r name; do
  state="$(hv_vm_state "$name")"
  if [[ "$state" == "running" ]]; then
    printf '  [OK]   %s running\n' "$name"
  else
    printf '  [FAIL] %s state=%s\n' "$name" "$state"
    failed=1
  fi
done < <(lab_server_names)

# A server rebuilt from its kit disk may carry an older machine password than
# the domain has. Check every running member server's trust, and repair it.
if [[ "$failed" -eq 0 ]]; then
  while IFS= read -r name; do
    [[ "$name" == "$LAB_DC" ]] && continue
    [[ "$(hv_vm_state "$name")" == "running" ]] || continue
    if lab_check_trust "$name"; then
      printf '  [OK]   %s domain trust\n' "$name"
    else
      printf '  [FAIL] %s domain trust\n' "$name"
      failed=1
    fi
  done < <(lab_server_names)
fi

# Servers built since their last check get VerifiedDate (guest and kit record).
if [[ "$failed" -eq 0 ]]; then
  while IFS= read -r name; do
    [[ "$(hv_vm_state "$name")" == "running" ]] && lab_mark_verified "$name"
  done < <(lab_server_names)
fi

if [[ "$failed" -ne 0 ]]; then
  die "Stage 4 checkpoint failed"
fi

marker_set "${MARKERS_DIR}/servers-checked.ok"
log "Stage 4 checkpoint PASSED: every server is running and checked"
