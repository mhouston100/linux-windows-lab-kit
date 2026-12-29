#!/usr/bin/env bash
# Windows 11 client VMs: what goes onto a client's own disk before its first
# boot, and the checks the client stage runs through lab-ctl.sh exec-ps.
#
# A client disk is a child (or copy) of the generalized WindowsParent image.
# Only the child is written; the parent stays as the kit made it.

# Computer name for client $1: the part after the prefix (HYD-CLIENT1 → CLIENT1),
# like the servers' DC1, GW1, CM1.
lab_client_computer_name() {
  printf '%s\n' "${1#"${LAB_PREFIX:?}"-}"
}

# domain or workgroup.
lab_client_kind() {
  local row
  row="$(lab_client_row "$1")" || return 1
  awk -F'\t' '{print $2}' <<<"$row"
}

lab_client_memory_mb() {
  local row
  row="$(lab_client_row "$1")" || return 1
  awk -F'\t' '{print ($4 == "" ? 4096 : $4)}' <<<"$row"
}

lab_client_cpus() {
  local row
  row="$(lab_client_row "$1")" || return 1
  awk -F'\t' '{print ($5 == "" ? 2 : $5)}' <<<"$row"
}

lab_xml_escape() {
  local s="$1"
  # Quoted replacements: bash 5.2 reads a bare & in one as the matched text.
  s="${s//&/"&amp;"}"
  s="${s//</"&lt;"}"
  s="${s//>/"&gt;"}"
  s="${s//\"/"&quot;"}"
  s="${s//\'/"&apos;"}"
  printf '%s' "$s"
}

# The answer file for client $1, on stdout.
lab_client_unattend() {
  local name="$1" content computer password zone domain
  computer="$(lab_xml_escape "$(lab_client_computer_name "$name")")"
  password="$(lab_xml_escape "${LAB_ADMIN_PASSWORD:?}")"
  zone="$(lab_xml_escape "${LAB_WINDOWS_TIMEZONE:?}")"
  domain="$(lab_xml_escape "${LAB_DOMAIN:?}")"
  content="$(<"${ROOT_DIR}/templates/unattend/client-oobe.xml.tmpl")"
  # Quoted replacements: bash 5.2 reads a bare & in one as the matched text.
  content="${content//\{\{COMPUTER_NAME\}\}/"$computer"}"
  content="${content//\{\{LAB_ADMIN_PASSWORD\}\}/"$password"}"
  content="${content//\{\{TIMEZONE\}\}/"$zone"}"
  content="${content//\{\{LAB_DOMAIN\}\}/"$domain"}"
  printf '%s\n' "$content"
}

# client.txt for first-boot.ps1: what kind of client this is and, for a
# domain client, where and as whom to join. first-boot.ps1 removes the
# password line once the join is done.
lab_client_settings() {
  local name="$1" kind
  kind="$(lab_client_kind "$name")"
  printf 'kind=%s\r\n' "$kind"
  printf 'dc=%s\r\n' "${LAB_CLIENT_DC_IP:-10.0.0.2}"
  if [[ "$kind" == domain ]]; then
    printf 'domain=%s\r\n' "${LAB_CLIENT_DOMAIN_FQDN:?The domain name was not read from the domain controller}"
    printf 'netbios=%s\r\n' "${LAB_DOMAIN:?}"
    printf 'user=%s\r\n' "${LAB_ADMIN_USER:?}"
    printf 'password=%s\r\n' "${LAB_ADMIN_PASSWORD:?}"
  fi
}

# Write the client's answer file and settings into its mounted Windows
# directory $2. The answer file also keeps BitLocker device encryption off
# (specialize pass), so the kit can still service the disk offline. Only while
# the client's build is pending: a client disk that has booted is never changed.
lab_client_plant_mounted() {
  local name="$1" win="$2"
  lab_is_client "$name" || return 0
  lab_build_pending "$name" || return 0
  mkdir -p "${win}/Panther" "${win}/Temp/lab-kit" || return 1
  lab_client_unattend "$name" >"${win}/Panther/unattend.xml" || return 1
  lab_client_settings "$name" >"${win}/Temp/lab-kit/client.txt" || return 1
  log "Answer file and client settings written into ${name} ($(lab_client_kind "$name") client $(lab_client_computer_name "$name"))"
}

