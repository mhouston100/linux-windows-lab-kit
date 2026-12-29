#!/usr/bin/env bash
# Print one tab-separated line per lab VM, for the menu's VM grid and for
# lab.sh's rebuild checks:
#   name  kind  label  state  built_at  disk  wanted
# kind is server or client. state is running, poweroff, paused, missing, or
# what the hypervisor said. built_at is the kit's build record ("-" when the
# kit has none). disk is yes when the converted disk the VM is built from is
# on this machine. wanted is yes for servers and for clients in LAB_CLIENTS.
set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"
# shellcheck source=lib/hypervisor.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/hypervisor.sh"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-prompt|--prompt) ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
  shift
done

load_config 0 >/dev/null
hv_load >/dev/null
lab_wanted_clients >/dev/null

state_word() {
  local name="$1" state
  if ! hv_vm_exists "$name"; then
    printf 'missing\n'
    return 0
  fi
  state="$(hv_vm_state "$name")"
  case "$state" in
    running|poweroff|paused|missing) printf '%s\n' "$state" ;;
    aborted|saved|stopped|shutoff) printf 'poweroff\n' ;;
    "") printf 'unknown\n' ;;
    *) printf '%s\n' "$state" ;;
  esac
}

emit() {
  local name="$1" kind="$2" label="$3" wanted="$4" state built disk_file disk=no
  state="$(state_word "$name")"
  built="$(lab_build_field "$name" 2 2>/dev/null || true)"
  if disk_file="$(lab_converted_disk "$name")" && [[ -f "$disk_file" ]]; then
    disk=yes
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$kind" "$label" "$state" "${built:--}" "$disk" "$wanted"
}

while IFS= read -r name; do
  emit "$name" server "$name" yes
done < <(lab_server_names)

while IFS=$'\t' read -r name kind label _ || [[ -n "${name:-}" ]]; do
  [[ -z "${name:-}" || "$name" =~ ^# ]] && continue
  wanted=no
  lab_client_wanted "$name" && wanted=yes
  emit "$name" client "${label:-$name}" "$wanted"
done <"$(lab_clients_file)"
