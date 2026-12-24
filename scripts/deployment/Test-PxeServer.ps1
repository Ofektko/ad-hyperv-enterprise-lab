#Requires -RunAsAdministrator
#Requires -Modules DhcpServer, WDS
<#
.SYNOPSIS
    Read-only health check of a WDS server that shares a machine with DHCP. Run on DC01.
.DESCRIPTION
    Walks the PXE chain in the order a client uses it: services, DHCP, TFTP files, boot image.
    Changes nothing. IPv4 addresses are masked, so the output can be pasted or committed.
.EXAMPLE
    .\Test-PxeServer.ps1 | Format-Table -AutoSize -Wrap
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 500)][int]$MinFreeGB = 10
)

$ErrorActionPreference = 'Stop'

function New-Result {
    param([string]$Layer, [string]$Check, [ValidateSet('OK', 'FAIL', 'WARN', 'INFO')][string]$Status, [string]$Detail)
    $masked = $Detail -replace '\b\d{1,3}(\.\d{1,3}){3}\b', '<IP>'
    [pscustomobject]@{ Layer = $Layer; Check = $Check; Status = $Status; Detail = $masked }
}

# Returns every place where DHCP options can be set: server, scope, policy, reservation.
function Get-OptionLocation {
    @{ Name = 'server'; Args = @{} }
    foreach ($p in @(Get-DhcpServerv4Policy -ErrorAction SilentlyContinue)) {
        @{ Name = "server policy '$($p.Name)'"; Args = @{ PolicyName = $p.Name } }
    }
    foreach ($s in @(Get-DhcpServerv4Scope)) {
        @{ Name = "scope '$($s.Name)'"; Args = @{ ScopeId = $s.ScopeId } }
        foreach ($p in @(Get-DhcpServerv4Policy -ScopeId $s.ScopeId -ErrorAction SilentlyContinue)) {
            @{ Name = "scope policy '$($p.Name)'"; Args = @{ ScopeId = $s.ScopeId; PolicyName = $p.Name } }
        }
        foreach ($r in @(Get-DhcpServerv4Reservation -ScopeId $s.ScopeId -ErrorAction SilentlyContinue)) {
            @{ Name = "reservation '$($r.Name)'"; Args = @{ ReservedIP = $r.IPAddress } }
        }
    }
}

$os = Get-CimInstance Win32_OperatingSystem
New-Result '0-System' 'Windows version' 'INFO' $os.Caption

# --- 1. Services -------------------------------------------------------------
foreach ($name in 'DHCPServer', 'WDSServer') {
    $svc = Get-Service -Name $name
    New-Result '1-Service' $name $(if ($svc.Status -eq 'Running') { 'OK' } else { 'FAIL' }) "$($svc.Status)"
}

# --- 2. DHCP and PXE ports ---------------------------------------------------
$wdsRoot = 'HKLM:\SYSTEM\CurrentControlSet\Services\WDSServer\Providers'
$usePorts = (Get-ItemProperty "$wdsRoot\WDSPXE" -Name UseDhcpPorts -ErrorAction SilentlyContinue).UseDhcpPorts
# Two services cannot share UDP 67. When DHCP is local, WDS must give the port up (value 0).
New-Result '2-DHCP' 'WDS leaves UDP 67 to DHCP' $(if ($usePorts -eq 0) { 'OK' } else { 'FAIL' }) "UseDhcpPorts=$usePorts (expected 0)"

$found = foreach ($loc in Get-OptionLocation) {
    $locArgs = $loc.Args
    Get-DhcpServerv4OptionValue @locArgs -ErrorAction SilentlyContinue |
        Where-Object { $_.OptionId -in 60, 66, 67 } |
        ForEach-Object { [pscustomobject]@{ Id = $_.OptionId; Where = $loc.Name; Value = "$($_.Value)" } }
}
$opt60 = @($found | Where-Object { $_.Id -eq 60 -and $_.Value -eq 'PXEClient' })
New-Result '2-DHCP' 'Option 60 = PXEClient' $(if ($opt60) { 'OK' } else { 'FAIL' }) $(if ($opt60) { "set at: $($opt60.Where -join ', ')" } else { 'not set' })
foreach ($id in 66, 67) {
    $bad = @($found | Where-Object Id -eq $id)
    New-Result '2-DHCP' "Option $id absent" $(if ($bad) { 'FAIL' } else { 'OK' }) (($bad | ForEach-Object { "$($_.Where): $($_.Value)" }) -join '; ')
}

foreach ($port in 67, 69, 4011) {
    $ep = Get-NetUDPEndpoint -LocalPort $port -ErrorAction SilentlyContinue
    New-Result '2-DHCP' "UDP $port listening" $(if ($ep) { 'OK' } else { 'FAIL' }) $(switch ($port) { 67 { 'DHCP' } 69 { 'TFTP (WDS)' } 4011 { 'PXE (WDS)' } })
}

