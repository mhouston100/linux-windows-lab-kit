#!/usr/bin/env bash
# Stage 7 work: build the client VMs. The servers must be complete (stage 5).
#
#   1. Checks, before anything is changed: start the servers and wait for the
#      domain controller's directory, DNS and DHCP (the gateway's NAT is
#      checked too), check the host has memory for the new clients, and run
#      the backend's client checks (hv_client_preflight: tools, firmware).
#   2. Delete the clients this run rebuilds (LAB_REBUILD, LAB_REBUILD_ALL), and
#      remove what any old client of the same name left behind: its computer
#      account and DNS records on the DC, its device record in Configuration
#      Manager.
#   3. Create each client from WindowsParent (the backend's create-clients.sh).
#   4. Start them, wait for the guest tools, and check name, domain or
#      workgroup, and Remote Desktop. A checked client gets VerifiedDate.
#
# A client that is not checked by the end is removed again (VM, disk, pending
# build), so the next run builds it from scratch. Its first-boot log is saved
# to TMP_DIR/failed-clients first when the guest still answers.
#
# Clients built: every client in LAB_CLIENTS that does not exist, plus every
# existing client named for a rebuild.

set -euo pipefail
# shellcheck source=lib/config.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/config.sh"
# shellcheck source=lib/hypervisor.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/hypervisor.sh"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-prompt|--prompt) ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
  shift
done

load_config 0
hv_load
lab_rebuild_names >/dev/null
lab_wanted_clients >/dev/null

mapfile -t TARGETS < <(lab_client_targets)

if [[ "${#TARGETS[@]}" -eq 0 ]]; then
  log "No clients to build. Tick them in the menu's VM grid, or set LAB_CLIENTS."
  exit 0
fi
log "Clients to build: ${TARGETS[*]}"
lab_require_servers_complete

# 1. Checks. Nothing is changed until they pass.
log "Starting the servers and waiting for their guest tools"
"${SCRIPTS_DIR}/lab-ctl.sh" start --no-wait --servers

DOMAIN_FQDN=""
for attempt in $(seq 1 20); do
  set +e
  out="$(lab_dc_ready_ps | lab_guest_ps "$LAB_DC" 120 2>&1)"
  rc=$?
  set -e
  if [[ "$rc" -eq 0 && "$out" == *READY* ]]; then
    DOMAIN_FQDN="$(sed -n 's/^DOMAIN=\(.*\)$/\1/p' <<<"$out" | tr -d '\r' | head -n 1)"
    break
  fi
  log "${LAB_DC} not ready yet (${attempt}/20): $(grep -E 'NOT READY|ERROR' <<<"$out" | tail -n 1)"
  sleep 30
done
[[ -n "$DOMAIN_FQDN" ]] || die "${LAB_DC} did not report its directory, DNS and DHCP as ready. Clients were not built."
log "${LAB_DC} is ready: domain ${DOMAIN_FQDN}"

GW="${LAB_PREFIX}-GW1"
if lab_is_server "$GW" && [[ "$(hv_vm_state "$GW")" == running ]]; then
  set +e
  out="$(printf '%s\n' "\$s = (Get-Service -Name RemoteAccess).Status; if (\$s -eq 'Running') { 'NAT: ok' } else { 'NAT: RemoteAccess is ' + \$s; exit 1 }" \
    | lab_guest_ps "$GW" 120 2>&1)"
  rc=$?
  set -e
  if [[ "$rc" -eq 0 ]]; then
    log "${GW}: NAT is running"
  else
    warn "${GW}: $(tail -n 1 <<<"$out"). Clients will have no internet until it runs."
  fi
fi

# 2. Memory for the clients that are new to the host (a rebuilt client frees its own).
need=0
for name in "${TARGETS[@]}"; do
  hv_vm_exists "$name" && [[ "$(hv_vm_state "$name")" == running ]] && continue
  need=$((need + $(lab_client_memory_mb "$name")))
done
lab_check_memory "$need"

if declare -F hv_client_preflight >/dev/null; then
  hv_client_preflight || die "The ${HYPERVISOR} checks for clients failed. Nothing was changed."
fi
log "Checks passed"

