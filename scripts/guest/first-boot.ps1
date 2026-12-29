# Runs once from the planted RunOnce + autologon (servers) or the answer
# file's FirstLogonCommands (clients), on every hypervisor. Sets the kit LAN
# addresses, RRAS NAT on the gateway, and DHCP options on the DC; joins a
# domain client to the domain or points a workgroup client's clock at the DC;
# then starts the hypervisor tools installer if it is still needed.
$ErrorActionPreference = 'Stop'
$Root = 'C:\Windows\Temp\lab-kit'
$Log = Join-Path $Root 'first-boot.log'
$NetFile = Join-Path $Root 'guest-network.tsv'

function Write-Log([string]$Message) {
    $line = '{0} {1}' -f (Get-Date -Format 'o'), $Message
    Add-Content -LiteralPath $Log -Value $line -Encoding UTF8
}

function Test-Elevated {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Topology names are HYD-DC1. The kit hostnames inside the guest are DC1.
function Get-LabShortName([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name)) {
        return ''
    }
    $n = $Name.Trim().ToUpperInvariant()
    $cut = $n.LastIndexOf('-')
    if ($cut -ge 0 -and $cut -lt ($n.Length - 1)) {
        return $n.Substring($cut + 1)
    }
    return $n
}

function Test-LabGuestName([string]$Guest, [string]$ComputerName) {
    $g = $Guest.Trim().ToUpperInvariant()
    $c = $ComputerName.Trim().ToUpperInvariant()
    if ($g -eq $c) {
        return $true
    }
    return (Get-LabShortName $g) -eq (Get-LabShortName $c)
}

function Read-GuestNetwork {
    if (-not (Test-Path -LiteralPath $NetFile)) {
        throw "Missing $NetFile"
    }
    $rows = @()
    foreach ($line in Get-Content -LiteralPath $NetFile) {
        if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith('#')) {
            continue
        }
        $c = $line -split "`t"
        if ($c.Count -lt 8) {
            throw "Bad guest-network.tsv row: $line"
        }
        $rows += [pscustomobject]@{
            Guest   = $c[0].Trim()
            Role    = $c[1].Trim()
            Adapter = $c[2].Trim()
            Address = $c[3].Trim()
            Prefix  = $c[4].Trim()
            Gateway = $c[5].Trim()
            Dns     = $c[6].Trim()
            Nat     = $c[7].Trim()
        }
    }
    return $rows
}

function Get-LabAdapterIPv4 {
    param($Adapter)
    return @(Get-NetIPAddress -InterfaceIndex $Adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.PrefixOrigin -ne 'WellKnown' })
}

# WAN: Up NIC with DHCP that is not the lab LAN (10.0.0.0/24). Corp: the other Up NIC.
function Resolve-LabAdapter {
    param(
        [string]$Preferred,
        [string]$Role
    )
    $up = @(Get-NetAdapter | Where-Object { $_.Status -eq 'Up' })
    $wan = $null
    foreach ($adapter in $up) {
        $ext = Get-LabAdapterIPv4 $adapter |
            Where-Object { $_.PrefixOrigin -eq 'Dhcp' -and $_.IPAddress -notlike '10.0.0.*' }
        if ($null -ne $ext) {
            $wan = $adapter
            break
        }
    }
    $corp = @($up | Where-Object { $null -eq $wan -or $_.ifIndex -ne $wan.ifIndex }) | Select-Object -First 1
    if ($Role -eq 'wan') {
        if ($null -ne $wan) {
            Write-Log ("wan adapter {0} (DHCP outside 10.0.0.0/24)" -f $wan.Name)
            return $wan
        }
        throw "No Up adapter has DHCP outside 10.0.0.0/24"
    }
    if ($Role -eq 'corp') {
        if ($null -ne $corp) {
            Write-Log ("corp adapter {0}" -f $corp.Name)
            return $corp
        }
        throw "No Up adapter left for the lab LAN"
    }
    if ($Preferred -and $Preferred -ne '-') {
        $named = Get-NetAdapter -Name $Preferred -ErrorAction SilentlyContinue
        if ($null -ne $named) {
            return $named
        }
    }
    if ($up.Count -ge 1) {
        return $up[0]
    }
    throw "No connected adapter for role $Role"
}

