#!/usr/bin/env bash
# VirtualBox: ordered start / stop / status / health for lab VMs.

set -euo pipefail
HV_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/config.sh
source "${HV_DIR}/../../lib/config.sh"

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
  start [--no-wait]   Start VMs in boot-order. The settle time runs during the Guest Additions wait
  stop                Power off VMs in reverse boot-order
  status              Show VMState for each lab VM
  health              status + VirtualBox disk and network checks
  list                List topology VMs and boot order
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
require_cmd VBoxManage
# shellcheck source=guest-additions.sh
source "${HV_DIR}/guest-additions.sh"
[[ -f "$BOOT_ORDER_FILE" ]] || die "Boot order file missing: $BOOT_ORDER_FILE"

# Populate arrays NAME[] ORDER[] WAITSEC[] sorted by order ascending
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
    if lab_vm_optional "$name" && [[ "$(vm_state "$name")" == "missing" ]]; then
      continue
    fi
    NAMES+=("$name")
    ORDERS+=("$order")
    WAITSECS+=("${wait:-0}")
  done < <(awk -F'\t' '!/^#/ && NF && $1!="name" {print}' "$BOOT_ORDER_FILE" | sort -t$'\t' -k2,2n)
}

vm_state() {
  VBoxManage showvminfo "$1" --machinereadable 2>/dev/null \
    | awk -F= '/^VMState=/{gsub(/"/,"",$2); print $2}' || echo "missing"
}

cmd_status() {
  load_boot_order
  local i
  printf '%-14s %-10s %s\n' "NAME" "STATE" "ORDER"
  for i in "${!NAMES[@]}"; do
    printf '%-14s %-10s %s\n' "${NAMES[$i]}" "$(vm_state "${NAMES[$i]}")" "${ORDERS[$i]}"
  done
}

cmd_list() {
  cmd_status
}

cmd_start() {
  load_boot_order
  local i name state started now elapsed w remain
  ga_sudo_begin
  for i in "${!NAMES[@]}"; do
    name="${NAMES[$i]}"
    state="$(vm_state "$name")"
    if [[ "$state" == "running" || "$state" == "paused" || "$state" == "missing" ]]; then
      continue
    fi
    ga_prepare_vm "$name"
  done
  for i in "${!NAMES[@]}"; do
    name="${NAMES[$i]}"
    state="$(vm_state "$name")"
    if [[ "$state" == "missing" ]]; then
      warn "VM not registered: $name — skip"
      continue
    fi
    # The settle clock starts here, including the Guest Additions wait.
    started="$(date +%s)"
    if [[ "$state" != "running" ]]; then
      log "Starting $name (order=${ORDERS[$i]})"
      VBoxManage startvm "$name" --type headless
    else
      log "$name already running"
    fi
    ga_wait_vm "$name"
    if [[ "$WAIT" -eq 1 ]]; then
      w="${WAITSECS[$i]}"
      if [[ "$w" -gt 0 ]]; then
        now="$(date +%s)"
        elapsed=$((now - started))
        if [[ "$elapsed" -lt "$w" ]]; then
          remain=$((w - elapsed))
          log "Waiting ${remain}s more for $name to settle (${elapsed}s of ${w}s already elapsed)"
          sleep "$remain"
        else
          log "$name settle time already elapsed (${elapsed}s, ${w}s required)"
        fi
      fi
    fi
  done
  cmd_set_dns || warn "DNS forwarders were not set on ${LAB_DC}. Run lab-ctl.sh set-dns once it is up."
  cmd_status
}