# From here on, a client that does not finish is removed again.
VERIFIED=()
remove_unfinished() {
  local rc=$? name done_one
  [[ "$rc" -ne 0 ]] || return 0
  set +e
  for name in "${TARGETS[@]}"; do
    done_one=0
    for v in ${VERIFIED[@]+"${VERIFIED[@]}"}; do [[ "$v" == "$name" ]] && done_one=1; done
    [[ "$done_one" -eq 1 ]] && continue
    warn "Removing ${name}: it did not finish"
    if hv_vm_exists "$name" && [[ "$(hv_vm_state "$name")" == running ]]; then
      mkdir -p "${TMP_DIR}/failed-clients"
      if printf '%s\n' 'Get-Content -Raw -LiteralPath C:\Windows\Temp\lab-kit\first-boot.log' \
          | lab_guest_ps "$name" 60 >"${TMP_DIR}/failed-clients/${name}-first-boot.log" 2>/dev/null; then
        log "Saved ${name}'s first-boot log: ${TMP_DIR}/failed-clients/${name}-first-boot.log"
      fi
    fi
    if hv_vm_exists "$name"; then
      hv_delete_vm "$name"
    fi
    declare -F hv_delete_vm_disk >/dev/null && hv_delete_vm_disk "$name"
    rm -f -- "$(lab_build_pending_file "$name")"
  done
  exit "$rc"
}
trap remove_unfinished EXIT

# 2. Out with the old.
lab_rebuild_apply clients
CM="${LAB_PREFIX}-CM1"
for name in "${TARGETS[@]}"; do
  computer="$(lab_client_computer_name "$name")"
  set +e
  out="$(lab_client_forget_ps "$computer" | lab_guest_ps "$LAB_DC" 180 2>&1)"
  rc=$?
  set -e
  { grep '^FORGET:' <<<"$out" || true; } | while IFS= read -r line; do log "${LAB_DC}: ${line#FORGET: }"; done
  [[ "$rc" -eq 0 ]] || die "Could not remove the old records of ${computer} on ${LAB_DC}: $(tail -n 1 <<<"$out")"
  if lab_is_server "$CM" && [[ "$(hv_vm_state "$CM")" == running ]]; then
    set +e
    out="$(lab_client_forget_cm_ps "$computer" | lab_guest_ps "$CM" 180 2>&1)"
    set -e
    { grep '^FORGET:' <<<"$out" || true; } | while IFS= read -r line; do log "${CM}: ${line#FORGET: }"; done
  fi
done

# 3. Build.
export LAB_CLIENT_DOMAIN_FQDN="$DOMAIN_FQDN"
"${HV_DIR}/create-clients.sh" --no-prompt "${TARGETS[@]}"

# 4. First boot: setup, join or time source, guest tools. Then check.
log "Starting the new clients. Their first boot runs Windows setup, the domain join and the guest tools; this takes a while."
"${SCRIPTS_DIR}/lab-ctl.sh" start --no-wait --vm "$(IFS=,; printf '%s' "${TARGETS[*]}")"

failed=()
for name in "${TARGETS[@]}"; do
  ok=0
  for attempt in $(seq 1 20); do
    set +e
    out="$(lab_client_verify_ps "$name" | lab_guest_ps "$name" 120 2>&1)"
    rc=$?
    set -e
    if [[ "$rc" -eq 0 && "$out" == *"CLIENT: ok"* ]]; then
      log "${name}: $(grep 'CLIENT:' <<<"$out" | tail -n 1 | sed 's/^CLIENT: //')"
      lab_build_verified "$name"
      VERIFIED+=("$name")
      hv_set_description "$name" "$(lab_vm_description "$name" "$(lab_vm_role "$name")")"
      ok=1
      break
    fi
    log "${name} not finished yet (${attempt}/20): $(grep -E 'CLIENT:|ERROR' <<<"$out" | tail -n 1)"
    sleep 30
  done
  [[ "$ok" -eq 1 ]] || failed+=("$name")
done
[[ "${#failed[@]}" -eq 0 ]] || die "Clients not finished: ${failed[*]}. Their first-boot log is C:\\Windows\\Temp\\lab-kit\\first-boot.log."

log "Clients built: ${TARGETS[*]}"
