#!/usr/bin/env bash
# libvirt: ordered start / stop / status / health for lab VMs.

set -euo pipefail
HV_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/config.sh
source "${HV_DIR}/../../lib/config.sh"
# shellcheck source=load.sh
source "${HV_DIR}/load.sh"

CMD="${1:-}"
shift || true

DO_PROMPT=0
WAIT=1
BOOT_ORDER_FILE="${ROOT_DIR}/config/boot-order.tsv"
EXEC_VM=""
EXEC_TIMEOUT=600
SCOPE=""

usage() {
  cat <<'EOF'
Usage: lab-ctl.sh <command> [options]

Commands:
  start [--no-wait]   Start VMs in boot-order, then wait for the QEMU guest agent
  stop                Power off VMs in reverse boot-order
  status              Show state for each lab VM
  health              status plus disk and network checks
  list                List topology VMs and boot order
  restore-services    Turn the services disabled on the disk (hold-services.tsv)
  set-dns             Set the DC's DNS forwarders (LAB_DNS_FORWARDERS), its DHCP exclusions
                      (LAB_DHCP_EXCLUDE), and clear its DNS cache
  snapshot NAME       Shut NAME down and take its labkit-clean snapshot (lab-snapshot.sh)
  revert NAME         Put NAME back to its labkit-clean snapshot (not the domain controller)
  exec-ps --vm NAME [--timeout SECONDS]
                      Run the PowerShell on stdin in NAME, elevated. Prints its
                      output and exits with its exit code (default timeout 600s)

Options:
  --no-wait           Do not apply the settle time between starts
  --boot-order FILE   Override config/boot-order.tsv
  --servers, --clients  start, stop and status act on that track only
  --vm NAME[,NAME]    start, stop and status act on those VMs only
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-wait) WAIT=0 ;;
    --boot-order) BOOT_ORDER_FILE="${2:?}"; shift ;;
    --vm) EXEC_VM="${2:?}"; shift ;;
    --timeout) EXEC_TIMEOUT="${2:?}"; shift ;;
    -h|--help) usage; exit 0 ;;
    --servers) SCOPE=servers ;;
    --clients) SCOPE=clients ;;
    -*) die "Unknown option: $1" ;;
    *) EXEC_VM="$1" ;;
  esac
  shift
done

[[ -n "$CMD" ]] || { usage; exit 1; }

load_config "$DO_PROMPT"
: "${LIBVIRT_URI:=qemu:///system}"
[[ -f "$BOOT_ORDER_FILE" ]] || die "Boot order file missing: $BOOT_ORDER_FILE"

NAMES=()
ORDERS=()
WAITSECS=()

