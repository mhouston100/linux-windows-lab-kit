#!/usr/bin/env bash
# Proxmox: plant the QEMU guest agent on each converted qcow2, copy the disks
# with rsync, and create the server VMs through the API.

set -euo pipefail
HV_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/config.sh
source "${HV_DIR}/../../lib/config.sh"
# shellcheck source=load.sh
source "${HV_DIR}/load.sh"

FORCE=0
DO_PROMPT=1
SMOKE=0
PLANT=1
PVE_HOLD=1
TOPOLOGY_FILE=""

usage() {
  cat <<'EOF'
Usage: create-lab-vms.sh [options]

  --force         Recreate VMs if they already exist
  --no-prompt     Use defaults / lab.env without path prompts
  --prompt        Force path prompts (default when interactive)
  --smoke         Boot the gateway once and power it off. Off by default: the
                  guest agent install must be the first boot, and a hard stop
                  can leave the Windows volume unclean
  --no-smoke      Skip the power-on test (the default)
  --no-hold       Leave the SQL Server and Configuration Manager services enabled.
                  By default hold-services.tsv disables them on the disk until
                  lab-ctl.sh restore-services runs
  --no-plant      Do not plant the guest agent on the disks. Only for disks that
                  were already serviced another way
  --topology FILE Override topology TSV (default: config/topology.tsv)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE=1 ;;
    --no-prompt) DO_PROMPT=0 ;;
    --prompt) DO_PROMPT=1 ;;
    --smoke) SMOKE=1 ;;
    --no-smoke) SMOKE=0 ;;
    --no-plant) PLANT=0 ;;
    --no-hold) PVE_HOLD=0 ;;
    --topology) TOPOLOGY_FILE="${2:?}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
  shift
done

load_config "$DO_PROMPT"
save_resolved_paths_hint
pve_prepare

: "${TOPOLOGY_FILE:=${ROOT_DIR}/config/topology.tsv}"
[[ -f "$TOPOLOGY_FILE" ]] || die "Topology file not found: $TOPOLOGY_FILE"

converted_disk() {
  local base="$1" stem
  stem="${base%.*}"
  printf '%s/%s.qcow2\n' "$CONVERT_DIR" "$stem"
}

vmid_owner() {
  local want="$1" vmid name node status
  while IFS=$'\t' read -r vmid name node status || [[ -n "${vmid:-}" ]]; do
    [[ "$vmid" == "$want" ]] || continue
    printf '%s\n' "$name"
    return 0
  done < <(pve_resources)
  return 1
}

create_one_vm() {
  local name="$1" memory_mb="$2" cpus="$3" disk_basename="$4" nic1="$5" nic2="$6"
  local src vmid ostype row found node status sata net0 net1 body owner
  local -a args=()

  src="$(converted_disk "$disk_basename")"
  [[ -f "$src" ]] || die "Converted disk missing: $src (run phase 2 first)"
  row="$(pve_guest_row "$name")" || die "No Proxmox guest id for ${name}"
  IFS=$'\t' read -r vmid ostype <<<"$row"

  if [[ "$nic1" != "corp" ]]; then
    die "Unsupported nic1='${nic1}' for ${name}"
  fi
  if [[ "$nic2" != "nat" && "$nic2" != "-" && -n "$nic2" ]]; then
    die "Unsupported nic2='${nic2}' for ${name}"
  fi

  if row="$(pve_find_name "$name")"; then
    IFS=$'\t' read -r found node status <<<"$row"
    [[ "$found" == "$vmid" ]] || die "VM ${name} is VMID ${found}, not the lab id ${vmid}. Refusing to change it."
    [[ "$node" == "$PVE_NODE" ]] || die "VM ${name} is on node ${node}, not ${PVE_NODE}"
    if [[ "$FORCE" -eq 1 ]]; then
      hv_delete_vm "$name"
    else
      sata="$(pve_config_value "$vmid" sata0)"
      if [[ -n "$sata" ]]; then
        log "VM ${name} already exists — skipping create (use --force to recreate)"
        return 0
      fi
      log "VM ${name} exists without its disk — importing $(basename "$src")"
      attach_disk "$name" "$vmid" "$src"
      return 0
    fi
  fi

  if owner="$(vmid_owner "$vmid")"; then
    die "Proxmox VMID ${vmid} is already ${owner}. Refusing to create ${name}."
  fi

  lab_identity_load "$name" || die "No hardware identity recorded for ${name}"
  net0="e1000=${ID_MAC1},bridge=${PVE_BRIDGE}"
  net1=""
  if [[ "$nic2" == "nat" ]]; then
    [[ "$ID_MAC2" != "-" ]] || die "No second MAC recorded for ${name}"
    net1="e1000=${ID_MAC2},bridge=${PVE_INTERNET_BRIDGE}"
  fi
  log "Creating VM ${name} (vmid=${vmid} ostype=${ostype} mem=${memory_mb}MB cpus=${cpus})"
  args=(
    vmid "$vmid"
    name "$name"
    memory "$memory_mb"
    cores "$cpus"
    ostype "$ostype"
    bios ovmf
    machine q35
    cpu host
    agent 1
    onboot 0
    net0 "$net0"
    efidisk0 "${PVE_STORAGE}:1,efitype=4m,pre-enrolled-keys=0"
    smbios1 "uuid=${ID_UUID}"
    description "$(lab_vm_description "$name" "$(lab_vm_role "$name")")"
  )
  if [[ -n "$net1" ]]; then
    args+=(net1 "$net1")
  fi
  body="$(pve_form "${args[@]}")"
  pve_call POST "/nodes/$(pve_quote "$PVE_NODE")/qemu" --data "$body"
  pve_expect POST "/nodes/${PVE_NODE}/qemu"
  pve_follow "$PVE_RESPONSE"
  attach_disk "$name" "$vmid" "$src"
  log "Created ${name}"
}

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

