#!/usr/bin/env bash
# Which lab VMs exist on paper. Servers are the active rows of
# config/topology.tsv and are always built. Clients are config/clients.tsv and
# are built only when LAB_CLIENTS names them.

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
