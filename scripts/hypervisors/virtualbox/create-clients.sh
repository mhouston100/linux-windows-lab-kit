#!/usr/bin/env bash
# VirtualBox: build the client VMs named on the command line from the
# generalized WindowsParent image. Each client gets its own reflink copy of the
# converted parent (with a new medium UUID), EFI with Secure Boot and the
# Microsoft keys, and a TPM 2.0. The answer file, first-boot script and Guest
# Additions go onto the copy before its first start. Called by
# scripts/build-clients.sh.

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
require_cmd VBoxManage
CORPNET_INTNET="${LAB_PREFIX}-${LAB_NETWORK_NAME}"
GUESTS_FILE="${ROOT_DIR}/config/hypervisors/virtualbox/guests.tsv"
PARENT_SRC="$(lab_converted_disk "${NAMES[0]}")"
[[ -f "$PARENT_SRC" ]] || die "Converted parent disk missing: ${PARENT_SRC} (run stage 2)"

vb_ostype() {
  awk -F'\t' -v n="$1" '$1 == n {print $2; found=1} END {if (!found) print "Windows11_64"}' "$GUESTS_FILE"
}

for name in "${NAMES[@]}"; do
  lab_is_client "$name" || die "${name} is not a client in config/clients.tsv"
  hv_vm_exists "$name" && die "${name} already exists"
done

for name in "${NAMES[@]}"; do
  lab_build_prepare "${name}:1"
  disk="${VM_ROOT}/${name}/${name}.vdi"
  ensure_dir "$(dirname "$disk")"
  rm -f -- "$disk"
  log "Copying WindowsParent → ${disk}"
  if ! cp --reflink=always -- "$PARENT_SRC" "$disk" 2>/dev/null; then
    cp -- "$PARENT_SRC" "$disk" || die "Could not copy ${PARENT_SRC}"
  fi
  VBoxManage internalcommands sethduuid "$disk" >/dev/null

  memory="$(lab_client_memory_mb "$name")"
  cpus="$(lab_client_cpus "$name")"
  log "Creating VM ${name} (mem=${memory}MB cpus=${cpus} uuid=${ID_UUID}, Secure Boot, TPM 2.0)"
  VBoxManage createvm --name "$name" --ostype "$(vb_ostype "$name")" --register --basefolder "$VM_ROOT" --uuid "$ID_UUID"
  VBoxManage modifyvm "$name" \
    --memory "$memory" \
    --cpus "$cpus" \
    --firmware efi \
    --tpm-type 2.0 \
    --vram 128 \
    --graphicscontroller vboxsvga \
    --boot1 disk --boot2 none --boot3 none --boot4 none \
    --rtcuseutc on \
    --mouse usbtablet \
    --nic1 intnet \
    --intnet1 "$CORPNET_INTNET" \
    --nictype1 82540EM \
    --macaddress1 "$(lab_mac_plain "$ID_MAC1")" \
    --cableconnected1 on
  # Secure Boot with the Microsoft keys, as on a physical Windows 11 PC.
  VBoxManage modifynvram "$name" inituefivarstore
  VBoxManage modifynvram "$name" enrollmssignatures
  VBoxManage modifynvram "$name" enrollorclpk
  VBoxManage modifynvram "$name" secureboot --enable
  VBoxManage storagectl "$name" --name "SATA" --add sata --controller IntelAhci --portcount 4 --bootable on
  VBoxManage storageattach "$name" --storagectl "SATA" --port 0 --device 0 --type hdd --medium "$disk"
  ga_enable_features "$name"
  hv_set_description "$name" "$(lab_vm_description "$name" "$(lab_vm_role "$name")")"
  # Answer file, first boot, build info and Guest Additions, before the first start.
  ga_prepare_vm "$name"
  log "Created ${name}"
done