function Set-LabIPv4 {
    param(
        $Adapter,
        [string]$Address,
        [string]$Prefix,
        [string]$Gateway,
        [string]$Dns
    )
    $alias = $Adapter.Name
    Write-Log "static $Address/$Prefix on $alias gateway=$Gateway dns=$Dns"
    Set-NetIPInterface -InterfaceAlias $alias -Dhcp Disabled -ErrorAction SilentlyContinue
    Get-NetIPAddress -InterfaceAlias $alias -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.PrefixOrigin -ne 'WellKnown' } |
        Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
    Get-NetRoute -InterfaceAlias $alias -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
    $params = @{
        InterfaceAlias = $alias
        IPAddress      = $Address
        PrefixLength   = [int]$Prefix
        ErrorAction    = 'Stop'
    }
    if ($Gateway -and $Gateway -ne '-') {
        $params.DefaultGateway = $Gateway
    }
    New-NetIPAddress @params | Out-Null
    if ($Dns -and $Dns -ne '-') {
        $servers = @($Dns -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        Set-DnsClientServerAddress -InterfaceAlias $alias -ServerAddresses $servers
    }
}

function Invoke-Netsh {
    param([string[]]$ArgumentList)
    Write-Log ("netsh {0}" -f ($ArgumentList -join ' '))
    $proc = Start-Process -FilePath 'netsh.exe' -ArgumentList $ArgumentList -Wait -PassThru -NoNewWindow
    $code = 1
    if ($null -ne $proc) { $code = $proc.ExitCode }
    Write-Log ("netsh exit {0}" -f $code)
    return $code
}

function Set-LabNat {
    param($Rows)
    Write-Log 'RRAS NAT'
    Restart-Service -Name RemoteAccess -Force -ErrorAction SilentlyContinue
    [void](Invoke-Netsh @('routing', 'ip', 'nat', 'uninstall'))
    [void](Invoke-Netsh @('routing', 'ip', 'nat', 'install'))
    foreach ($row in $Rows) {
        if (-not $row.Nat -or $row.Nat -eq '-') {
            continue
        }
        $adapter = Resolve-LabAdapter -Preferred '-' -Role $row.Role
        $name = $adapter.Name
        Write-Log ("NAT {0} on {1}" -f $row.Nat, $name)
        $quoted = 'name="{0}"' -f $name
        $code = Invoke-Netsh @('routing', 'ip', 'nat', 'add', 'interface', $quoted, "mode=$($row.Nat)")
        if ($code -ne 0) {
            [void](Invoke-Netsh @('routing', 'ip', 'nat', 'set', 'interface', $quoted, "mode=$($row.Nat)"))
        }
    }
    Restart-Service -Name RemoteAccess -Force
}