$bin = Get-ItemProperty "$wdsRoot\WDSPXE\Providers\BINLSVC" -ErrorAction SilentlyContinue
if ("$($bin.netbootAnswerRequests)" -ne 'TRUE') {
    New-Result '2-DHCP' 'WDS answers clients' 'FAIL' "netbootAnswerRequests=$($bin.netbootAnswerRequests)"
} elseif ("$($bin.netbootAnswerOnlyValidClients)" -eq 'TRUE') {
    New-Result '2-DHCP' 'WDS answers clients' 'WARN' 'only known (prestaged) computers are answered'
} else {
    New-Result '2-DHCP' 'WDS answers clients' 'OK' 'all clients'
}

# --- 3. Files served over TFTP -----------------------------------------------
$tftp = (Get-ItemProperty "$wdsRoot\WDSTFTP" -Name RootFolder -ErrorAction SilentlyContinue).RootFolder
if (-not $tftp -or -not (Test-Path $tftp)) {
    New-Result '3-TFTP' 'RemoteInstall folder' 'FAIL' "path '$tftp' missing: WDS is not initialized"
} else {
    foreach ($file in 'wdsmgfw.efi', 'bootmgfw.efi') {
        $path = Join-Path $tftp "Boot\x64\$file"
        New-Result '3-TFTP' "Boot\x64\$file" $(if (Test-Path $path) { 'OK' } else { 'FAIL' }) $(if (Test-Path $path) { "$((Get-Item $path).Length) bytes" } else { 'missing' })
    }
    # The folder that holds the default BCD differs between WDS versions, so it is only reported.
    $bcd = @(Get-ChildItem (Join-Path $tftp 'Boot') -Filter 'default.bcd' -Recurse -ErrorAction SilentlyContinue)
    New-Result '3-TFTP' 'default.bcd files' $(if ($bcd) { 'INFO' } else { 'WARN' }) (($bcd | ForEach-Object { $_.FullName.Substring($tftp.TrimEnd('\').Length) }) -join '; ')

    # boot.sdi is the RAM disk that WinPE is unpacked into (about 3 MB). A few KB means it was overwritten.
    $sdi = @(Get-ChildItem $tftp -Filter 'boot.sdi' -Recurse -ErrorAction SilentlyContinue)
    if (-not $sdi) { New-Result '3-TFTP' 'boot.sdi' 'FAIL' 'missing' }
    foreach ($f in $sdi) {
        New-Result '3-TFTP' 'boot.sdi' $(if ($f.Length -gt 1MB) { 'OK' } else { 'FAIL' }) "$($f.FullName): $($f.Length) bytes"
    }

    # S-1-1-0 is the fixed ID of the Everyone group, in every Windows language.
    $everyone = @((Get-Acl $tftp).GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]) |
            Where-Object { $_.IdentityReference.Value -eq 'S-1-1-0' })
    New-Result '3-TFTP' 'No Everyone permission' $(if ($everyone) { 'WARN' } else { 'OK' }) $(if ($everyone) { 'left over from an earlier attempt' })

    $drive = Get-PSDrive -Name (Split-Path $tftp -Qualifier).TrimEnd(':')
    $freeGB = [math]::Round($drive.Free / 1GB, 1)
    New-Result '3-TFTP' 'Free disk space' $(if ($freeGB -ge $MinFreeGB) { 'OK' } else { 'WARN' }) "$freeGB GB free on $($drive.Name): (want $MinFreeGB)"
}

# --- 4. Boot image -----------------------------------------------------------
$images = @(Get-WdsBootImage -ErrorAction SilentlyContinue)
$x64 = @($images | Where-Object { "$($_.Architecture)" -match 'x64|amd64|^9$' })
$x64On = @($x64 | Where-Object Enabled)
New-Result '4-BootImage' 'Enabled x64 boot image' $(if ($x64On) { 'OK' } else { 'FAIL' }) "total=$($images.Count), x64=$($x64.Count), x64 enabled=$($x64On.Count)"
foreach ($img in $images) {
    New-Result '4-BootImage' $img.Name 'INFO' "file=$($img.FileName), arch=$($img.Architecture), enabled=$($img.Enabled)"
}

# --- 5. Recent WDS errors ----------------------------------------------------
$logs = @(Get-WinEvent -ListLog '*Deployment-Services-Diagnostics*' -ErrorAction SilentlyContinue |
        Where-Object { $_.IsEnabled -and $_.RecordCount -gt 0 -and $_.LogType -in 'Administrative', 'Operational' })
foreach ($log in $logs) {
    Get-WinEvent -FilterHashtable @{ LogName = $log.LogName; Level = 1, 2, 3; StartTime = (Get-Date).AddDays(-1) } -MaxEvents 5 -ErrorAction SilentlyContinue |
        ForEach-Object { New-Result '5-Events' "Event $($_.Id)" 'INFO' (("$($_.Message)" -split "`r?`n")[0]) }
}
