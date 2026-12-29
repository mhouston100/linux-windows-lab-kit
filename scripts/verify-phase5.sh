#!/usr/bin/env bash
# Phase 5 checkpoint: lab-ctl health, then start the lab in boot order and
# check that every built VM is running. The lab is left running; the end of
# the run applies LAB_FINAL_STATE (scripts/lab-finish.sh).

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

log "Phase 5 verification"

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
start_args=(--no-wait)
if [[ "${HYPERVISOR:-virtualbox}" == "proxmox" ]]; then
  start_args=()
  log "Start: every VM in boot order, with the settle times"
else
  log "Start: every VM in boot order"
fi
if "${SCRIPTS_DIR}/lab-ctl.sh" start ${start_args[@]+"${start_args[@]}"}; then
  printf '  [OK]   lab started\n'
else
  printf '  [FAIL] lab start\n'
  failed=1
fi

# Every VM that exists should now be running. A client that was never built is
# not an error here.
while IFS=$'\t' read -r name order wait notes || [[ -n "${name:-}" ]]; do
  [[ -z "${name:-}" || "$name" =~ ^# ]] && continue
  [[ "$name" == "name" ]] && continue
  state="$(hv_vm_state "$name")"
  if [[ "$state" == "running" ]]; then
    printf '  [OK]   %s running\n' "$name"
  elif [[ "$state" == "missing" ]] && lab_vm_optional "$name"; then
    printf '  [INFO] %s not built\n' "$name"
  else
    printf '  [FAIL] %s state=%s\n' "$name" "$state"
    failed=1
  fi
done <"${ROOT_DIR}/config/boot-order.tsv"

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
  die "Phase 5 checkpoint failed"
fi

marker_set "${MARKERS_DIR}/phase5.ok"
log "Phase 5 checkpoint PASSED"
