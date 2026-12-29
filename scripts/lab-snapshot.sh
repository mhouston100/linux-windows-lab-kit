#!/usr/bin/env bash
# labkit-clean snapshots: a shut-down copy of each VM, taken once it was built
# and checked.
#
#   lab-snapshot.sh auto servers|clients
#                                 Every VM of that track checked after its
#                                 build (stage 4 or 7) and not snapshotted
#                                 yet: write CleanSnapshot into the guest,
#                                 shut it down, snapshot it, and start it
#                                 again if it was running. Stages 5 and 8.
#   lab-snapshot.sh snapshot NAME The same for one VM, on demand.
#   lab-snapshot.sh revert NAME   Shut NAME down and put it back to its
#                                 labkit-clean snapshot; start it again if it
#                                 was running. Never the domain controller on
#                                 its own: the members' and clients' accounts
#                                 live in it.
#
# lab-ctl.sh snapshot NAME and lab-ctl.sh revert NAME run this script.
# LAB_SNAPSHOTS=off turns the automatic snapshots off. A snapshot that fails
# fails "auto", so a track is not marked complete without its snapshots.

set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"

SNAPSHOT="labkit-clean"
CMD="${1:-}"
shift || true
NAME=""
SCOPE=""
if [[ "$CMD" == auto ]]; then
  SCOPE="${1:-}"
  shift || true
  [[ "$SCOPE" == servers || "$SCOPE" == clients ]] || die "Usage: lab-snapshot.sh auto servers|clients"
fi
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

declare -F hv_snapshot_take >/dev/null || die "The ${HYPERVISOR} module has no snapshot support"

check_name() {
  [[ -n "$NAME" ]] || die "Name the VM: lab-ctl.sh ${CMD} NAME"
  lab_is_lab_vm "$NAME" || die "${NAME} is not a lab VM"
  hv_vm_exists "$NAME" || die "${NAME} does not exist"
}

# VMs of the track to snapshot: built, checked after the build, and with no
# snapshot recorded. One already in the hypervisor is recorded and skipped.
auto_targets() {
  local name verified snap
  while IFS= read -r name; do
    if [[ "$SCOPE" == servers ]]; then lab_is_server "$name" || continue; else lab_is_client "$name" || continue; fi
    hv_vm_exists "$name" || continue
    verified="$(lab_build_field "$name" 4 2>/dev/null || true)"
    snap="$(lab_build_field "$name" 5 2>/dev/null || true)"
    [[ -n "$verified" && "$verified" != "-" ]] || continue
    [[ -z "$snap" || "$snap" == "-" ]] || continue
    if hv_snapshot_has "$name" "$SNAPSHOT"; then
      lab_build_snapshot "$name" "${SNAPSHOT}@existing"
      continue
    fi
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
    if ! lab_snapshots_on; then
      log "LAB_SNAPSHOTS=${LAB_SNAPSHOTS}: no ${SNAPSHOT} snapshots"
      exit 0
    fi
    mapfile -t targets < <(auto_targets)
    if [[ "${#targets[@]}" -eq 0 ]]; then
      log "Every checked ${SCOPE%s} already has its ${SNAPSHOT} snapshot"
      exit 0
    fi
    running=()
    for name in "${targets[@]}"; do
      [[ "$(hv_vm_state "$name")" == running ]] && running+=("$name")
    done
    log "Taking ${SNAPSHOT} snapshots: ${targets[*]}"
    rc=0
    take_snapshots "${targets[@]}" || rc=1
    # Start again what was running, in boot order.
    if [[ "${#running[@]}" -gt 0 ]]; then
      log "Starting again: ${running[*]}"
      "${SCRIPTS_DIR}/lab-ctl.sh" start --no-wait --vm "$(IFS=,; printf '%s' "${running[*]}")"
    fi
    [[ "$rc" -eq 0 ]] || die "Not every ${SNAPSHOT} snapshot was taken. Set LAB_SNAPSHOTS=off to build without them."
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