load_boot_order() {
  NAMES=(); ORDERS=(); WAITSECS=()
  local name order wait notes
  while IFS=$'\t' read -r name order wait notes || [[ -n "${name:-}" ]]; do
    [[ -z "${name:-}" || "$name" =~ ^# ]] && continue
    [[ "$name" == "name" ]] && continue
    # start, stop and status take one VM with --vm NAME (or a bare NAME).
    # --vm NAME[,NAME...]: those VMs only.
    if [[ -n "$EXEC_VM" && ",${EXEC_VM}," != *",${name},"* ]]; then
      continue
    fi
    # --servers / --clients: one track only.
    if [[ "$SCOPE" == servers ]] && ! lab_is_server "$name"; then
      continue
    fi
    if [[ "$SCOPE" == clients ]] && ! lab_is_client "$name"; then
      continue
    fi
    # A client that was never built is not part of this lab.
    if lab_vm_optional "$name" && [[ "$(hv_vm_state "$name")" == "missing" ]]; then
      continue
    fi
    NAMES+=("$name")
    ORDERS+=("$order")
    WAITSECS+=("${wait:-0}")
  done < <(awk -F'\t' '!/^#/ && NF && $1!="name" {print}' "$BOOT_ORDER_FILE" | sort -t$'\t' -k2,2n)
}

lv_agent_ready() {
  lv_virsh qemu-agent-command "$1" '{"execute":"guest-ping"}' >/dev/null 2>&1
}

# Run a program in guest $1 through the QEMU guest agent (guest-exec) and wait
# up to $2 seconds for it. $3 is the program, the rest its arguments. Prints
# what it wrote and returns its exit code.
lv_agent_exec() {
  local name="$1" max="$2" request reply pid state waited=0
  shift 2
  request="$(python3 -c 'import json, sys
print(json.dumps({"execute": "guest-exec", "arguments": {
    "path": sys.argv[1], "arg": sys.argv[2:], "capture-output": True}}))' "$@")"
  reply="$(lv_virsh qemu-agent-command "$name" "$request")" \
    || die "The guest agent on ${name} did not start $1"
  pid="$(printf '%s' "$reply" | python3 -c 'import json, sys; print(json.load(sys.stdin)["return"]["pid"])')" \
    || die "The guest agent on ${name} did not return a process id"
  while [[ "$waited" -lt "$max" ]]; do
    reply="$(lv_virsh qemu-agent-command "$name" "{\"execute\":\"guest-exec-status\",\"arguments\":{\"pid\":${pid}}}")" \
      || die "The guest agent on ${name} stopped answering while $1 ran"
    # First line: running, or the exit code. Then the program's output, which the agent sends base64-encoded.
    state="$(printf '%s' "$reply" | python3 -c 'import base64, json, sys
r = json.load(sys.stdin)["return"]
if not r.get("exited"):
    print("running")
else:
    print(r.get("exitcode", 0))
    for key in ("out-data", "err-data"):
        sys.stdout.write(base64.b64decode(r.get(key, "")).decode("utf-8", "replace"))')"
    if [[ "${state%%$'\n'*}" != running ]]; then
      [[ "$state" == *$'\n'* ]] && printf '%s' "${state#*$'\n'}"
      return "${state%%$'\n'*}"
    fi
    sleep 5
    waited=$((waited + 5))
  done
  die "$1 in ${name} did not finish within ${max}s"
}

lv_wait_agent() {
  local name="$1" max="${PVE_AGENT_WAIT:-1800}" need="${PVE_AGENT_STABLE:-120}"
  local elapsed=0 since=0 now state
  log "Waiting up to ${max}s for the QEMU guest agent on ${name}"
  while [[ "$elapsed" -lt "$max" ]]; do
    state="$(hv_vm_state "$name")"
    if [[ "$state" == "running" ]] && lv_agent_ready "$name"; then
      now="$(date +%s)"
      if [[ "$since" -eq 0 ]]; then
        since="$now"
        log "QEMU guest agent answered on ${name}"
        if [[ "$need" -gt 0 ]]; then
          log "Checking that it keeps answering for ${need}s. The installer restarts the guest once."
        fi
      fi
      if [[ $((now - since)) -ge "$need" ]]; then
        log "QEMU guest agent on ${name} is steady"
        return 0
      fi
    elif [[ "$since" -ne 0 ]]; then
      log "The QEMU guest agent on ${name} stopped answering. Waiting for it to come back."
      since=0
    fi
    if [[ "$state" == "poweroff" || "$state" == "missing" ]]; then
      die "${name} stayed powered off while the QEMU guest agent was awaited."
    fi
    if [[ "$since" -eq 0 ]] && (( elapsed > 0 && elapsed % 30 == 0 )); then
      log "Still waiting for the QEMU guest agent on ${name} (${elapsed}s)"
    fi
    sleep 10
    elapsed=$((elapsed + 10))
  done
  die "Timed out waiting for the QEMU guest agent on ${name}"
}

cmd_status() {
  load_boot_order
  local i
  printf '%-14s %-10s %s\n' "NAME" "STATE" "ORDER"
  for i in "${!NAMES[@]}"; do
    printf '%-14s %-10s %s\n' "${NAMES[$i]}" "$(hv_vm_state "${NAMES[$i]}")" "${ORDERS[$i]}"
  done
}

cmd_list() {
  cmd_status
}

cmd_health() {
  hv_verify_create
}

cmd_start() {
  load_boot_order
  local i name state
  for i in "${!NAMES[@]}"; do
    name="${NAMES[$i]}"
    state="$(hv_vm_state "$name")"
    lv_ensure_agent_channel "$name"
    if [[ "$state" != "running" ]]; then
      log "Starting ${name} (order=${ORDERS[$i]})"
      lv_allow_qemu_disk "${VM_ROOT}/${name}/${name}.qcow2"
      lv_virsh start "$name"
      lv_wait_agent "$name"
    elif lv_agent_ready "$name"; then
      # Running and answering: its first-boot restart is behind it.
      log "${name} is running and its guest agent answers"
    else
      log "${name} is already running"
      lv_wait_agent "$name"
    fi
    if [[ "$WAIT" -eq 1 && "${WAITSECS[$i]}" -gt 0 ]]; then
      log "Settle ${WAITSECS[$i]}s after ${name}"
      sleep "${WAITSECS[$i]}"
    fi
  done
  cmd_set_dns || warn "DNS forwarders were not set on ${LAB_DC}. Run lab-ctl.sh set-dns once it is up."
}

cmd_stop() {
  load_boot_order
  local i name state
  for ((i = ${#NAMES[@]} - 1; i >= 0; i--)); do
    name="${NAMES[$i]}"
    state="$(hv_vm_state "$name")"
    if [[ "$state" == "running" || "$state" == "paused" ]]; then
      log "Stopping ${name}"
      lv_virsh shutdown "$name" >/dev/null || true
      local n=0
      while [[ "$(hv_vm_state "$name")" != "poweroff" && "$n" -lt "${PVE_STOP_WAIT:-300}" ]]; do
        sleep 5
        n=$((n + 5))
      done
      if [[ "$(hv_vm_state "$name")" != "poweroff" ]]; then
        log "Hard stop ${name}"
        lv_virsh destroy "$name" >/dev/null
      fi
    fi
  done
}

# Runs restore-held-services.ps1 in each running guest through the guest agent.
# SQL Server and Configuration Manager can take many minutes to start.
cmd_restore_services() {
  load_boot_order
  local i name state out rc failed=0
  local max="${LIBVIRT_RESTORE_WAIT:-${PVE_RESTORE_WAIT:-1800}}"
  for i in "${!NAMES[@]}"; do
    name="${NAMES[$i]}"
    state="$(hv_vm_state "$name")"
    if [[ "$state" != "running" ]]; then
      log "$name is not running — skip"
      continue
    fi
    lv_agent_ready "$name" || die "The guest agent on ${name} is not answering"
    log "Restoring held services on ${name}"
    set +e
    out="$(lv_agent_exec "$name" "$max" powershell.exe -NoProfile -ExecutionPolicy Bypass \
      -File 'C:\Windows\Temp\pve-ga\restore-held-services.ps1')"
    rc=$?
    set -e
    [[ -n "$out" ]] && log "${name}: ${out//$'\n'/ }"
    if [[ "$rc" -ne 0 ]]; then
      warn "${name}: some services did not start (exit ${rc}). See C:\\Windows\\Temp\\pve-ga\\restore-services.log"
      failed=1
    fi
  done
  [[ "$failed" -eq 0 ]] || exit 1
}

# Set the DC's DNS forwarders through the guest agent and clear its cache.
# start runs it last, so names that failed while the gateway was down resolve.
cmd_set_dns() {
  local list out rc
  list="$(lab_dns_forwarders)" || return 1
  if [[ "$(hv_vm_state "$LAB_DC")" != "running" ]]; then
    warn "${LAB_DC} is not running"
    return 1
  fi
  if ! lv_agent_ready "$LAB_DC"; then
    warn "The guest agent on ${LAB_DC} is not answering"
    return 1
  fi
  log "Setting DNS forwarders on ${LAB_DC}: ${list}"
  set +e
  out="$(lv_agent_exec "$LAB_DC" 120 powershell.exe -NoProfile -Command "$(lab_dns_apply_ps "$list")")"
  rc=$?
  set -e
  [[ -n "$out" ]] && log "${LAB_DC}: ${out//$'\n'/ }"
  lab_dhcp_record_leases "$out"
  return "$rc"
}

cmd_exec_ps() {
  local script encoded
  [[ -n "$EXEC_VM" ]] || die "exec-ps needs --vm NAME"
  [[ "$(hv_vm_state "$EXEC_VM")" == running ]] || die "${EXEC_VM} is not running"
  lv_agent_ready "$EXEC_VM" || die "The guest agent on ${EXEC_VM} is not answering"
  script="$(cat)"
  encoded="$(printf '%s' "$script" | iconv -f UTF-8 -t UTF-16LE | base64 -w0)"
  # The guest agent runs as SYSTEM, so the script is already elevated.
  lv_agent_exec "$EXEC_VM" "$EXEC_TIMEOUT" powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "$encoded"
}

case "$CMD" in
  start) cmd_start ;;
  stop) cmd_stop ;;
  status) cmd_status ;;
  health) cmd_health ;;
  list) cmd_list ;;
  restore-services) cmd_restore_services ;;
  set-dns) cmd_set_dns || die "DNS forwarders were not set on ${LAB_DC}" ;;
  exec-ps) cmd_exec_ps ;;
  *) usage; exit 1 ;;
esac
