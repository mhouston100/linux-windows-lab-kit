#!/usr/bin/env bash
# DNS forwarders for the lab domain controller.
#
# The DC answers for the lab domain and forwards every other name. The list
# is LAB_DNS_FORWARDERS (comma-separated IPv4). Blank means: the DNS servers
# this machine uses, then LAB_DNS_FALLBACK (1.1.1.1). Stage 3 plants the list
# for first-boot.ps1, and lab-ctl.sh set-dns (run by start) pushes it to a
# running DC. Guests reach the forwarders through the gateway's NAT.

# True when $1 is a dotted IPv4 address.
lab_dns_is_ipv4() {
  local ip="$1" part
  local -a parts
  [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS=. read -ra parts <<<"$ip"
  for part in "${parts[@]}"; do
    (( 10#$part <= 255 )) || return 1
  done
}

# True when a guest behind the gateway can use $1 as a DNS server. Loopback
# (the systemd-resolved stub), link-local, CGNAT (Tailscale and other VPN
# resolvers), the lab LAN, and unspecified addresses are only valid on the host.
lab_dns_usable() {
  local ip="$1"
  lab_dns_is_ipv4 "$ip" || return 1
  case "$ip" in
    0.*|127.*|169.254.*|10.0.0.*|255.*) return 1 ;;
  esac
  local -a o
  IFS=. read -ra o <<<"$ip"
  if (( 10#${o[0]} == 100 && 10#${o[1]} >= 64 && 10#${o[1]} <= 127 )); then
    return 1
  fi
  (( 10#${o[0]} < 224 ))
}

# The IPv4 DNS servers this machine uses, one per line. systemd-resolved
# first: /etc/resolv.conf usually names only its 127.0.0.53 stub.
lab_dns_host_servers() {
  local out=""
  if command -v resolvectl >/dev/null 2>&1; then
    out="$(resolvectl dns 2>/dev/null | sed 's/^[^:]*://' | tr ' ' '\n' || true)"
  fi
  if [[ -z "${out//[[:space:]]/}" ]] && command -v nmcli >/dev/null 2>&1; then
    out="$(nmcli -g IP4.DNS device show 2>/dev/null | tr '|' '\n' || true)"
  fi
  if [[ -z "${out//[[:space:]]/}" && -r /etc/resolv.conf ]]; then
    out="$(awk '$1 == "nameserver" {print $2}' /etc/resolv.conf)"
  fi
  printf '%s\n' "$out" | sed 's/%.*//; s/#.*//' | awk 'NF'
}

# The default list: usable host DNS servers, then the fallback. Comma-separated.
lab_dns_detect() {
  local fallback="${LAB_DNS_FALLBACK-1.1.1.1}" ip
  local -a list=()
  while IFS= read -r ip; do
    ip="${ip//[[:space:]]/}"
    lab_dns_usable "$ip" || continue
    [[ " ${list[*]} " == *" $ip "* ]] && continue
    list+=("$ip")
  done < <(lab_dns_host_servers)
  if [[ -n "$fallback" && " ${list[*]} " != *" $fallback "* ]]; then
    list+=("$fallback")
  fi
  local IFS=,
  printf '%s\n' "${list[*]}"
}

# The forwarders to use: LAB_DNS_FORWARDERS, or the detected default.
# Dies when the configured list has an address that is not IPv4.
lab_dns_forwarders() {
  local value="${LAB_DNS_FORWARDERS:-}" ip
  local -a list=() parts=()
  value="${value//[[:space:]]/}"
  if [[ -z "$value" ]]; then
    lab_dns_detect
    return 0
  fi
  IFS=, read -ra parts <<<"$value"
  for ip in "${parts[@]}"; do
    [[ -z "$ip" ]] && continue
    lab_dns_is_ipv4 "$ip" || die "LAB_DNS_FORWARDERS has an address that is not IPv4: ${ip}"
    list+=("$ip")
  done
  [[ "${#list[@]}" -gt 0 ]] || die "LAB_DNS_FORWARDERS lists no addresses"
  local IFS=,
  printf '%s\n' "${list[*]}"
}

# PowerShell that sets the forwarders $1 (comma-separated IPv4, already
# checked) on the DC and clears its cache, so names that failed while the
# gateway was down resolve again.
lab_dns_apply_ps() {
  local list="$1"
  lab_dhcp_exclude_ps "$(lab_dhcp_exclude)"
  printf "try { Set-DnsServerForwarder -IPAddress %s -ErrorAction Stop; Clear-DnsServerCache -Force -ErrorAction Stop } catch { 'FAILED: ' + \$_.Exception.Message; exit 1 }; 'DNS forwarders: ' + ((Get-DnsServerForwarder).IPAddress.IPAddressToString -join ',')" "$list"
}

# CorpNet addresses the DC's DHCP scope must never hand out, comma-separated:
# LAB_DHCP_EXCLUDE, default 10.0.0.250 (the host's own address on CorpNet,
# used for SSH tunnels). "none" excludes nothing.
lab_dhcp_exclude() {
  local value="${LAB_DHCP_EXCLUDE-10.0.0.250}" ip
  local -a list=() parts=()
  value="${value//[[:space:]]/}"
  if [[ -z "$value" || "${value,,}" == "none" ]]; then
    return 0
  fi
  IFS=, read -ra parts <<<"$value"
  for ip in "${parts[@]}"; do
    [[ -z "$ip" ]] && continue
    lab_dns_is_ipv4 "$ip" || die "LAB_DHCP_EXCLUDE has an address that is not IPv4: ${ip}"
    list+=("$ip")
  done
  local IFS=,
  printf '%s\n' "${list[*]}"
}

# PowerShell that excludes each address in $1 (comma-separated) from every
# DHCP scope it falls in, once. Prints one line; never fails the caller.
lab_dhcp_exclude_ps() {
  local list="$1" quoted
  [[ -n "$list" ]] || return 0
  quoted="'${list//,/\',\'}'"
  printf "try { \$u = { param(\$x) \$b = ([ipaddress]\$x).GetAddressBytes(); [array]::Reverse(\$b); [BitConverter]::ToUInt32(\$b, 0) }; \$done = @(); foreach (\$ip in @(%s)) { \$n = & \$u \$ip; foreach (\$s in @(Get-DhcpServerv4Scope -ErrorAction Stop)) { if (\$n -lt (& \$u \$s.StartRange) -or \$n -gt (& \$u \$s.EndRange)) { continue }; \$have = @(Get-DhcpServerv4ExclusionRange -ScopeId \$s.ScopeId -ErrorAction SilentlyContinue | Where-Object { \$n -ge (& \$u \$_.StartRange) -and \$n -le (& \$u \$_.EndRange) }); if (\$have.Count -eq 0) { Add-DhcpServerv4ExclusionRange -ScopeId \$s.ScopeId -StartRange \$ip -EndRange \$ip -ErrorAction Stop }; \$done += \$ip } }; 'DHCP excluded: ' + (\$(if (\$done.Count) { \$done -join ',' } else { 'none in a scope' })) } catch { 'DHCP exclusion not set: ' + \$_.Exception.Message }; " "$quoted"
}
