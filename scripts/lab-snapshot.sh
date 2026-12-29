#!/usr/bin/env bash
# labkit-clean snapshots: a shut-down copy of each VM, taken once it was built
# and checked.
#
#   lab-snapshot.sh auto          VMs first checked after their build in this
#                                 run (since LAB_RUN_STARTED) and never
#                                 snapshotted: write CleanSnapshot into the
#                                 guest, shut them down, snapshot them.
#                                 lab-finish.sh runs this.
#   lab-snapshot.sh snapshot NAME The same for one VM, on demand.
#   lab-snapshot.sh revert NAME   Shut NAME down and put it back to its
#                                 labkit-clean snapshot; start it again if it
#                                 was running. Never the domain controller on
#                                 its own: the members' and clients' accounts
#                                 live in it.
#
# lab-ctl.sh snapshot NAME and lab-ctl.sh revert NAME run this script.
# LAB_SNAPSHOTS=off turns the automatic snapshot off.

set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"

SNAPSHOT="labkit-clean"
CMD="${1:-}"
shift || true
NAME=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-prompt|--prompt) ;;
    --vm) NAME="${2:?}"; shift ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    -*) die "Unknown option: $1" ;;
    *) NAME="$1" ;;
  esac
  shift
done

load_config 0
hv_load
: "${LAB_SNAPSHOTS:=on}"

declare -F hv_snapshot_take >/dev/null || die "The ${HYPERVISOR} module has no snapshot support"

check_name() {
  [[ -n "$NAME" ]] || die "Name the VM: lab-ctl.sh ${CMD} NAME"
  lab_is_lab_vm "$NAME" || die "${NAME} is not a lab VM"
  hv_vm_exists "$NAME" || die "${NAME} does not exist"
}

epoch() {
  date -d "$1" +%s 2>/dev/null || printf '0\n'
}

# VMs to snapshot automatically: checked after their build, no snapshot yet,
# and checked in this run when the run says when it started. (A VM is checked
# once per build, in stage 5 or 7, so this also covers a build whose stage 3
# ran in an earlier run.)
auto_targets() {
  local name built verified snap since
  since=0
  [[ -n "${LAB_RUN_STARTED:-}" ]] && since="$(epoch "$LAB_RUN_STARTED")"
  while IFS= read -r name; do
    hv_vm_exists "$name" || continue
    built="$(lab_build_field "$name" 2 2>/dev/null || true)"
    verified="$(lab_build_field "$name" 4 2>/dev/null || true)"
    snap="$(lab_build_field "$name" 5 2>/dev/null || true)"
    [[ -n "$built" && "$built" != "-" ]] || continue
    [[ -n "$verified" && "$verified" != "-" ]] || continue
    [[ -z "$snap" || "$snap" == "-" ]] || continue
    if [[ "$since" -gt 0 && "$(epoch "$verified")" -lt "$since" ]]; then
      continue
    fi
    hv_snapshot_has "$name" "$SNAPSHOT" && continue
    printf '%s\n' "$name"
  done < <(lab_all_vm_names)
}

# Write CleanSnapshot into a running guest, so the snapshot carries it.
stamp_guest() {
  local name="$1" when="$2" out
  [[ "$(hv_vm_state "$name")" == running ]] || return 0
  set +e
  out="$(printf '%s\n' "New-Item -Path 'HKLM:\\SOFTWARE\\LabKit' -Force | Out-Null; Set-ItemProperty -Path 'HKLM:\\SOFTWARE\\LabKit' -Name CleanSnapshot -Value '${SNAPSHOT} ${when}'; 'STAMPED'" \
    | lab_guest_ps "$name" 120 2>&1)"
  set -e
  [[ "$out" == *STAMPED* ]] || warn "${name}: CleanSnapshot was not written: $(tail -n 1 <<<"$out")"
}

# Shut down, snapshot, and record each VM named. Returns 1 if any failed.
take_snapshots() {
  local name when failed=0 order=() i
  when="$(date -Iseconds)"
  hv_snapshot_check
  for name in "$@"; do
    stamp_guest "$name" "$when"
  done
  # Shut down clients before servers, the DC last.
  while IFS= read -r name; do
    for i in "$@"; do [[ "$i" == "$name" ]] && order=("$name" ${order[@]+"${order[@]}"}); done
  done < <(lab_all_vm_names)
  for name in "${order[@]}"; do
    if [[ "$(hv_vm_state "$name")" != poweroff ]]; then
      log "Shutting down ${name} for its ${SNAPSHOT} snapshot"
      "${SCRIPTS_DIR}/lab-ctl.sh" stop --vm "$name"
    fi
  done
  for name in "${order[@]}"; do
    if [[ "$(hv_vm_state "$name")" != poweroff ]]; then
      warn "${name} is not shut down; no snapshot"
      failed=1
      continue
    fi
    if hv_snapshot_take "$name" "$SNAPSHOT" "Lab kit: ${name} built $(lab_build_field "$name" 2 2>/dev/null || echo '?'), checked, shut down. Snapshot ${when}."; then
      lab_build_snapshot "$name" "${SNAPSHOT}@${when}"
      log "Snapshot ${SNAPSHOT} taken of ${name}"
    else
      warn "The ${SNAPSHOT} snapshot of ${name} failed"
      failed=1
    fi
  done
  return "$failed"
}

case "$CMD" in
  auto)
    if [[ "${LAB_SNAPSHOTS,,}" =~ ^(off|0|no|false)$ ]]; then
      log "LAB_SNAPSHOTS=${LAB_SNAPSHOTS}: no ${SNAPSHOT} snapshots"
      exit 0
    fi
    mapfile -t targets < <(auto_targets)
    if [[ "${#targets[@]}" -eq 0 ]]; then
      log "No newly built VMs to snapshot"
      exit 0
    fi
    log "Taking ${SNAPSHOT} snapshots of the VMs built in this run: ${targets[*]}"
    take_snapshots "${targets[@]}" || warn "Not every ${SNAPSHOT} snapshot was taken"
    ;;
  snapshot)
    check_name
    if hv_snapshot_has "$NAME" "$SNAPSHOT"; then
      die "${NAME} already has a ${SNAPSHOT} snapshot. Delete it in the hypervisor first to take a new one."
    fi
    take_snapshots "$NAME"
    ;;
  revert)
    check_name
    if [[ "$NAME" == "$LAB_DC" ]]; then
      die "${LAB_DC} is not reverted on its own: computer accounts made after its snapshot would be lost. Rebuild the whole lab instead (lab.sh --rebuild-all)."
    fi
    hv_snapshot_has "$NAME" "$SNAPSHOT" || die "${NAME} has no ${SNAPSHOT} snapshot"
    hv_snapshot_check
    was="$(hv_vm_state "$NAME")"
    if [[ "$was" != poweroff ]]; then
      "${SCRIPTS_DIR}/lab-ctl.sh" stop --vm "$NAME"
    fi
    log "Reverting ${NAME} to ${SNAPSHOT}"
    hv_snapshot_revert "$NAME" "$SNAPSHOT"
    log "${NAME} is back at ${SNAPSHOT}"
    if [[ "$was" == running ]]; then
      "${SCRIPTS_DIR}/lab-ctl.sh" start --no-wait --vm "$NAME"
    fi
    ;;
  *)
    sed -n '2,18p' "$0"
    exit 1
    ;;
esac
