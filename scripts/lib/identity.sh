#!/usr/bin/env bash
# Hardware identity and build records for each lab VM.
#
# config/lab-identity.tsv (gitignored, kept by a reset) records each VM's
# SMBIOS UUID and network adapter MACs the first time it is built. Every
# rebuild reuses them, so Windows sees the same hardware (activation stays
# put) and a DHCP reservation keeps matching.
#
# TMP_DIR/vm-builds.tsv (removed by a reset) records when each VM was built
# and which domain generation it belongs to. A new generation starts every
# time the domain controller is built.
#
# The same facts are written into the guest under HKLM\SOFTWARE\LabKit before
# its first boot (lab_tattoo_mounted).

LAB_IDENTITY_HEADER=$'# Hardware identity per lab VM. Written on first build, reused on every rebuild.\n# Delete a row to give that VM new values on its next build.\n# name\tuuid\tmac1\tmac2\tip'

lab_identity_file() {
  printf '%s\n' "${LAB_IDENTITY_FILE:-${ROOT_DIR}/config/lab-identity.tsv}"
}

lab_builds_file() {
  printf '%s\n' "${TMP_DIR:?}/vm-builds.tsv"
}

lab_new_uuid() {
  if [[ -r /proc/sys/kernel/random/uuid ]]; then
    tr '[:upper:]' '[:lower:]' </proc/sys/kernel/random/uuid
  else
    python3 -c 'import uuid; print(uuid.uuid4())'
  fi
}

# A random MAC in the QEMU/KVM range (52:54:00). Every backend accepts it.
lab_new_mac() {
  local b
  b="$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
  printf '52:54:00:%s:%s:%s\n' "${b:0:2}" "${b:2:2}" "${b:4:2}"
}

lab_mac_ok() {
  [[ "$1" =~ ^[0-9a-f]{2}(:[0-9a-f]{2}){5}$ ]]
}

