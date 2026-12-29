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
  lab_dhcp_reservations_ps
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

# Lab VMs that take their CorpNet address from the DC's DHCP: no static corp
# row in config/guest-network.tsv. One line each: name mac ip ("-" until known).
lab_dhcp_guests() {
  local file name uuid mac1 mac2 ip static
  file="$(lab_identity_file)"
  [[ -f "$file" ]] || return 0
  while IFS=$'\t' read -r name uuid mac1 mac2 ip || [[ -n "${name:-}" ]]; do
    [[ -z "${name:-}" || "$name" =~ ^# ]] && continue
    lab_is_lab_vm "$name" || continue
    lab_mac_ok "${mac1:-}" || continue
    static="$(awk -F'\t' -v n="$name" '$1 == n && $2 == "corp" && $4 != "dhcp" && $4 != "-" {print $4}' \
      "${ROOT_DIR}/config/guest-network.tsv" 2>/dev/null)"
    [[ -n "$static" ]] && continue
    printf '%s %s %s\n' "$name" "$mac1" "${ip:--}"
  done <"$file"
}

# PowerShell that keeps a DHCP reservation for each DHCP guest in the identity
# file, so a guest (and a rebuilt one, which keeps its MAC) always gets the
# same address, and a rebuilt DC gets the reservations back. A guest with no
# recorded address yet is reserved at the address it leased; the line
# "LEASE <name> <ip>" tells the kit to record it. Never fails the caller.
lab_dhcp_reservations_ps() {
  local name mac ip rows="" computer
  while read -r name mac ip; do
    [[ -n "$name" ]] || continue
    computer="${name#"${LAB_PREFIX:-}"-}"
    [[ "$ip" == "-" ]] && ip=""
    rows+="@{v='${name}';n='${computer}';m='${mac//:/-}';ip='${ip}'},"
  done < <(lab_dhcp_guests)
  [[ -n "$rows" ]] || return 0
  printf "try { \$u = { param(\$x) \$b = ([ipaddress]\$x).GetAddressBytes(); [array]::Reverse(\$b); [BitConverter]::ToUInt32(\$b, 0) }; \$scopes = @(Get-DhcpServerv4Scope -ErrorAction Stop); foreach (\$r in @(%s)) { \$want = \$r.ip; \$s = \$null; if (\$want) { \$n = & \$u \$want; \$s = \$scopes | Where-Object { \$n -ge (& \$u \$_.StartRange) -and \$n -le (& \$u \$_.EndRange) } | Select-Object -First 1 } else { foreach (\$c in \$scopes) { \$l = Get-DhcpServerv4Lease -ScopeId \$c.ScopeId -ErrorAction SilentlyContinue | Where-Object { \$_.ClientId -eq \$r.m } | Select-Object -First 1; if (\$l) { \$s = \$c; \$want = \$l.IPAddress.IPAddressToString; 'LEASE ' + \$r.v + ' ' + \$want; break } } }; if (-not \$s -or -not \$want) { continue }; \$have = Get-DhcpServerv4Reservation -ScopeId \$s.ScopeId -ErrorAction SilentlyContinue | Where-Object { \$_.ClientId -eq \$r.m }; if (\$have) { continue }; try { Add-DhcpServerv4Reservation -ScopeId \$s.ScopeId -IPAddress \$want -ClientId \$r.m -Name \$r.n -Description ('Lab kit ' + \$r.v) -ErrorAction Stop; 'DHCP reserved: ' + \$r.v + ' ' + \$want } catch { 'DHCP reservation for ' + \$r.v + ' not set: ' + \$_.Exception.Message } } } catch { 'DHCP reservations not set: ' + \$_.Exception.Message }; " "${rows%,}"
}

# Record the addresses reported by "LEASE <name> <ip>" lines in $1.
lab_dhcp_record_leases() {
  local line name ip
  while IFS= read -r line; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^LEASE\ ([^ ]+)\ ([0-9.]+)$ ]] || continue
    name="${BASH_REMATCH[1]}"
    ip="${BASH_REMATCH[2]}"
    lab_dns_is_ipv4 "$ip" || continue
    lab_is_lab_vm "$name" || continue
    lab_identity_set_ip "$name" "$ip" && log "Recorded ${ip} for ${name}; DHCP keeps it reserved"
  done <<<"$1"
  return 0
}
