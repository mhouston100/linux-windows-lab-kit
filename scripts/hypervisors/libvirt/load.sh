#!/usr/bin/env bash
# libvirt backend. Local QEMU/KVM through virsh, same hv_* hooks as VirtualBox.

# shellcheck source=prereqs.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/prereqs.sh"
# shellcheck source=verify.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/verify.sh"
# shellcheck source=guest-agent.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/guest-agent.sh"

: "${LIBVIRT_URI:=qemu:///system}"

lv_virsh() {
  virsh -c "$LIBVIRT_URI" "$@"
}

# QEMU on qemu:///system runs as libvirt-qemu. It must traverse VM_ROOT
# and read the qcow2. Do not make VM_ROOT world-readable.
lv_allow_qemu_disk() {
  local dest="$1" dir
  [[ -f "$dest" ]] || return 0
  chmod 644 "$dest"
  dir="$(dirname "$dest")"
  chmod 755 "$dir"
  if [[ -n "${VM_ROOT:-}" && -d "$VM_ROOT" ]]; then
    chmod 711 "$VM_ROOT"
  fi
}

lv_has_agent_channel() {
  lv_virsh dumpxml "$1" 2>/dev/null | rg -q 'name=.org.qemu.guest_agent.0.'
}

lv_attach_xml() {
  local name="$1" tmp live=0
  tmp="$(mktemp)"
  cat >"$tmp"
  [[ "$(hv_vm_state "$name")" == "running" ]] && live=1
  if [[ "$live" -eq 1 ]]; then
    if ! lv_virsh attach-device "$name" "$tmp" --live --config; then
      lv_virsh attach-device "$name" "$tmp" --config
    fi
  else
    lv_virsh attach-device "$name" "$tmp" --config
  fi
  rm -f "$tmp"
}

# Stage 5 waits on qemu-agent-command. virt-install must expose the
# virtio-serial channel; existing guests get it here on start.
lv_ensure_agent_channel() {
  local name="$1" xml
  hv_vm_exists "$name" || return 0
  lv_has_agent_channel "$name" && return 0
  xml="$(lv_virsh dumpxml "$name")"
  if ! printf '%s' "$xml" | rg -q 'type=.virtio-serial.'; then
    log "Adding virtio-serial on ${name}"
    lv_attach_xml "$name" >/dev/null <<'EOF'
<controller type='virtio-serial' index='0'/>
EOF
  fi
  log "Adding QEMU guest agent channel on ${name}"
  lv_attach_xml "$name" >/dev/null <<'EOF'
<channel type='unix'>
  <source mode='bind'/>
  <target type='virtio' name='org.qemu.guest_agent.0'/>
</channel>
EOF
}

lv_state_word() {
  case "$1" in
    running) printf 'running' ;;
    "shut off"|shutoff) printf 'poweroff' ;;
    paused) printf 'paused' ;;
    crashed) printf 'aborted' ;;
    *) printf '%s' "${1:-missing}" ;;
  esac
}

hv_disk_format() {
  printf '%s\n' qcow2
}

hv_vm_exists() {
  lv_virsh dominfo "$1" >/dev/null 2>&1
}

hv_vm_state() {
  local state
  if ! state="$(lv_virsh domstate "$1" 2>/dev/null)"; then
    printf 'missing'
    return 0
  fi
  lv_state_word "$state"
}

hv_delete_vm() {
  local name="$1" state
  hv_vm_exists "$name" || {
    log "VM ${name} is not registered"
    return 0
  }
  state="$(hv_vm_state "$name")"
  if [[ "$state" != "poweroff" && "$state" != "missing" ]]; then
    log "Stopping ${name} before delete"
    lv_virsh destroy "$name" >/dev/null || true
  fi
  log "Deleting VM ${name}"
  # --tpm drops a client's TPM state too, so a rebuild with the same UUID
  # starts with an empty TPM. Older libvirt without --tpm keeps it.
  # --snapshots-metadata lets a VM with a labkit-clean snapshot go; the
  # overlay files are removed with the disk.
  lv_virsh undefine "$name" --nvram --tpm --snapshots-metadata >/dev/null 2>&1 \
    || lv_virsh undefine "$name" --nvram --snapshots-metadata >/dev/null
}

# libvirt keeps the disk when a domain is undefined. A rebuild needs a fresh
# copy, so remove the VM's own disk under VM_ROOT (never the converted source).
hv_delete_vm_disk() {
  local name="$1" disk
  lab_is_lab_vm "$name" || die "Refusing to delete the disk of ${name}: not a lab VM"
  [[ "$name" == "${LAB_PREFIX:?}-"* ]] || die "Refusing to delete the disk of ${name}"
  disk="${VM_ROOT:?}/${name}/${name}.qcow2"
  if [[ -f "$disk" ]]; then
    log "Deleting disk ${disk}"
    rm -f -- "$disk"
  fi
  # Overlays from labkit snapshots (see hv_snapshot_take).
  rm -f -- "${VM_ROOT}/${name}/${name}".labkit-*.qcow2
}

# --- Client checks -------------------------------------------------------------

# The firmware and TPM the clients use (create-clients.sh passes the same).
LV_CLIENT_BOOT="uefi,firmware.feature0.name=secure-boot,firmware.feature0.enabled=yes,firmware.feature1.name=enrolled-keys,firmware.feature1.enabled=no"
LV_CLIENT_TPM="backend.type=emulator,backend.version=2.0,model=tpm-crb"

