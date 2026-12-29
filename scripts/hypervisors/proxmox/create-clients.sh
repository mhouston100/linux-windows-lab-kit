#!/usr/bin/env bash
# Proxmox: build the client VMs named on the command line from the
# generalized WindowsParent image. Each client disk starts as a local qcow2
# child of the converted parent; the answer file, first-boot script and guest
# agent are planted on the child, which is then flattened, uploaded and
# imported. The VM gets OVMF with the Microsoft Secure Boot keys and a TPM 2.0
# state disk. Called by scripts/build-clients.sh.

set -euo pipefail
HV_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/config.sh
source "${HV_DIR}/../../lib/config.sh"
# shellcheck source=load.sh
source "${HV_DIR}/load.sh"

NAMES=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-prompt|--prompt) ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    -*) die "Unknown option: $1" ;;
    *) NAMES+=("$1") ;;
  esac
  shift
done
[[ "${#NAMES[@]}" -gt 0 ]] || { log "No clients to build"; exit 0; }

load_config 0
pve_prepare
require_cmd qemu-img
PARENT_SRC="$(lab_converted_disk "${NAMES[0]}")"
[[ -f "$PARENT_SRC" ]] || die "Converted parent disk missing: ${PARENT_SRC} (run stage 2)"
WORK="${CONVERT_DIR}/clients"
ensure_dir "$WORK"

for name in "${NAMES[@]}"; do
  lab_is_client "$name" || die "${name} is not a client in config/clients.tsv"
  hv_vm_exists "$name" && die "${name} already exists"
done
pve_check_copy

for name in "${NAMES[@]}"; do
  row="$(pve_guest_row "$name")" || die "No Proxmox guest id for ${name} in config/hypervisors/proxmox/guests.tsv"
  IFS=$'\t' read -r vmid ostype <<<"$row"
  if owner="$(vmid_owner "$vmid")"; then
    die "Proxmox VMID ${vmid} is already ${owner}. Refusing to create ${name}."
  fi
  lab_build_prepare "${name}:1"

  overlay="${WORK}/${name}.child.qcow2"
  flat="${WORK}/${name}.qcow2"
  rm -f -- "$overlay" "$flat"
  log "Creating the ${name} disk as a child of WindowsParent"
  qemu-img create -q -f qcow2 -F qcow2 -b "$PARENT_SRC" "$overlay"
  pve_plant_disk "$name" "$overlay" </dev/null
  log "Flattening ${name} for upload"
  qemu-img convert -O qcow2 "$overlay" "$flat"
  rm -f -- "$overlay"
  pve_plan_uploads "$flat"

  memory="$(lab_client_memory_mb "$name")"
  cpus="$(lab_client_cpus "$name")"
  log "Creating VM ${name} (vmid=${vmid} mem=${memory}MB cpus=${cpus} uuid=${ID_UUID}, Secure Boot, TPM 2.0)"
  body="$(pve_form \
    vmid "$vmid" \
    name "$name" \
    memory "$memory" \
    cores "$cpus" \
    ostype "$ostype" \
    bios ovmf \
    machine q35 \
    cpu host \
    agent 1 \
    onboot 0 \
    net0 "e1000=${ID_MAC1},bridge=${PVE_BRIDGE}" \
    efidisk0 "${PVE_STORAGE}:1,efitype=4m,pre-enrolled-keys=1" \
    tpmstate0 "${PVE_STORAGE}:1,version=v2.0" \
    smbios1 "uuid=${ID_UUID}" \
    description "$(lab_vm_description "$name" "$(lab_vm_role "$name")")")"
  pve_call POST "/nodes/$(pve_quote "$PVE_NODE")/qemu" --data "$body"
  pve_expect POST "/nodes/${PVE_NODE}/qemu"
  pve_follow "$PVE_RESPONSE"
  attach_disk "$name" "$vmid" "$flat"
  rm -f -- "$flat"
  log "Created ${name}"
done