# --- Host memory ---------------------------------------------------------------

# Check that $1 MB more of guest memory fits on the hypervisor host.
# hv_host_memory prints "available_mb total_mb". Fails when it does not fit;
# warns when less than max(4 GB, 10% of the host) would be left.
lab_check_memory() {
  local need="$1" avail total left margin
  if ! declare -F hv_host_memory >/dev/null; then
    warn "This hypervisor module cannot report host memory; not checked"
    return 0
  fi
  read -r avail total < <(hv_host_memory) || true
  if [[ ! "${avail:-}" =~ ^[0-9]+$ || ! "${total:-}" =~ ^[0-9]+$ ]]; then
    warn "Host memory could not be read; not checked"
    return 0
  fi
  left=$((avail - need))
  margin=$((total / 10))
  [[ "$margin" -lt 4096 ]] && margin=4096
  log "Host memory: ${avail} MB available of ${total} MB; the new VMs need ${need} MB"
  if [[ "$left" -lt 0 ]]; then
    die "Not enough memory on the hypervisor host: the new VMs need ${need} MB and ${avail} MB is available. Build fewer clients or free memory."
  fi
  if [[ "$left" -lt "$margin" ]]; then
    warn "Only ${left} MB would be left on the host after the new VMs start (under ${margin} MB). The lab may swap or a VM may fail to start."
  fi
}

# Linux hosts: MemAvailable and MemTotal in MB.
lab_local_memory() {
  awk '/^MemAvailable:/ {a=int($2/1024)} /^MemTotal:/ {t=int($2/1024)} END {print a, t}' /proc/meminfo
}

# --- Checks through the guest ----------------------------------------------------

# PowerShell for the domain controller: are the services clients need up?
# Prints DOMAIN=<dns name> and READY on success.
lab_dc_ready_ps() {
  cat <<'PS'
$ErrorActionPreference = 'Stop'
$need = 'NTDS', 'DNS', 'Netlogon', 'Kdc', 'DHCPServer'
$down = @(Get-Service -Name $need -ErrorAction SilentlyContinue | Where-Object Status -ne 'Running' | ForEach-Object Name)
if ($down.Count) { 'NOT READY: ' + ($down -join ','); exit 1 }
$domain = (Get-ADDomain).DNSRoot
if (-not (Resolve-DnsName -Name $domain -Server 127.0.0.1 -ErrorAction SilentlyContinue)) { "NOT READY: $domain does not resolve"; exit 1 }
if (-not @(Get-DhcpServerv4Scope | Where-Object State -eq 'Active').Count) { 'NOT READY: no active DHCP scope'; exit 1 }
"DOMAIN=$domain"
'READY'
PS
}

# PowerShell for the domain controller: remove what an old client of this name
# left behind (computer account, DNS records), so the new one joins cleanly.
lab_client_forget_ps() {
  local computer
  computer="$(lab_ps_quote "$1")"
  cat <<PS
\$ErrorActionPreference = 'Stop'
\$n = ${computer}
try {
  \$c = Get-ADComputer -Identity \$n
  Remove-ADObject -Identity \$c.DistinguishedName -Recursive -Confirm:\$false
  "FORGET: computer account \$n removed"
} catch [Microsoft.ActiveDirectory.Management.ADIdentityNotFoundException] {
  "FORGET: no computer account \$n"
}
\$zone = (Get-ADDomain).DNSRoot
\$records = @(Get-DnsServerResourceRecord -ZoneName \$zone -Name \$n -ErrorAction SilentlyContinue | Where-Object RecordType -in 'A', 'AAAA')
foreach (\$r in \$records) { Remove-DnsServerResourceRecord -ZoneName \$zone -InputObject \$r -Force }
"FORGET: \$(\$records.Count) DNS record(s) for \$n removed"
PS
}