cmd_stop() {
  load_boot_order
  local i name state
  # reverse
  for (( i=${#NAMES[@]}-1; i>=0; i-- )); do
    name="${NAMES[$i]}"
    state="$(vm_state "$name")"
    if [[ "$state" == "missing" ]]; then
      continue
    fi
    if [[ "$state" == "poweroff" || "$state" == "aborted" ]]; then
      log "$name already off ($state)"
      continue
    fi
    log "Powering off $name"
    VBoxManage controlvm "$name" acpipowerbutton 2>/dev/null || true
    local t=0
    while [[ $t -lt 45 ]]; do
      state="$(vm_state "$name")"
      [[ "$state" == "poweroff" || "$state" == "aborted" ]] && break
      sleep 1
      t=$((t+1))
    done
    state="$(vm_state "$name")"
    if [[ "$state" != "poweroff" && "$state" != "aborted" ]]; then
      warn "ACPI slow — hard poweroff $name"
      VBoxManage controlvm "$name" poweroff || true
    fi
  done
  marker_set "${MARKERS_DIR}/lab-stopped.done"
  cmd_status
}

cmd_health() {
  load_boot_order
  local failed=0 i name state
  log "Lab health"
  for i in "${!NAMES[@]}"; do
    name="${NAMES[$i]}"
    state="$(vm_state "$name")"
    if [[ "$state" == "missing" ]]; then
      printf '  [FAIL] %s not registered\n' "$name"
      failed=1
      continue
    fi
    printf '  [OK]   %s registered (state=%s)\n' "$name" "$state"
    # Disk attached?
    if VBoxManage showvminfo "$name" --machinereadable | rg -q 'SATA-0-0"=".*\.vdi"'; then
      printf '  [OK]   %s has SATA disk\n' "$name"
    else
      printf '  [FAIL] %s missing SATA disk\n' "$name"
      failed=1
    fi
    if VBoxManage showvminfo "$name" --machinereadable | rg -q 'nic1="intnet"'; then
      printf '  [OK]   %s on CorpNet (intnet)\n' "$name"
    else
      printf '  [FAIL] %s nic1 not intnet\n' "$name"
      failed=1
    fi
  done
  # Host free space under VM_ROOT
  local avail
  avail="$(bytes_available "$VM_ROOT")"
  printf '  [INFO] free on VM_ROOT filesystem: %s\n' "$(human_bytes "$avail")"
  if [[ "$failed" -ne 0 ]]; then
    die "Health check failed"
  fi
  log "Health check PASSED"
}

# Set the DC's DNS forwarders through Guest Additions (guestcontrol, as the
# kit account) and clear its cache. A guestcontrol process can get a filtered
# token under UAC, so the script relaunches itself elevated; the plant set
# ConsentPromptBehaviorAdmin 0, so that needs no prompt. It writes its output to
# a file because the elevated process has no console here.
cmd_set_dns() {
  local list inner encoded outer pwfile out rc
  list="$(lab_dns_forwarders)" || return 1
  if [[ "$(vm_state "$LAB_DC")" != "running" ]]; then
    warn "${LAB_DC} is not running"
    return 1
  fi
  inner="\$o = 'C:\\Windows\\Temp\\lab-set-dns.txt'; try { & { $(lab_dns_apply_ps "$list") } *> \$o } catch { 'FAILED: ' + \$_.Exception.Message | Out-File \$o }"
  encoded="$(printf '%s' "$inner" | iconv -f UTF-8 -t UTF-16LE | base64 -w0)"
  outer="\$o = 'C:\\Windows\\Temp\\lab-set-dns.txt'; Remove-Item \$o -ErrorAction SilentlyContinue; Start-Process powershell.exe -Verb RunAs -Wait -WindowStyle Hidden -ArgumentList '-NoProfile','-EncodedCommand','${encoded}'; \$r = Get-Content \$o -ErrorAction SilentlyContinue; \$r; if (-not (\$r -match '^DNS forwarders: ')) { exit 1 }"
  pwfile="$(mktemp "${TMPDIR:-/tmp}/lab-vbox-pw.XXXXXX")"
  chmod 600 "$pwfile"
  printf '%s' "$LAB_ADMIN_PASSWORD" >"$pwfile"
  log "Setting DNS forwarders on ${LAB_DC}: ${list}"
  set +e
  out="$(VBoxManage guestcontrol "$LAB_DC" run --exe 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' \
    --username "$LAB_ADMIN_USER" --domain "$LAB_DOMAIN" --passwordfile "$pwfile" \
    --wait-stdout --wait-stderr --timeout 180000 \
    -- -NoProfile -Command "$outer" 2>&1)"
  rc=$?
  set -e
  rm -f "$pwfile"
  [[ -n "$out" ]] && log "${LAB_DC}: ${out//$'\n'/ }"
  lab_dhcp_record_leases "$out"
  return "$rc"
}
cmd_exec_ps() {
  local script inner encoded outer pwfile out rc tag
  [[ -n "$EXEC_VM" ]] || die "exec-ps needs --vm NAME"
  [[ "$(vm_state "$EXEC_VM")" == running ]] || die "${EXEC_VM} is not running"
  script="$(cat)"
  tag="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
  # Guest control logs on as the lab account with a filtered token. The
  # script runs in a second PowerShell started with RunAs (UAC prompts are off
  # on lab guests), writes its output to a file, and the outer one returns it.
  inner="\$o = 'C:\\Windows\\Temp\\lab-exec-${tag}.txt'; & { ${script} } *> \$o; exit [int]\$LASTEXITCODE"
  encoded="$(printf '%s' "$inner" | iconv -f UTF-8 -t UTF-16LE | base64 -w0)"
  outer="\$o = 'C:\\Windows\\Temp\\lab-exec-${tag}.txt'; \$p = Start-Process powershell.exe -Verb RunAs -Wait -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-EncodedCommand','${encoded}'; Get-Content \$o -ErrorAction SilentlyContinue; Remove-Item \$o -ErrorAction SilentlyContinue; exit \$p.ExitCode"
  pwfile="$(mktemp "${TMPDIR:-/tmp}/lab-vbox-pw.XXXXXX")"
  chmod 600 "$pwfile"
  printf '%s' "$LAB_ADMIN_PASSWORD" >"$pwfile"
  # Clients log on as their local Administrator (a workgroup client has no
  # domain account); servers as the lab's domain account.
  local -a logon=(--username "$LAB_ADMIN_USER" --domain "$LAB_DOMAIN")
  if lab_is_client "$EXEC_VM"; then
    logon=(--username Administrator)
  fi
  set +e
  out="$(VBoxManage guestcontrol "$EXEC_VM" run --exe 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' \
    "${logon[@]}" --passwordfile "$pwfile" \
    --wait-stdout --wait-stderr --timeout "$((EXEC_TIMEOUT * 1000))" \
    -- -NoProfile -Command "$outer" 2>&1)"
  rc=$?
  set -e
  rm -f "$pwfile"
  [[ -n "$out" ]] && printf '%s\n' "$out"
  return "$rc"
}

case "$CMD" in
  start)  cmd_start ;;
  stop)   cmd_stop ;;
  status) cmd_status ;;
  health) cmd_health ;;
  list)   cmd_list ;;
  set-dns) cmd_set_dns || die "DNS forwarders were not set on ${LAB_DC}" ;;
  exec-ps) cmd_exec_ps ;;
  *) usage; die "Unknown command: $CMD" ;;
esac