function Complete-LabDhcp {
    param(
        [string]$ListenAddress,
        [string]$Router,
        [string]$Dns
    )
    Write-Log 'DHCP post-install'
    Start-Service -Name DHCPServer -ErrorAction SilentlyContinue
    Import-Module DhcpServer -ErrorAction Stop
    [void](Invoke-Netsh @('dhcp', 'add', 'securitygroups'))
    try {
        Add-DhcpServerSecurityGroup -ErrorAction Stop
    }
    catch {
        Write-Log $_.Exception.Message
    }
    $account = '{0}\{1}' -f $env:USERDOMAIN, $env:USERNAME
    $net = Start-Process -FilePath 'net.exe' -ArgumentList @('localgroup', 'DHCP Administrators', $account, '/add') -Wait -PassThru -NoNewWindow
    if ($null -ne $net) {
        Write-Log ("net localgroup DHCP Administrators exit {0}" -f $net.ExitCode)
    }
    $net = Start-Process -FilePath 'net.exe' -ArgumentList @('group', 'DHCP Administrators', $env:USERNAME, '/add', '/domain') -Wait -PassThru -NoNewWindow
    if ($null -ne $net) {
        Write-Log ("net group DHCP Administrators exit {0}" -f $net.ExitCode)
    }
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    $fqdn = $cs.Name
    if ($cs.PartOfDomain -and $cs.Domain) {
        $fqdn = '{0}.{1}' -f $cs.Name, $cs.Domain
    }
    try {
        Add-DhcpServerInDC -DnsName $fqdn -IPAddress $ListenAddress -ErrorAction Stop
        Write-Log "authorized $fqdn $ListenAddress"
    }
    catch {
        Write-Log $_.Exception.Message
    }
    $scopes = @(Get-DhcpServerv4Scope -ErrorAction Stop)
    if ($scopes.Count -eq 0) {
        Write-Log 'no IPv4 DHCP scopes'
    }
    foreach ($scope in $scopes) {
        Write-Log ("scope {0} router={1} dns={2}" -f $scope.ScopeId, $Router, $Dns)
        Set-DhcpServerv4OptionValue -ScopeId $scope.ScopeId -Router $Router -ErrorAction Stop
        Set-DhcpServerv4OptionValue -ScopeId $scope.ScopeId -DnsServer $Dns -ErrorAction Stop
    }
    Set-DhcpServerv4OptionValue -DnsServer $Dns -ErrorAction Stop
    $role = 'HKLM:\SOFTWARE\Microsoft\ServerManager\Roles\12'
    if (Test-Path -LiteralPath $role) {
        Set-ItemProperty -LiteralPath $role -Name ConfigurationState -Value 2
        Write-Log 'Server Manager DHCP configuration marked complete'
    }
}

