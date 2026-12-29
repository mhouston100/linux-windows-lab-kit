#!/usr/bin/env bash
# Run PowerShell in a running lab guest through lab-ctl.sh exec-ps, on any
# backend, and the checks built on it.

# A PowerShell single-quoted string literal for $1.
lab_ps_quote() {
  local s="${1//\'/\'\'}"
  printf "'%s'" "$s"
}

# Run the PowerShell on stdin in VM $1 with timeout $2 (seconds). Prints the
# script's output; returns its exit code.
lab_guest_ps() {
  local name="$1" timeout="${2:-600}"
  "${SCRIPTS_DIR:?}/lab-ctl.sh" exec-ps --vm "$name" --timeout "$timeout"
}

# PowerShell that checks this member's secure channel to the domain, and
# repairs it with the lab account when it is broken. A server rebuilt from the
# kit disk carries the machine password from when the kit was made; the
# domain may have a newer one. Retries while the DC is still coming up.
lab_trust_ps() {
  local user pass
  user="$(lab_ps_quote "${LAB_DOMAIN:?}\\${LAB_ADMIN_USER:?}")"
  pass="$(lab_ps_quote "${LAB_ADMIN_PASSWORD:?}")"
  cat <<PS
\$ErrorActionPreference = 'Stop'
\$cs = Get-CimInstance -ClassName Win32_ComputerSystem
if (-not \$cs.PartOfDomain) { 'TRUST: not joined to a domain'; exit 0 }
\$last = ''
for (\$i = 1; \$i -le 6; \$i++) {
  try {
    if (Test-ComputerSecureChannel) { 'TRUST: ok'; exit 0 }
    \$cred = New-Object System.Management.Automation.PSCredential(${user}, (ConvertTo-SecureString ${pass} -AsPlainText -Force))
    if (Test-ComputerSecureChannel -Repair -Credential \$cred) { 'TRUST: repaired'; exit 0 }
    \$last = 'repair did not succeed'
  } catch {
    \$last = \$_.Exception.Message
  }
  Start-Sleep -Seconds 20
}
'TRUST: broken: ' + \$last
exit 1
PS
}

# Check (and if needed repair) the domain trust of member $1. Logs the result.
lab_check_trust() {
  local name="$1" out rc
  set +e
  out="$(lab_trust_ps | lab_guest_ps "$name" 300 2>&1)"
  rc=$?
  set -e
  out="$(printf '%s\n' "$out" | grep -E '^(TRUST:|ERROR:|WARNING:)' | tail -n 3)"
  log "${name}: ${out:-no answer}"
  return "$rc"
}

# Record that VM $1 was checked after its build: VerifiedDate in the guest's
# HKLM\SOFTWARE\LabKit and in the kit's build record. Only for a VM whose
# build record has no check yet.
lab_mark_verified() {
  local name="$1" verified out
  verified="$(lab_build_field "$name" 4 2>/dev/null || true)"
  [[ -n "$verified" && "$verified" == "-" ]] || return 0
  set +e
  out="$(printf '%s\n' "New-Item -Path 'HKLM:\\SOFTWARE\\LabKit' -Force | Out-Null; Set-ItemProperty -Path 'HKLM:\\SOFTWARE\\LabKit' -Name VerifiedDate -Value (Get-Date -Format o); 'VERIFIED'" \
    | lab_guest_ps "$name" 120 2>&1)"
  set -e
  if [[ "$out" == *VERIFIED* ]]; then
    lab_build_verified "$name"
    log "${name}: build checked"
  else
    warn "${name}: VerifiedDate was not written: $(tail -n 1 <<<"$out")"
  fi
}
