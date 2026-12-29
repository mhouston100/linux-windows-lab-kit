#!/usr/bin/env bash
# Which lab VMs exist on paper. Servers are the active rows of
# config/topology.tsv and are always built. Clients are config/clients.tsv and
# are built only when LAB_CLIENTS names them.
#
# LAB_REBUILD (one run only, comma-separated names) deletes those VMs and
# builds them again. The domain controller is never rebuilt on its own:
# LAB_REBUILD_ALL=1 rebuilds every lab VM, and is the only way to replace a
# missing domain controller while other lab VMs still exist.

# Server names, one per line, in topology order.
lab_server_names() {
  local name
  [[ -f "${ROOT_DIR}/config/topology.tsv" ]] || return 0
  while IFS=$'\t' read -r name _ || [[ -n "${name:-}" ]]; do
    [[ -z "${name:-}" || "$name" =~ ^# || "$name" == "name" ]] && continue
    printf '%s\n' "$name"
  done <"${ROOT_DIR}/config/topology.tsv"
}

lab_is_server() {
  local want="$1" name
  while IFS= read -r name; do
    [[ "$name" == "$want" ]] && return 0
  done < <(lab_server_names)
  return 1
}

# A VM the lab can run without: anything that is not a topology server.
lab_vm_optional() {
  ! lab_is_server "$1"
}

# The role column of a topology server, or "Lab client".
lab_vm_role() {
  local want="$1" name role
  if [[ -f "${ROOT_DIR}/config/topology.tsv" ]]; then
    while IFS=$'\t' read -r name role _ || [[ -n "${name:-}" ]]; do
      [[ "$name" == "$want" ]] && { printf '%s\n' "$role"; return 0; }
    done <"${ROOT_DIR}/config/topology.tsv"
  fi
  printf 'Lab client\n'
}

lab_clients_file() {
  printf '%s\n' "${ROOT_DIR}/config/clients.tsv"
}

# Client names, one per line, in file order.
lab_client_names() {
  local name
  [[ -f "$(lab_clients_file)" ]] || return 0
  while IFS=$'\t' read -r name _ || [[ -n "${name:-}" ]]; do
    [[ -z "${name:-}" || "$name" =~ ^# || "$name" == "name" ]] && continue
    printf '%s\n' "$name"
  done <"$(lab_clients_file)"
}

# The clients.tsv row for $1: name kind label memory_mb cpus.
lab_client_row() {
  local want="$1" line
  [[ -f "$(lab_clients_file)" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "${line%%$'\t'*}" == "$want" ]] && { printf '%s\n' "$line"; return 0; }
  done <"$(lab_clients_file)"
  return 1
}

lab_is_client() {
  lab_client_row "$1" >/dev/null
}

# Every lab VM: servers first, then clients.
lab_all_vm_names() {
  lab_server_names
  lab_client_names
}

lab_is_lab_vm() {
  lab_is_server "$1" || lab_is_client "$1"
}

# Split a comma list into lines, without blanks or spaces.
lab_split_list() {
  local value="${1//[[:space:]]/}" item
  local -a parts=()
  IFS=, read -ra parts <<<"$value"
  for item in "${parts[@]}"; do
    [[ -n "$item" ]] && printf '%s\n' "$item"
  done
  return 0
}

# Clients the operator wants built (LAB_CLIENTS), checked against clients.tsv.
lab_wanted_clients() {
  local name
  while IFS= read -r name; do
    lab_is_client "$name" || die "LAB_CLIENTS names ${name}, which is not in config/clients.tsv"
    printf '%s\n' "$name"
  done < <(lab_split_list "${LAB_CLIENTS:-}")
}

lab_client_wanted() {
  local want="$1" name
  while IFS= read -r name; do
    [[ "$name" == "$want" ]] && return 0
  done < <(lab_wanted_clients)
  return 1
}

# Names in LAB_REBUILD, checked: lab VMs only, and never the domain controller
# on its own.
lab_rebuild_names() {
  local name
  while IFS= read -r name; do
    lab_is_lab_vm "$name" || die "LAB_REBUILD names ${name}, which is not a lab VM"
    [[ "$name" == "${LAB_PREFIX:?}-"* ]] || die "LAB_REBUILD names ${name}, which does not start with ${LAB_PREFIX}-"
    if [[ "$name" == "${LAB_DC:?}" && "${LAB_REBUILD_ALL:-0}" != 1 ]]; then
      die "${LAB_DC} is only rebuilt together with the whole lab (Rebuild all, or --rebuild-all)."
    fi
    printf '%s\n' "$name"
  done < <(lab_split_list "${LAB_REBUILD:-}")
}

lab_rebuild_wanted() {
  local want="$1" name
  [[ "${LAB_REBUILD_ALL:-0}" == 1 ]] && return 0
  while IFS= read -r name; do
    [[ "$name" == "$want" ]] && return 0
  done < <(lab_rebuild_names)
  return 1
}

# The converted disk VM $1 is built from, on this backend.
lab_converted_disk() {
  local name="$1" disk="" n _r _m _c d
  if lab_is_client "$name"; then
    disk="WindowsParent.vhdx"
  else
    while IFS=$'\t' read -r n _r _m _c d _ || [[ -n "${n:-}" ]]; do
      [[ "$n" == "$name" ]] && { disk="$d"; break; }
    done <"${ROOT_DIR}/config/topology.tsv"
  fi
  [[ -n "$disk" ]] || return 1
  if [[ "${HYPERVISOR:-virtualbox}" == "virtualbox" ]]; then
    printf '%s/%s.vdi\n' "${CONVERT_DIR:?}" "${disk%.*}"
  else
    printf '%s/%s.qcow2\n' "${CONVERT_DIR:?}" "${disk%.*}"
  fi
}

# Before VMs are created: refuse to build a missing domain controller next to
# lab VMs that still exist (they belong to the old domain) unless the whole lab
# is being rebuilt, then delete every VM in scope $1 that is to be rebuilt.
# Scope servers (stage 3) covers the topology servers, plus every client when
# the whole lab is rebuilt; scope clients (the client stage) covers clients.
# The hypervisor module must be loaded. Missing VMs are left for the create step.
lab_rebuild_apply() {
  local scope="${1:-servers}" name others=() doomed=()
  # Check the lists here, in this shell, so a bad name stops the run.
  lab_rebuild_names >/dev/null
  lab_wanted_clients >/dev/null
  if ! hv_vm_exists "${LAB_DC:?}"; then
    while IFS= read -r name; do
      [[ "$name" == "$LAB_DC" ]] && continue
      hv_vm_exists "$name" && others+=("$name")
    done < <(lab_all_vm_names)
    if [[ "${#others[@]}" -gt 0 && "${LAB_REBUILD_ALL:-0}" != 1 ]]; then
      die "${LAB_DC} is missing but ${others[*]} still exist. They belong to the old domain. Rebuild the whole lab (Rebuild all in the menu, or lab.sh --rebuild-all), or restore ${LAB_DC}."
    fi
  fi
  while IFS= read -r name; do
    hv_vm_exists "$name" || continue
    if lab_is_client "$name"; then
      if [[ "$scope" == servers && "${LAB_REBUILD_ALL:-0}" != 1 ]]; then continue; fi
    elif [[ "$scope" != servers ]]; then
      continue
    fi
    lab_rebuild_wanted "$name" && doomed+=("$name")
  done < <(lab_all_vm_names)
  [[ "${#doomed[@]}" -gt 0 ]] || return 0
  log "Rebuilding: ${doomed[*]}"
  for name in "${doomed[@]}"; do
    hv_delete_vm "$name"
    if declare -F hv_delete_vm_disk >/dev/null; then
      hv_delete_vm_disk "$name"
    fi
  done
}

# True unless LAB_SNAPSHOTS turns the labkit-clean snapshots off.
lab_snapshots_on() {
  local v="${LAB_SNAPSHOTS:-on}"
  [[ ! "${v,,}" =~ ^(off|0|no|false)$ ]]
}

# The servers are complete when every server exists, was checked after its
# build (stage 4), and has its labkit-clean snapshot (stage 5; not needed
# with LAB_SNAPSHOTS=off). The client track starts only then. Prints one line
# per server that is not, and returns 1. Needs hv_load.
lab_servers_complete() {
  local name verified snap bad=0
  while IFS= read -r name; do
    if ! hv_vm_exists "$name"; then
      printf '%s is not built\n' "$name"
      bad=1
      continue
    fi
    verified="$(lab_build_field "$name" 4 2>/dev/null || true)"
    if [[ -z "$verified" || "$verified" == "-" ]]; then
      printf '%s was not checked after its build (stage 4)\n' "$name"
      bad=1
      continue
    fi
    lab_snapshots_on || continue
    snap="$(lab_build_field "$name" 5 2>/dev/null || true)"
    if [[ -z "$snap" || "$snap" == "-" ]] && ! hv_snapshot_has "$name" labkit-clean; then
      printf '%s has no labkit-clean snapshot (stage 5)\n' "$name"
      bad=1
    fi
  done < <(lab_server_names)
  return "$bad"
}