# Client checks before stage 7 changes anything: swtpm for the TPM, and
# Secure Boot firmware libvirt can pick. The firmware check defines a
# throwaway domain with no disk (never started) and removes it again.
hv_client_preflight() {
  local probe="${LAB_PREFIX:-HYD}-labkit-probe" xml rc=0 loader
  if ! command -v swtpm >/dev/null 2>&1; then
    warn "swtpm is required for the clients' TPM 2.0 (Arch: pacman -S swtpm; Debian: apt install swtpm swtpm-tools)"
    return 1
  fi
  xml="$(mktemp)"
  lv_virsh undefine "$probe" --nvram >/dev/null 2>&1 || true
  if ! virt-install --connect "$LIBVIRT_URI" --name "$probe" --memory 1024 --vcpus 1 \
      --machine q35 --boot "$LV_CLIENT_BOOT" --tpm "$LV_CLIENT_TPM" --os-variant win11 \
      --disk none --network none --graphics none --import --print-xml >"$xml" 2>/dev/null; then
    warn "virt-install could not describe a Secure Boot client"
    rm -f -- "$xml"
    return 1
  fi
  if lv_virsh define "$xml" >/dev/null 2>&1; then
    loader="$(lv_virsh dumpxml "$probe" 2>/dev/null | sed -n 's|.*<loader[^>]*>\(.*\)</loader>.*|\1|p' | head -n 1)"
    lv_virsh undefine "$probe" --nvram >/dev/null 2>&1 || true
    log "Secure Boot firmware for clients: ${loader:-chosen by libvirt}"
  else
    warn "libvirt has no Secure Boot UEFI firmware for q35 (install edk2-ovmf / ovmf)"
    rc=1
  fi
  rm -f -- "$xml"
  return "$rc"
}

# --- Snapshots -------------------------------------------------------------------
# A shut-off VM gets an external disk-only snapshot: the current disk becomes
# read-only and a new overlay takes the writes. Reverting an external
# snapshot needs libvirt 9.9 or later.

hv_snapshot_check() {
  local version major minor
  version="$(lv_virsh version --daemon 2>/dev/null | awk '/daemon/ {print $NF}')"
  IFS=. read -r major minor _ <<<"${version:-0.0.0}"
  if [[ "${major:-0}" -lt 9 || ( "${major:-0}" -eq 9 && "${minor:-0}" -lt 9 ) ]]; then
    warn "libvirt ${version:-unknown} is older than 9.9. Taking the labkit-clean snapshot may work, but reverting to it may fail."
  fi
}

hv_snapshot_has() {
  lv_virsh snapshot-list "$1" --name 2>/dev/null | grep -qx -- "$2"
}

hv_snapshot_take() {
  local name="$1" snap="$2" desc="$3" target
  target="$(lv_virsh domblklist "$name" --details | awk '$1 == "file" && $2 == "disk" {print $3; exit}')"
  [[ -n "$target" ]] || die "No disk found on ${name}"
  lv_virsh snapshot-create-as --domain "$name" --name "$snap" --description "$desc" \
    --disk-only --atomic \
    --diskspec "${target},snapshot=external,file=${VM_ROOT}/${name}/${name}.${snap}.qcow2" >/dev/null
}

hv_snapshot_revert() {
  lv_virsh snapshot-revert --domain "$1" --snapshotname "$2" >/dev/null
}

hv_close_lab_media() {
  return 0
}

hv_local_vm_dirs() {
  local name dest
  while IFS= read -r name; do
    dest="${VM_ROOT}/${name}"
    [[ -d "$dest" ]] && printf '%s\n' "$dest"
  done < <(lab_all_vm_names)
  dest="$(lv_parent_dir)"
  [[ -d "$dest" ]] && printf '%s\n' "$dest"
  return 0
}

# The shared read-only WindowsParent copy the client disks are children of.
lv_parent_dir() {
  printf '%s\n' "${VM_ROOT:?}/${LAB_PREFIX:?}-WindowsParent"
}

hv_host_memory() {
  local stats free total
  case "${LIBVIRT_URI:-qemu:///system}" in
    qemu:///system|qemu:///session) lab_local_memory; return 0 ;;
  esac
  # A remote host: free + buffers + cached, as nodememstats reports them (KiB).
  stats="$(lv_virsh nodememstats 2>/dev/null)" || return 1
  total="$(awk '$1 == "total" {print int($3/1024)}' <<<"$stats")"
  free="$(awk '$1 ~ /^(free|buffers|cached)$/ {s += $3} END {print int(s/1024)}' <<<"$stats")"
  printf '%s %s\n' "$free" "$total"
}

hv_set_description() {
  # --title writes the window title. The checkpoint reads the description.
  # Shut-off guests only have persistent config.
  lv_virsh desc "$1" --config --new-desc "$2" >/dev/null
}

hv_description_ok() {
  local text
  text="$(lv_virsh desc "$1" 2>/dev/null || true)"
  [[ -n "$text" && "$text" != "No description for domain:"* ]]
}

hv_stage_needs_privileges() {
  [[ "$1" == "3" || "$1" == "7" ]]
}

hv_prepare_privileged() {
  ga_sudo_begin
}

hv_finish_privileged() {
  [[ "${GA_PRIV_HOLD:-0}" == 1 ]] && return 0
  if declare -F ga_sudo_end >/dev/null; then
    ga_sudo_end
  fi
}