lab_uuid_ok() {
  [[ "$1" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]
}

# MAC without separators, upper case. VirtualBox --macaddressN wants this.
lab_mac_plain() {
  local m="${1//:/}"
  printf '%s\n' "${m^^}"
}

# Print the identity row for $1 (name uuid mac1 mac2 ip), or return 1.
lab_identity_row() {
  local want="$1" file name uuid mac1 mac2 ip
  file="$(lab_identity_file)"
  [[ -f "$file" ]] || return 1
  while IFS=$'\t' read -r name uuid mac1 mac2 ip || [[ -n "${name:-}" ]]; do
    [[ -z "${name:-}" || "$name" =~ ^# ]] && continue
    if [[ "$name" == "$want" ]]; then
      printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$uuid" "${mac1:--}" "${mac2:--}" "${ip:--}"
      return 0
    fi
  done <"$file"
  return 1
}

# Replace (or add) the row for $1 with the given fields. The file is rewritten
# through a temporary copy so a failed write leaves the old one.
lab_identity_write() {
  local name="$1" uuid="$2" mac1="$3" mac2="$4" ip="$5" file tmp row_name
  file="$(lab_identity_file)"
  tmp="$(mktemp "${file}.XXXXXX")"
  if [[ -f "$file" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      row_name="${line%%$'\t'*}"
      [[ "$line" != \#* && -n "$line" && "$row_name" == "$name" ]] && continue
      printf '%s\n' "$line"
    done <"$file" >"$tmp"
  else
    printf '%s\n' "$LAB_IDENTITY_HEADER" >"$tmp"
  fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$uuid" "$mac1" "$mac2" "$ip" >>"$tmp"
  chmod 644 "$tmp"
  mv -f -- "$tmp" "$file"
}

# Every MAC already recorded, one per line.
lab_identity_macs() {
  local file name uuid mac1 mac2 ip
  file="$(lab_identity_file)"
  [[ -f "$file" ]] || return 0
  while IFS=$'\t' read -r name uuid mac1 mac2 ip || [[ -n "${name:-}" ]]; do
    [[ -z "${name:-}" || "$name" =~ ^# ]] && continue
    [[ "$mac1" != "-" ]] && printf '%s\n' "$mac1"
    [[ "$mac2" != "-" ]] && printf '%s\n' "$mac2"
  done <"$file"
}

lab_unique_mac() {
  local mac used
  used="$(lab_identity_macs)"
  while :; do
    mac="$(lab_new_mac)"
    grep -qx -- "$mac" <<<"$used" || break
  done
  printf '%s\n' "$mac"
}

# Set ID_UUID, ID_MAC1, ID_MAC2 (or "-"), ID_IP for VM $1 with $2 network
# adapters (1 or 2). Values are recorded on first use and reused after that.
# A recorded row with a missing second MAC gets one when a second NIC appears.
lab_identity_ensure() {
  local name="$1" nics="${2:-1}" row changed=0 _n
  ID_UUID=""; ID_MAC1="-"; ID_MAC2="-"; ID_IP="-"
  if row="$(lab_identity_row "$name")"; then
    IFS=$'\t' read -r _n ID_UUID ID_MAC1 ID_MAC2 ID_IP <<<"$row"
  fi
  if ! lab_uuid_ok "${ID_UUID:-}"; then
    ID_UUID="$(lab_new_uuid)"
    changed=1
  fi
  if ! lab_mac_ok "${ID_MAC1:-}"; then
    ID_MAC1="$(lab_unique_mac)"
    changed=1
  fi
  if [[ "$nics" -ge 2 ]] && ! lab_mac_ok "${ID_MAC2:-}"; then
    ID_MAC2="$(lab_unique_mac)"
    changed=1
  fi
  [[ -n "${ID_IP:-}" ]] || ID_IP="-"
  if [[ "$changed" -eq 1 ]]; then
    lab_identity_write "$name" "$ID_UUID" "$ID_MAC1" "$ID_MAC2" "$ID_IP"
    log "Recorded hardware identity for ${name}: uuid ${ID_UUID}, mac ${ID_MAC1}${ID_MAC2:+ ${ID_MAC2}}"
  else
    log "Reusing the recorded hardware identity for ${name}"
  fi
  export ID_UUID ID_MAC1 ID_MAC2 ID_IP
}

# Record the address a VM leases, for its DHCP reservation.
lab_identity_set_ip() {
  local name="$1" ip="$2" row _n uuid mac1 mac2 old
  row="$(lab_identity_row "$name")" || return 1
  IFS=$'\t' read -r _n uuid mac1 mac2 old <<<"$row"
  [[ "$old" == "$ip" ]] && return 0
  lab_identity_write "$name" "$uuid" "$mac1" "$mac2" "$ip"
}

# --- Build records ---------------------------------------------------------

# Print the build row for $1 (name built_at domain_gen verified_at snapshot).
lab_build_row() {
  local want="$1" file name rest
  file="$(lab_builds_file)"
  [[ -f "$file" ]] || return 1
  while IFS=$'\t' read -r name rest || [[ -n "${name:-}" ]]; do
    [[ -z "${name:-}" || "$name" =~ ^# ]] && continue
    if [[ "$name" == "$want" ]]; then
      printf '%s\t%s\n' "$name" "$rest"
      return 0
    fi
  done <"$file"
  return 1
}

lab_build_write() {
  local name="$1" built="$2" gen="$3" verified="$4" snap="$5" file tmp line
  file="$(lab_builds_file)"
  ensure_dir "$(dirname "$file")"
  tmp="$(mktemp "${file}.XXXXXX")"
  if [[ -f "$file" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ "$line" != \#* && -n "$line" && "${line%%$'\t'*}" == "$name" ]] && continue
      printf '%s\n' "$line"
    done <"$file" >"$tmp"
  else
    printf '# name\tbuilt_at\tdomain_generation\tverified_at\tsnapshot\n' >"$tmp"
  fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$built" "$gen" "${verified:--}" "${snap:--}" >>"$tmp"
  mv -f -- "$tmp" "$file"
}

# Field $2 (2 built_at, 3 domain_gen, 4 verified_at, 5 snapshot) of VM $1.
lab_build_field() {
  local row
  row="$(lab_build_row "$1")" || return 1
  awk -F'\t' -v f="$2" '{print $f}' <<<"$row"
}

# The domain generation the lab is on: the domain controller's, or "unknown"
# when it predates these records.
lab_domain_generation() {
  local gen
  gen="$(lab_build_field "${LAB_DC:?}" 3 2>/dev/null || true)"
  printf '%s\n' "${gen:-unknown}"
}

# Start a build record for $1 now. The domain controller starts a new domain
# generation; every other VM joins the current one. Sets LAB_BUILT_AT and
# LAB_BUILD_GEN.
lab_build_begin() {
  local name="$1"
  LAB_BUILT_AT="$(date -Iseconds)"
  if [[ "$name" == "${LAB_DC:?}" ]]; then
    LAB_BUILD_GEN="$(lab_new_uuid)"
  else
    LAB_BUILD_GEN="$(lab_domain_generation)"
  fi
  lab_build_write "$name" "$LAB_BUILT_AT" "$LAB_BUILD_GEN" "-" "-"
  export LAB_BUILT_AT LAB_BUILD_GEN
}

# Mark $1 verified (now), keeping its build fields.
lab_build_verified() {
  local name="$1" row _n built gen verified snap
  row="$(lab_build_row "$name")" || return 0
  IFS=$'\t' read -r _n built gen verified snap <<<"$row"
  lab_build_write "$name" "$built" "$gen" "$(date -Iseconds)" "$snap"
}

lab_build_snapshot() {
  local name="$1" snap="$2" row _n built gen verified old
  row="$(lab_build_row "$name")" || return 0
  IFS=$'\t' read -r _n built gen verified old <<<"$row"
  lab_build_write "$name" "$built" "$gen" "$verified" "$snap"
}

# --- Build settings written into the guest ------------------------------------

# A VM whose build has begun and whose disk has not had its build settings
# written yet. The plant that mounts its disk next (stage 3 on libvirt and
# Proxmox, the first start on VirtualBox) writes them and clears the file.
lab_build_pending_file() {
  printf '%s\n' "${TMP_DIR:?}/build-pending/$1"
}

lab_build_pending() {
  [[ -f "$(lab_build_pending_file "$1")" ]]
}

# Begin the build of every VM named, the domain controller first so the
# others join its new domain generation. $1 is "name:nics", e.g. HYD-GW1:2.
lab_build_prepare() {
  local item name nics dc_first=() rest=()
  for item in "$@"; do
    if [[ "${item%%:*}" == "${LAB_DC:?}" ]]; then dc_first+=("$item"); else rest+=("$item"); fi
  done
  for item in ${dc_first[@]+"${dc_first[@]}"} ${rest[@]+"${rest[@]}"}; do
    name="${item%%:*}"
    nics="${item#*:}"
    [[ "$nics" == "$item" ]] && nics=1
    lab_identity_ensure "$name" "$nics"
    lab_build_begin "$name"
    ensure_dir "$(dirname "$(lab_build_pending_file "$name")")"
    printf '%s\n' "$LAB_BUILT_AT" >"$(lab_build_pending_file "$name")"
  done
}

# Load ID_UUID, ID_MAC1, ID_MAC2, ID_IP for $1 from the identity file.
lab_identity_load() {
  local row _n
  row="$(lab_identity_row "$1")" || return 1
  IFS=$'\t' read -r _n ID_UUID ID_MAC1 ID_MAC2 ID_IP <<<"$row"
}

# The kit commit this build came from, with "+dirty" when the tree has changes.
lab_kit_commit() {
  local commit
  commit="$(git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null || true)"
  [[ -n "$commit" ]] || { printf 'unknown\n'; return 0; }
  if [[ -n "$(git -C "$ROOT_DIR" status --porcelain --untracked-files=no 2>/dev/null || true)" ]]; then
    commit="${commit}+dirty"
  fi
  printf '%s\n' "$commit"
}

# One line about the build of $1, for the hypervisor's VM description.
lab_build_summary() {
  local name="$1" built
  built="$(lab_build_field "$name" 2 2>/dev/null || true)"
  [[ -n "$built" && "$built" != "-" ]] || return 0
  lab_identity_load "$name" || return 0
  printf 'built=%s | kit=%s | uuid=%s | mac=%s' "$built" "$(lab_kit_commit)" "$ID_UUID" "$ID_MAC1"
  [[ "$ID_MAC2" != "-" ]] && printf ',%s' "$ID_MAC2"
  printf '\n'
}

# The description for VM $1 with role $2: what it is, then its build.
lab_vm_description() {
  local name="$1" role="$2" build
  build="$(lab_build_summary "$name")"
  printf '%s | domain=%s | admin=%s\\%s | net=%s-%s%s\n' "$role" "${LAB_DOMAIN:-}" "${LAB_DOMAIN:-}" \
    "${LAB_ADMIN_USER:-}" "${LAB_PREFIX:-}" "${LAB_NETWORK_NAME:-CorpNet}" "${build:+ | ${build}}"
}

# HiveSet records for HKLM\SOFTWARE\LabKit on VM $1 with role $2.
lab_tattoo_records() {
  local name="$1" role="$2" key='LabKit' built gen
  lab_identity_load "$name" || return 1
  built="$(lab_build_field "$name" 2)" || return 1
  gen="$(lab_build_field "$name" 3)" || return 1
  ga_hive_record "$key" 'BuildDate' sz "$built"
  ga_hive_record "$key" 'KitCommit' sz "$(lab_kit_commit)"
  ga_hive_record "$key" 'KitZip' sz "$(basename "${LAB_ZIP_PATH:-unknown}")"
  ga_hive_record "$key" 'Role' sz "$role"
  ga_hive_record "$key" 'LabPrefix' sz "${LAB_PREFIX:-}"
  ga_hive_record "$key" 'VMName' sz "$name"
  ga_hive_record "$key" 'Hypervisor' sz "${HYPERVISOR:-}"
  ga_hive_record "$key" 'SmbiosUuid' sz "$ID_UUID"
  ga_hive_record "$key" 'Mac1' sz "$ID_MAC1"
  ga_hive_record "$key" 'Mac2' sz "$ID_MAC2"
  ga_hive_record "$key" 'DomainGeneration' sz "$gen"
}

# SYSTEM hive records every built VM gets: Remote Desktop on, with the default
# Network Level Authentication, and on domain members a machine account
# password that never rotates, so a member restored from a snapshot or left
# off for weeks still trusts the domain.
lab_system_records() {
  local name="$1"
  ga_hive_record 'CurrentControlSet\Control\Terminal Server' 'fDenyTSConnections' dword '0'
  if [[ "$name" != "${LAB_DC:?}" ]]; then
    ga_hive_record 'CurrentControlSet\Services\Netlogon\Parameters' 'DisablePasswordChange' dword '1'
  fi
}

# Write the build settings for VM $1 into its mounted Windows directory $2,
# when its build is pending. Nothing to do otherwise.
lab_build_settings_mounted() {
  local name="$1" win="$2" role software system
  lab_build_pending "$name" || return 0
  software="$(find "$win" -maxdepth 4 -type f -ipath '*/system32/config/SOFTWARE' -print -quit)"
  system="$(find "$win" -maxdepth 4 -type f -ipath '*/system32/config/SYSTEM' -print -quit)"
  if [[ -z "$software" || -z "$system" ]]; then
    warn "SOFTWARE or SYSTEM hive not found on ${name}"
    return 1
  fi
  role="$(lab_vm_role "$name")"
  ga_hive_tool
  lab_tattoo_records "$name" "$role" | dotnet "$GA_HIVE_TOOL" "$software" || return 1
  lab_system_records "$name" | dotnet "$GA_HIVE_TOOL" "$system" || return 1
  rm -f -- "$(lab_build_pending_file "$name")"
  log "Build info, Remote Desktop and machine password setting written into ${name}"
}