smoke_one() {
  local name="$1" row vmid
  row="$(pve_find_name "$name")" || die "Smoke: ${name} is not registered"
  vmid="${row%%$'\t'*}"
  log "Smoke: starting ${name}. This does not wait for the QEMU guest agent."
  pve_power "$vmid" start
  log "Smoke: powering off ${name}"
  pve_power "$vmid" stop
  log "Smoke: ${name} OK"
}

log "Proxmox node=${PVE_NODE} import=${PVE_IMPORT_STORAGE} disks=${PVE_STORAGE} bridge=${PVE_BRIDGE}"
log "CONVERT_DIR=$CONVERT_DIR"

# A guest that already has its disk is not imported again, so its local disk
# is not touched either.
# The VM is not on the node yet (or --force recreates it).
needs_vm() {
  [[ "$FORCE" -eq 1 ]] && return 0
  ! pve_find_name "$1" >/dev/null
}

needs_disk() {
  local name="$1" row vmid
  [[ "$FORCE" -eq 1 ]] && return 0
  row="$(pve_find_name "$name")" || return 0
  vmid="${row%%$'\t'*}"
  [[ -z "$(pve_config_value "$vmid" sata0)" ]]
}

# Delete the VMs this run rebuilds (LAB_REBUILD, LAB_REBUILD_ALL). They are
# then missing, so the loops below build them like any other missing VM.
lab_rebuild_apply servers

upload_paths=()
build_items=()
plant_names=()
plant_paths=()
while IFS=$'\t' read -r name role memory_mb cpus disk nic1 nic2 notes || [[ -n "${name:-}" ]]; do
  [[ -z "${name:-}" || "$name" =~ ^# ]] && continue
  [[ "$name" == "name" ]] && continue
  src="$(converted_disk "$disk")"
  [[ -f "$src" ]] || die "Converted disk missing: ${src} (run phase 2 first)"
  upload_paths+=("$src")
  if needs_vm "$name"; then
    nics=1
    [[ "$nic2" == "nat" ]] && nics=2
    build_items+=("${name}:${nics}")
  fi
  if [[ "$PLANT" -eq 1 ]] && needs_disk "$name"; then
    plant_names+=("$name")
    plant_paths+=("$src")
  fi
done <"$TOPOLOGY_FILE"

# Record (or reuse) each new VM's UUID and MACs, and begin its build record.
lab_build_prepare ${build_items[@]+"${build_items[@]}"}

# Everything that can be done to a disk on this machine is done before it is
# copied. The guest has never booted, so nothing has to be stopped first.
for i in "${!plant_names[@]}"; do
  pve_plant_disk "${plant_names[$i]}" "${plant_paths[$i]}" </dev/null
done
pve_plan_uploads "${upload_paths[@]}"
pve_check_copy

created=()
while IFS=$'\t' read -r name role memory_mb cpus disk nic1 nic2 notes || [[ -n "${name:-}" ]]; do
  [[ -z "${name:-}" || "$name" =~ ^# ]] && continue
  [[ "$name" == "name" ]] && continue
  create_one_vm "$name" "$memory_mb" "$cpus" "$disk" "$nic1" "$nic2"
  created+=("$name")
done <"$TOPOLOGY_FILE"

if [[ "$SMOKE" -eq 0 ]]; then
  log "Skipping smoke boot. Stage 5 starts the lab and waits for the QEMU guest agent."
fi
if [[ "$SMOKE" -eq 1 && ${#created[@]} -gt 0 ]]; then
  smoke_target=""
  for n in HYD-GW1 HYD-DC1 HYD-CM1; do
    for c in "${created[@]}"; do
      if [[ "$c" == "$n" ]]; then smoke_target="$n"; break 2; fi
    done
  done
  if [[ -z "$smoke_target" ]]; then
    smoke_target="${created[0]}"
  fi
  smoke_one "$smoke_target"
fi

marker_set "${MARKERS_DIR}/create-vms.done"
log "Phase 3 create complete (${#created[@]} VMs from topology)"
log "Proxmox node: ${PVE_NODE}"
