#!/usr/bin/env bash
# Proxmox backend. Same hv_* hooks as VirtualBox. Disks are qcow2 copied
# with rsync into the import directory, then imported through the API.
# The API token never goes on a command line.

# shellcheck source=prereqs.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/prereqs.sh"
# shellcheck source=api.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/api.sh"
# shellcheck source=verify.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/verify.sh"
# shellcheck source=guest-agent.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/guest-agent.sh"

hv_disk_format() {
  printf '%s\n' qcow2
}

hv_vm_exists() {
  pve_prepare
  pve_find_name "$1" >/dev/null
}

hv_vm_state() {
  local row status
  pve_prepare
  if ! row="$(pve_find_name "$1")"; then
    printf 'missing'
    return 0
  fi
  status="${row##*$'\t'}"
  pve_state_word "$status"
}

hv_delete_vm() {
  local name="$1" row vmid node status expected
  pve_prepare
  expected="$(pve_guest_row "$name" | awk -F'\t' '{print $1}')" || die "No Proxmox vmid for ${name}"
  if ! row="$(pve_find_name "$name")"; then
    log "VM ${name} is not registered"
    return 0
  fi
  IFS=$'\t' read -r vmid node status <<<"$row"
  [[ "$vmid" == "$expected" ]] || die "VM ${name} is VMID ${vmid}, not the lab id ${expected}. Refusing to delete it."
  [[ "$node" == "$PVE_NODE" ]] || die "VM ${name} is on node ${node}, not ${PVE_NODE}. Refusing to delete it."
  if [[ "$status" != "stopped" ]]; then
    log "Stopping ${name} before delete"
    pve_power "$vmid" stop
  fi
  pve_delete_vm "$name" "$vmid"
  pve_delete_import "${name}.qcow2" || true
}

# Proxmox has no local medium registry. Drop the uploaded import copies.
# The guest disks themselves are removed with the VM.
hv_close_lab_media() {
  local name
  pve_prepare
  while IFS= read -r name; do
    [[ "$name" == "${LAB_PREFIX}-"* ]] || continue
    log "Removing import image ${name}.qcow2 if it is still on ${PVE_IMPORT_STORAGE}"
    pve_delete_import "${name}.qcow2" || true
  done < <(lab_all_vm_names)
}

# No local machine folders. Reset must not delete a VirtualBox directory
# that happens to sit under VM_ROOT.
hv_local_vm_dirs() {
  return 0
}

# Which guest holds VMID $1, if any.
vmid_owner() {
  local want="$1" vmid name node status
  while IFS=$'\t' read -r vmid name node status || [[ -n "${vmid:-}" ]]; do
    [[ "$vmid" == "$want" ]] || continue
    printf '%s\n' "$name"
    return 0
  done < <(pve_resources)
  return 1
}

# Upload a local qcow2 and import it as the VM's SATA boot disk.
attach_disk() {
  local name="$1" vmid="$2" src="$3" base body import
  base="$(basename "$src")"
  pve_upload "$src"
  import="${PVE_STORAGE}:0,import-from=${PVE_IMPORT_STORAGE}:import/${base}"
  log "Importing ${base} onto ${name} as SATA"
  # POST is the asynchronous config call. PUT runs the import inside the request,
  # and pveproxy closes that after 30 seconds with HTTP 596.
  body="$(pve_form sata0 "$import" boot "order=sata0")"
  pve_call POST "/nodes/$(pve_quote "$PVE_NODE")/qemu/${vmid}/config" --data "$body"
  pve_expect POST "/nodes/${PVE_NODE}/qemu/${vmid}/config"
  pve_follow "$PVE_RESPONSE"
  if [[ "${PVE_REMOVE_UPLOADS:-1}" == "1" ]]; then
    log "Removing uploaded ${base} from ${PVE_IMPORT_STORAGE}"
    pve_delete_import "$base"
  fi
}

# --- Snapshots -------------------------------------------------------------------
# The guest disks' storage must support snapshots (LVM-thin, ZFS, Ceph, or
# qcow2 on a directory storage).

pve_vmid_of() {
  local row
  row="$(pve_guest_row "$1")" || die "No Proxmox vmid for $1"
  printf '%s\n' "${row%%$'\t'*}"
}

hv_snapshot_check() {
  return 0
}

hv_snapshot_has() {
  local vmid
  pve_prepare
  vmid="$(pve_vmid_of "$1")"
  pve_call GET "/nodes/$(pve_quote "$PVE_NODE")/qemu/${vmid}/snapshot" || return 1
  [[ "${PVE_HTTP:-}" == 2* ]] || return 1
  printf '%s' "$PVE_RESPONSE" | python3 -c 'import json, sys
names = [s.get("name") for s in json.load(sys.stdin).get("data") or []]
sys.exit(0 if sys.argv[1] in names else 1)' "$2"
}

hv_snapshot_take() {
  local name="$1" snap="$2" desc="$3" vmid body
  pve_prepare
  vmid="$(pve_vmid_of "$name")"
  body="$(pve_form snapname "$snap" description "$desc")"
  pve_call POST "/nodes/$(pve_quote "$PVE_NODE")/qemu/${vmid}/snapshot" --data "$body"
  pve_expect POST "/nodes/${PVE_NODE}/qemu/${vmid}/snapshot"
  pve_follow "$PVE_RESPONSE"
}

hv_snapshot_revert() {
  local name="$1" snap="$2" vmid
  pve_prepare
  vmid="$(pve_vmid_of "$name")"
  pve_call POST "/nodes/$(pve_quote "$PVE_NODE")/qemu/${vmid}/snapshot/$(pve_quote "$snap")/rollback"
  pve_expect POST "/nodes/${PVE_NODE}/qemu/${vmid}/snapshot/${snap}/rollback"
  pve_follow "$PVE_RESPONSE"
}

hv_host_memory() {
  pve_prepare
  pve_call GET "/nodes/$(pve_quote "$PVE_NODE")/status"
  pve_expect GET "/nodes/${PVE_NODE}/status"
  printf '%s' "$PVE_RESPONSE" | python3 -c 'import json, sys
m = json.load(sys.stdin)["data"]["memory"]
avail = m.get("available") or m.get("free") or 0
print(int(avail) // 1048576, int(m.get("total") or 0) // 1048576)'
}

hv_set_description() {
  local name="$1" text="$2" row vmid body
  pve_prepare
  row="$(pve_find_name "$name")" || die "VM ${name} is not registered"
  vmid="${row%%$'\t'*}"
  body="$(pve_form description "$text")"
  pve_call PUT "/nodes/$(pve_quote "$PVE_NODE")/qemu/${vmid}/config" --data "$body"
  pve_expect PUT "/nodes/${PVE_NODE}/qemu/${vmid}/config"
}

hv_description_ok() {
  local row vmid text
  pve_prepare
  row="$(pve_find_name "$1")" || return 1
  vmid="${row%%$'\t'*}"
  text="$(pve_config_value "$vmid" description)"
  [[ -n "$text" ]]
}

# Stage 3 mounts each converted disk to plant the guest agent. Nothing else
# on Proxmox needs sudo.
hv_stage_needs_privileges() {
  [[ "$1" == "3" || "$1" == "7" ]]
}

hv_prepare_privileged() {
  ga_sudo_begin
}

hv_finish_privileged() {
  # A full run holds the helper across stages. Do not stop it between them.
  [[ "${GA_PRIV_HOLD:-0}" == 1 ]] && return 0
  if declare -F ga_sudo_end >/dev/null; then
    ga_sudo_end
  fi
}