# Forward names outside the lab domain to the planted list. The gateway is
# not up yet on the DC's first boot; that is fine, a forwarder is only tried
# when a query comes in. lab-ctl.sh start sets the list again later.
function Set-LabDnsForwarders {
    $file = Join-Path $Root 'dns-forwarders.txt'
    if (-not (Test-Path -LiteralPath $file)) {
        Write-Log 'no dns-forwarders.txt; DNS forwarders left alone'
        return
    }
    $servers = @(Get-Content -LiteralPath $file | ForEach-Object { $_.Trim() } |
        Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' })
    if ($servers.Count -eq 0) {
        Write-Log 'dns-forwarders.txt lists no addresses'
        return
    }
    try {
        Set-DnsServerForwarder -IPAddress $servers -ErrorAction Stop
        Write-Log ("DNS forwarders {0}" -f ($servers -join ','))
    }
    catch {
        Write-Log ("DNS forwarders not set: {0}" -f $_.Exception.Message)
    }
}

# Keep addresses listed in dhcp-exclude.txt (the host's CorpNet address) out
# of every scope they fall in. lab-ctl.sh start does the same on every start.
function Set-LabDhcpExclusions {
    $file = Join-Path $Root 'dhcp-exclude.txt'
    if (-not (Test-Path -LiteralPath $file)) {
        return
    }
    $addresses = @(Get-Content -LiteralPath $file | ForEach-Object { $_.Trim() } |
        Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' })
    $toNumber = {
        param($x)
        $b = ([ipaddress]$x).GetAddressBytes()
        [array]::Reverse($b)
        [BitConverter]::ToUInt32($b, 0)
    }
    foreach ($ip in $addresses) {
        $n = & $toNumber $ip
        foreach ($scope in @(Get-DhcpServerv4Scope -ErrorAction SilentlyContinue)) {
            if ($n -lt (& $toNumber $scope.StartRange) -or $n -gt (& $toNumber $scope.EndRange)) {
                continue
            }
            try {
                Add-DhcpServerv4ExclusionRange -ScopeId $scope.ScopeId -StartRange $ip -EndRange $ip -ErrorAction Stop
                Write-Log ("DHCP excluded {0} from {1}" -f $ip, $scope.ScopeId)
            }
            catch {
                Write-Log ("DHCP exclusion {0}: {1}" -f $ip, $_.Exception.Message)
            }
        }
    }
}

# Remote Desktop on, default settings (Network Level Authentication), with the
# built-in firewall rule group enabled. The disk plant already cleared
# fDenyTSConnections; this covers a guest planted before that.
function Enable-LabRemoteDesktop {
    try {
        Set-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -Value 0 -ErrorAction Stop
        # The group's resource name, so it works in every display language.
        Enable-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -ErrorAction Stop
        Write-Log 'Remote Desktop enabled'
    }
    catch {
        Write-Log ("Remote Desktop: {0}" -f $_.Exception.Message)
    }
}

# build-info.txt (Name=value lines) is planted with each build. Its values go
# into HKLM\SOFTWARE\LabKit, which the offline plant cannot create.
function Write-LabBuildInfo {
    $file = Join-Path $Root 'build-info.txt'
    if (-not (Test-Path -LiteralPath $file)) {
        return
    }
    try {
        $key = 'HKLM:\SOFTWARE\LabKit'
        New-Item -Path $key -Force | Out-Null
        foreach ($line in Get-Content -LiteralPath $file) {
            $at = $line.IndexOf('=')
            if ($at -lt 1) { continue }
            Set-ItemProperty -Path $key -Name $line.Substring(0, $at) -Value $line.Substring($at + 1) -Type String
        }
        Write-Log 'build info written to HKLM\SOFTWARE\LabKit'
    }
    catch {
        Write-Log ("build info: {0}" -f $_.Exception.Message)
    }
}

# client.txt is planted on client disks only: kind=domain|workgroup, dc=,
# and for a domain client domain=, netbios=, user=, password=.
function Read-LabClient {
    $file = Join-Path $Root 'client.txt'
    if (-not (Test-Path -LiteralPath $file)) {
        return $null
    }
    $settings = @{}
    foreach ($line in Get-Content -LiteralPath $file) {
        $cut = $line.IndexOf('=')
        if ($cut -gt 0) {
            $settings[$line.Substring(0, $cut).Trim()] = $line.Substring($cut + 1).Trim()
        }
    }
    return $settings
}

# Wait for a CorpNet lease from the DC (the client is on DHCP).
function Wait-LabLease([string]$Dc) {
    $prefix = ($Dc -replace '\.\d+$', '.')
    for ($i = 0; $i -lt 60; $i++) {
        $ip = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress.StartsWith($prefix) -and $_.PrefixOrigin -eq 'Dhcp' }
        if ($ip) {
            Write-Log ("lease {0}" -f ($ip.IPAddress -join ','))
            return $true
        }
        Start-Sleep -Seconds 10
    }
    Write-Log 'no CorpNet lease after 10 minutes'
    return $false
}

# Returns $true when the client joined the domain in this boot (a restart is due).
function Complete-LabClient($Settings) {
    $file = Join-Path $Root 'client.txt'
    $dc = $Settings['dc']
    if (-not $dc) { $dc = '10.0.0.2' }
    [void](Wait-LabLease $dc)
    if ($Settings['kind'] -eq 'workgroup') {
        # No domain hierarchy to take time from: ask the DC directly.
        $peer = '{0},0x8' -f $dc
        & w32tm.exe /config /manualpeerlist:$peer /syncfromflags:manual /reliable:no /update | Out-Null
        Restart-Service -Name W32Time -ErrorAction SilentlyContinue
        & w32tm.exe /resync /force | Out-Null
        Write-Log ("workgroup client; time from {0}" -f $dc)
        return $false
    }
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    if ($cs.PartOfDomain) {
        Write-Log ("already joined to {0}" -f $cs.Domain)
        return $false
    }
    $account = '{0}\{1}' -f $Settings['netbios'], $Settings['user']
    $secure = ConvertTo-SecureString $Settings['password'] -AsPlainText -Force
    $cred = New-Object System.Management.Automation.PSCredential($account, $secure)
    $joined = $false
    for ($i = 1; $i -le 20 -and -not $joined; $i++) {
        try {
            Add-Computer -DomainName $Settings['domain'] -Credential $cred -Force -ErrorAction Stop
            $joined = $true
            Write-Log ("joined {0} (attempt {1})" -f $Settings['domain'], $i)
        }
        catch {
            Write-Log ("join attempt {0}: {1}" -f $i, $_.Exception.Message)
            Start-Sleep -Seconds 30
        }
    }
    # The password is not needed again.
    Set-Content -LiteralPath $file -Encoding ASCII -Value (
        Get-Content -LiteralPath $file | Where-Object { -not $_.StartsWith('password=') })
    if (-not $joined) {
        throw 'the domain join did not succeed'
    }
    return $true
}

function Start-LabToolsInstall {
    $pveOk = 'C:\Windows\Temp\pve-ga\installed.ok'
    $vboxOk = 'C:\Windows\Temp\vbox-ga\installed.ok'
    $pve = 'C:\Windows\Temp\pve-ga\install-guest-agent.ps1'
    $vbox = 'C:\Windows\Temp\vbox-ga\install-guest-additions.ps1'
    if (Test-Path -LiteralPath $pveOk) {
        Write-Log 'qemu-ga already installed; skip tools'
        return
    }
    if (Test-Path -LiteralPath $vboxOk) {
        Write-Log 'Guest Additions already installed; skip tools'
        return
    }
    $ga = Get-Service -Name @('QEMU-GA', 'qemu-ga', 'VBoxService') -ErrorAction SilentlyContinue
    if ($ga) {
        Write-Log ("tools service already present: {0}" -f ($ga.Name -join ','))
        return
    }
    if (Test-Path -LiteralPath $pve) {
        Write-Log 'starting qemu-ga installer'
        & $pve
        exit $LASTEXITCODE
    }
    if (Test-Path -LiteralPath $vbox) {
        Write-Log 'starting Guest Additions installer'
        & $vbox
        exit $LASTEXITCODE
    }
    Write-Log 'no tools installer on this disk'
}

try {
    New-Item -ItemType Directory -Force -Path $Root | Out-Null
    Write-Log 'start'

    if (-not (Test-Elevated)) {
        Write-Log 'not elevated; relaunching'
        $argList = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath
        $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs -Wait -PassThru
        $code = 1
        if ($null -ne $proc) { $code = $proc.ExitCode }
        Write-Log ("elevate exit {0}" -f $code)
        exit $code
    }

    Write-LabBuildInfo

    $name = $env:COMPUTERNAME
    $rows = @(Read-GuestNetwork | Where-Object { Test-LabGuestName $_.Guest $name })
    if ($rows.Count -eq 0) {
        Write-Log "no guest-network rows for $name"
    }
    else {
        Write-Log ("using {0} network row(s) for {1}" -f $rows.Count, $name)
    }

    foreach ($row in $rows) {
        if ($row.Address -eq 'dhcp' -or $row.Address -eq '-' -or -not $row.Address) {
            Write-Log ("{0} {1} left on DHCP" -f $name, $row.Role)
            continue
        }
        $adapter = Resolve-LabAdapter -Preferred $row.Adapter -Role $row.Role
        Set-LabIPv4 -Adapter $adapter -Address $row.Address -Prefix $row.Prefix -Gateway $row.Gateway -Dns $row.Dns
    }

    if ($rows | Where-Object { $_.Nat -and $_.Nat -ne '-' }) {
        Set-LabNat -Rows $rows
    }

    $dc = $rows | Where-Object { $_.Role -eq 'corp' -and $_.Address -and $_.Address -ne 'dhcp' } | Select-Object -First 1
    if ((Get-LabShortName $name) -eq 'DC1' -and $null -ne $dc) {
        $dns = ($dc.Dns -split ',' | Select-Object -First 1)
        Complete-LabDhcp -ListenAddress $dc.Address -Router '10.0.0.1' -Dns $dns
        Set-LabDhcpExclusions
        Set-LabDnsForwarders
    }

    Enable-LabRemoteDesktop

    $client = Read-LabClient
    $restart = $false
    if ($null -ne $client) {
        $restart = Complete-LabClient $client
    }

    Set-Content -LiteralPath (Join-Path $Root 'first-boot.ok') -Value (Get-Date -Format 'o') -Encoding UTF8
    Write-Log 'network done'
    # The tools installer restarts the guest, which also completes a join.
    Start-LabToolsInstall
    if ($restart) {
        Write-Log 'restarting to complete the domain join'
        Restart-Computer -Force
    }
    exit 0
}
catch {
    Write-Log $_.Exception.Message
    exit 1
}
