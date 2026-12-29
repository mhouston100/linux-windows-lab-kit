# Shared first-boot payload. Sourced by the VirtualBox and QEMU plants.
# Copies first-boot.ps1 plus guest-network.tsv onto the mounted Windows volume.

FB_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=dns.sh
source "${FB_LIB}/dns.sh"
FB_ROOT="${ROOT_DIR:-$(cd "${FB_LIB}/../.." && pwd)}"
FB_SCRIPT="${FB_ROOT}/scripts/guest/first-boot.ps1"
FB_NET="${FB_ROOT}/config/guest-network.tsv"
FB_RUNONCE='powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Windows\Temp\lab-kit\first-boot.ps1'

fb_stage_files() {
  local win="$1" forwarders exclude
  [[ -f "$FB_SCRIPT" ]] || return 1
  [[ -f "$FB_NET" ]] || return 1
  forwarders="$(lab_dns_forwarders)" || return 1
  mkdir -p "${win}/Temp/lab-kit" || return 1
  cp -a "$FB_SCRIPT" "${win}/Temp/lab-kit/first-boot.ps1" || return 1
  cp -a "$FB_NET" "${win}/Temp/lab-kit/guest-network.tsv" || return 1
  # first-boot.ps1 sets these on the DC. Every guest gets the file; only the DC reads it.
  printf '%s\r\n' "${forwarders//,/$'\r\n'}" >"${win}/Temp/lab-kit/dns-forwarders.txt" || return 1
  log "DNS forwarders planted: ${forwarders}"
  exclude="$(lab_dhcp_exclude)" || return 1
  printf '%s\r\n' "${exclude//,/$'\r\n'}" >"${win}/Temp/lab-kit/dhcp-exclude.txt" || return 1
}

# Re-arm RunOnce when the operator asked, when first-boot has never run, or
# when the planted script does not match the tree.
fb_needs_registry() {
  local win="$1"
  [[ "${FB_FORCE:-0}" == 1 ]] && return 0
  [[ -f "${win}/Temp/lab-kit/first-boot.ok" ]] || return 0
  cmp -s "$FB_SCRIPT" "${win}/Temp/lab-kit/first-boot.ps1" || return 0
  return 1
}

fb_runonce_record() {
  local name="${1:-LabFirstBoot}"
  ga_hive_record 'Microsoft\Windows\CurrentVersion\RunOnce' \
    "$name" sz \
    "$FB_RUNONCE"
}

# Time service role of guest $1: "source" for LAB_TIME_SOURCE, else "member".
fb_time_role() {
  if [[ "$1" == "${LAB_TIME_SOURCE:-}" ]]; then
    printf 'source\n'
  else
    printf 'member\n'
  fi
}

# Set the Windows time zone and the time service role in the SYSTEM hive of
# guest $1, mounted Windows directory $2, before the first boot. The domain
# controller keeps the hardware clock and serves it. Every other guest takes
# its time from the domain hierarchy, so a logon never meets a skewed clock.
fb_set_time() {
  local name="$1" win="$2" system software role
  system="$(find "$win" -maxdepth 4 -type f -ipath '*/system32/config/SYSTEM' -print -quit)"
  software="$(find "$win" -maxdepth 4 -type f -ipath '*/system32/config/SOFTWARE' -print -quit)"
  if [[ -z "$system" || -z "$software" ]]; then
    warn "SYSTEM or SOFTWARE hive not found on ${name}"
    return 1
  fi
  if [[ ! -f "${system}.before-lab-time" ]]; then
    cp -a -- "$system" "${system}.before-lab-time" || return 1
  fi
  ga_hive_tool
  dotnet "$GA_HIVE_TOOL" "$system" --timezone "$software" "$LAB_WINDOWS_TIMEZONE" >/dev/null || return 1
  role="$(fb_time_role "$name")"
  if [[ "$role" == source ]]; then
    # Serve the local clock as a reliable source and do not sync from anywhere.
    {
      ga_hive_record 'CurrentControlSet\Services\W32Time\Parameters' 'Type' sz 'NoSync'
      ga_hive_record 'CurrentControlSet\Services\W32Time\Config' 'AnnounceFlags' dword '5'
    } | dotnet "$GA_HIVE_TOOL" "$system" || return 1
  else
    {
      ga_hive_record 'CurrentControlSet\Services\W32Time\Parameters' 'Type' sz 'NT5DS'
      ga_hive_record 'CurrentControlSet\Services\W32Time\Config' 'AnnounceFlags' dword '10'
    } | dotnet "$GA_HIVE_TOOL" "$system" || return 1
  fi
  log "Time zone ${LAB_WINDOWS_TIMEZONE} on ${name}; time ${role}"
}