# PowerShell for the Configuration Manager site server: remove a device record
# of this name, if the SMS provider answers. Best effort.
lab_client_forget_cm_ps() {
  local computer
  computer="$(lab_ps_quote "$1")"
  cat <<PS
\$n = ${computer}
try {
  \$loc = Get-CimInstance -Namespace root\\sms -ClassName SMS_ProviderLocation -ErrorAction Stop | Where-Object ProviderForLocalSite | Select-Object -First 1
  if (-not \$loc) { 'FORGET: no Configuration Manager provider'; exit 0 }
  \$ns = 'root\\sms\\site_' + \$loc.SiteCode
  \$devices = @(Get-CimInstance -Namespace \$ns -ClassName SMS_R_System -Filter "Name='\$n'" -ErrorAction Stop)
  foreach (\$d in \$devices) { Remove-CimInstance -InputObject \$d -ErrorAction Stop }
  "FORGET: \$(\$devices.Count) Configuration Manager device(s) \$n removed"
} catch {
  'FORGET: Configuration Manager not changed: ' + \$_.Exception.Message
}
exit 0
PS
}

# PowerShell for a built client: is it what was asked for? Writes VerifiedDate
# into HKLM\SOFTWARE\LabKit when it is.
lab_client_verify_ps() {
  local name="$1" kind computer
  kind="$(lab_client_kind "$name")"
  computer="$(lab_ps_quote "$(lab_client_computer_name "$name")")"
  cat <<PS
\$ErrorActionPreference = 'Stop'
\$cs = Get-CimInstance -ClassName Win32_ComputerSystem
\$problems = @()
if (\$cs.Name -ne ${computer}) { \$problems += "name is \$(\$cs.Name)" }
if ('${kind}' -eq 'domain' -and -not \$cs.PartOfDomain) { \$problems += 'not joined to the domain' }
if ('${kind}' -eq 'workgroup' -and \$cs.PartOfDomain) { \$problems += 'joined to a domain' }
\$rdp = (Get-ItemProperty 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\Terminal Server').fDenyTSConnections
if (\$rdp -ne 0) { \$problems += 'Remote Desktop is off' }
if (\$problems.Count) { 'CLIENT: ' + (\$problems -join '; '); exit 1 }
New-Item -Path 'HKLM:\\SOFTWARE\\LabKit' -Force | Out-Null
Set-ItemProperty -Path 'HKLM:\\SOFTWARE\\LabKit' -Name VerifiedDate -Value (Get-Date -Format o)
"CLIENT: ok \$(\$cs.Name) \$(if (\$cs.PartOfDomain) { \$cs.Domain } else { 'workgroup ' + \$cs.Workgroup })"
PS
}

# --- Client work ------------------------------------------------------------------

# The clients this run builds, one per line: every wanted client
# (LAB_CLIENTS) that does not exist, plus every existing client named for a
# rebuild. Needs hv_load; validate the lists first (lab_rebuild_names,
# lab_wanted_clients) so a bad name stops the caller.
lab_client_targets() {
  local name
  while IFS= read -r name; do
    if hv_vm_exists "$name"; then
      lab_rebuild_wanted "$name" && printf '%s\n' "$name"
    elif lab_client_wanted "$name" || lab_rebuild_wanted "$name"; then
      printf '%s\n' "$name"
    fi
  done < <(lab_client_names)
  return 0
}

# Stop the client track unless the servers are complete (stage 5).
lab_require_servers_complete() {
  local problems
  if ! problems="$(lab_servers_complete)"; then
    while IFS= read -r line; do warn "$line"; done <<<"$problems"
    die "The servers are not complete. Finish the server track (stages 1-5) before building clients."
  fi
}
