#!/usr/bin/env bash
# libvirt: build the client VMs named on the command line from the
# generalized WindowsParent image. Each client is a qcow2 child of one shared
# read-only copy of the parent, with the Secure Boot build of OVMF (no keys
# enrolled: distributions such as Arch ship no enrolled variables file, and
# Windows boots without them) and an emulated TPM 2.0. The answer file, first-boot script and
# guest agent go onto the child only. Called by scripts/build-clients.sh.

set -euo pipefail
HV_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/config.sh
source "${HV_DIR}/../../lib/config.sh"
# shellcheck source=load.sh
source "${HV_DIR}/load.sh"
# shellcheck source=guest-agent.sh
source "${HV_DIR}/guest-agent.sh"

NAMES=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-prompt|--prompt) ;;
    -h|--help) sed -n '2,7p' "$0"; exit 0 ;;
    -*) die "Unknown option: $1" ;;
    *) NAMES+=("$1") ;;
  esac
  shift
done
[[ "${#NAMES[@]}" -gt 0 ]] || { log "No clients to build"; exit 0; }

load_config 0
: "${LIBVIRT_URI:=qemu:///system}"
: "${LIBVIRT_VIRTIO_ISO:=${PVE_VIRTIO_ISO:-}}"
: "${PVE_VIRTIO_ISO:=${LIBVIRT_VIRTIO_ISO:-}}"
require_cmd virsh
require_cmd virt-install
require_cmd qemu-img
command -v swtpm >/dev/null 2>&1 || die "swtpm is required for the clients' TPM 2.0 (Arch: pacman -S swtpm; Debian: apt install swtpm swtpm-tools)"

CORPNET_NAME="${LAB_PREFIX}-${LAB_NETWORK_NAME}"
PARENT_SRC="$(lab_converted_disk "${NAMES[0]}")"
[[ -f "$PARENT_SRC" ]] || die "Converted parent disk missing: ${PARENT_SRC} (run stage 2)"
BASE_DIR="$(lv_parent_dir)"
BASE="${BASE_DIR}/WindowsParent.qcow2"

# One shared parent copy under VM_ROOT, read-only. The converted disk in
# CONVERT_DIR stays where it is; reset removes both.
if [[ ! -f "$BASE" ]]; then
  ensure_dir "$BASE_DIR"
  log "Copying WindowsParent → ${BASE}"
  if ! cp --reflink=always -- "$PARENT_SRC" "${BASE}.part" 2>/dev/null; then
    cp -- "$PARENT_SRC" "${BASE}.part" || die "Could not copy ${PARENT_SRC}"
  fi
  mv -f -- "${BASE}.part" "$BASE"
fi
lv_allow_qemu_disk "$BASE"
chmod 444 "$BASE"

items=()
for name in "${NAMES[@]}"; do
  lab_is_client "$name" || die "${name} is not a client in config/clients.tsv"
  hv_vm_exists "$name" && die "${name} already exists"
  items+=("${name}:1")
done
lab_build_prepare "${items[@]}"

for name in "${NAMES[@]}"; do
  child="${VM_ROOT}/${name}/${name}.qcow2"
  ensure_dir "$(dirname "$child")"
  rm -f -- "$child"
  log "Creating the ${name} disk as a child of WindowsParent"
  qemu-img create -q -f qcow2 -F qcow2 -b "$BASE" "$child"
  lv_allow_qemu_disk "$child"
  lv_plant_disk "$name" "$child" </dev/null

  lab_identity_load "$name" || die "No hardware identity recorded for ${name}"
  memory="$(lab_client_memory_mb "$name")"
  cpus="$(lab_client_cpus "$name")"
  log "Creating VM ${name} (mem=${memory}MB cpus=${cpus} uuid=${ID_UUID}, Secure Boot firmware, TPM 2.0)"
  virt-install \
    --connect "$LIBVIRT_URI" \
    --name "$name" \
    --uuid "$ID_UUID" \
    --memory "$memory" \
    --vcpus "$cpus" \
    --cpu host-passthrough \
    --machine q35 \
    --boot "uefi,firmware.feature0.name=secure-boot,firmware.feature0.enabled=yes,firmware.feature1.name=enrolled-keys,firmware.feature1.enabled=no" \
    --tpm "backend.type=emulator,backend.version=2.0,model=tpm-crb" \
    --clock "offset=timezone,xpath0.set=./@timezone=${LAB_TIMEZONE}" \
    --os-variant win11 \
    --disk "path=${child},format=qcow2,bus=sata" \
    --channel unix,target_type=virtio,name=org.qemu.guest_agent.0 \
    --network "network=${CORPNET_NAME},model=e1000,mac=${ID_MAC1}" \
    --import \
    --noautoconsole \
    --noreboot \
    --graphics vnc,listen=127.0.0.1
  lv_ensure_agent_channel "$name"
  hv_set_description "$name" "$(lab_vm_description "$name" "$(lab_vm_role "$name")")"
  log "Created ${name}"
done
