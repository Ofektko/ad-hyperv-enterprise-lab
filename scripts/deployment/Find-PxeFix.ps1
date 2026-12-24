#Requires -RunAsAdministrator
#Requires -Modules Hyper-V
<#
.SYNOPSIS
    Boots an empty test VM from the network with one changed setting at a time, and finds which one helps.
    Run on the Hyper-V host.
.DESCRIPTION
    For each candidate setting: apply it, boot the VM, press Enter for it, and read the WDS log
    to see whether the client fetched its .bcd file (the step that fails with 0xc0000001).
    The first candidate that passes stays applied and the script stops. One pass can be luck, so confirm it
    with a full installation, or use -Boots 3 to require several passes in a row.
    Every other candidate is undone before the next one is tried.
    The VM is powered off as soon as the result is known, so no installation starts.
.EXAMPLE
    C:\Pxe\Find-PxeFix.ps1
#>
[CmdletBinding()]
param(
    [string]$Name = 'PXE02',
    [string]$WdsVMName = 'DC01.lab.local',
    [string]$OutDir = 'C:\Pxe\fix-report',
    [ValidateRange(20, 180)][int]$TimeoutSec = 60,
    [ValidateRange(1, 10)][int]$Boots = 1
)

$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
$log = Join-Path $OutDir 'fix-report.txt'
Set-Content $log "Started $(Get-Date)" -Encoding UTF8
function Write-Log { param([string]$Text) Write-Host $Text; Add-Content $log $Text -Encoding UTF8 }

$vm = Get-VM -Name $Name
if ($vm.Generation -ne 2) { throw "$Name is not a Generation 2 VM." }
$session = New-PSSession -VMName $WdsVMName -Credential (Get-Credential -Message "Administrator of $WdsVMName (DOMAIN\user)")

function Send-Enter {
    # The virtual keyboard belongs to the running VM, so it is looked up each time. 13 is the Enter key.
    $computer = Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ComputerSystem -Filter "Name='$($vm.Id)'"
    $keyboard = Get-CimAssociatedInstance -InputObject $computer -ResultClassName Msvm_Keyboard
    if ($keyboard) { Invoke-CimMethod -InputObject $keyboard -MethodName TypeKey -Arguments @{ keyCode = [uint32]13 } | Out-Null }
}

# TFTP events of WDS: 4099 started, 4100 completed, 4101 failed.
function Get-TftpEvent {
    param([datetime]$Since)
    Invoke-Command -Session $session -ArgumentList $Since -ScriptBlock {
        param($Since)
        Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-Deployment-Services-Diagnostics/Operational', 'Microsoft-Windows-Deployment-Services-Diagnostics/Admin'; Id = 4099, 4100, 4101; StartTime = $Since } -ErrorAction SilentlyContinue |
            Sort-Object TimeCreated | ForEach-Object {
                $file = if ("$($_.Message)" -match 'Filename:\s*(\S.*?)\s*[\r\n]') { $Matches[1] } else { '?' }
                [pscustomobject]@{ Time = $_.TimeCreated.ToString('HH:mm:ss.fff'); Id = $_.Id; File = $file }
            }
    }
}

function Stop-TestVM { if ((Get-VM -Name $Name).State -ne 'Off') { Stop-VM -Name $Name -TurnOff -Force } }

function Test-Boot {
    param([string]$Label)
    Stop-TestVM
    $since = Invoke-Command -Session $session -ScriptBlock { Get-Date }
    Start-VM -Name $Name
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $ok = $false
    $failedAt = $null
    $events = @()
    while ($clock.Elapsed.TotalSeconds -lt $TimeoutSec) {
        1..2 | ForEach-Object { Send-Enter; Start-Sleep -Milliseconds 700 }
        $events = @(Get-TftpEvent -Since $since)
        if ($events | Where-Object { $_.File -like '*.bcd' -and $_.Id -eq 4100 }) { $ok = $true; break }
        # bootmgfw.efi always ends with 4101. A good boot asks for the .bcd right after it, so 8 seconds are enough.
        if ($events | Where-Object { $_.File -like '*bootmgfw.efi' -and $_.Id -eq 4101 }) {
            if (-not $failedAt) { $failedAt = $clock.Elapsed.TotalSeconds }
            elseif ($clock.Elapsed.TotalSeconds - $failedAt -gt 8) { break }
        }
    }
    Stop-TestVM
    Write-Log ("  {0}: {1} after {2:n0}s" -f $Label, $(if ($ok) { 'PASS' } else { 'FAIL' }), $clock.Elapsed.TotalSeconds)
    $events | ForEach-Object { Add-Content $log "      $($_.Time) $($_.Id) $($_.File)" -Encoding UTF8 }
    $ok
}

# Applies or undoes one WDS registry value. $null means that the value did not exist before.
$setTftp = {
    param($ValueName, $Value)
    $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\WDSServer\Providers\WDSTFTP'
    $old = (Get-ItemProperty $key -Name $ValueName -ErrorAction SilentlyContinue).$ValueName
    if ($null -eq $Value) { Remove-ItemProperty $key -Name $ValueName } else { Set-ItemProperty $key -Name $ValueName -Value $Value -Type DWord }
    Restart-Service WDSServer -Force -WarningAction SilentlyContinue
    $old
}
$useNewBootFile = {
    $root = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\WDSServer\Providers\WDSTFTP').RootFolder
    $target = Join-Path $root 'Boot\x64\bootmgfw.efi'
    $adk = "${env:ProgramFiles(x86)}\Windows Kits\10\Assessment and Deployment Kit\Windows Preinstallation Environment\amd64\Media\EFI\Boot\bootx64.efi"
    $getVersion = { param($Path) $v = (Get-Item $Path).VersionInfo; [version]"$($v.FileMajorPart).$($v.FileMinorPart).$($v.FileBuildPart).$($v.FilePrivatePart)" }
    $best = $adk, "$env:windir\Boot\EFI\bootmgfw.efi" | Where-Object { Test-Path $_ } |
        Where-Object { (Get-AuthenticodeSignature $_).Status -eq 'Valid' } | Sort-Object { & $getVersion $_ } -Descending | Select-Object -First 1
    if (-not $best -or (& $getVersion $best) -le (& $getVersion $target)) { return 'SKIP: no newer signed boot file on the server' }
    if (-not (Test-Path "$target.pxe-backup")) { Copy-Item $target "$target.pxe-backup" }
    $before = & $getVersion $target
    Copy-Item $best $target -Force
    Restart-Service WDSServer -Force -WarningAction SilentlyContinue
    "bootmgfw.efi $before -> $(& $getVersion $target), from $best"
}
$restoreBootFile = {
    $target = Join-Path (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\WDSServer\Providers\WDSTFTP').RootFolder 'Boot\x64\bootmgfw.efi'
    if (Test-Path "$target.pxe-backup") {
        Copy-Item "$target.pxe-backup" $target -Force
        Restart-Service WDSServer -Force -WarningAction SilentlyContinue
    }
}

$old = @{}
$candidates = @(
    @{ Text = 'newer bootmgfw.efi'; Apply = { Invoke-Command -Session $session -ScriptBlock $useNewBootFile }; Undo = { Invoke-Command -Session $session -ScriptBlock $restoreBootFile } }
    @{ Text = 'WDS EnablePortSharing = 0'
        Apply = { $old.Port = Invoke-Command -Session $session -ScriptBlock $setTftp -ArgumentList 'EnablePortSharing', 0 }
        Undo = { Invoke-Command -Session $session -ScriptBlock $setTftp -ArgumentList 'EnablePortSharing', $old.Port | Out-Null } }
    @{ Text = 'WDS MaximumBlockSize = 1024'
        Apply = { $old.Block = Invoke-Command -Session $session -ScriptBlock $setTftp -ArgumentList 'MaximumBlockSize', 1024 }
        Undo = { Invoke-Command -Session $session -ScriptBlock $setTftp -ArgumentList 'MaximumBlockSize', $old.Block | Out-Null } }
)

$winner = $null
$active = $null      # the candidate that must be undone if the script stops in the middle
try {
    foreach ($c in $candidates) {
        Write-Log "--- $($c.Text) ---"
        $active = $c
        $note = "$(. $c.Apply)"
        if ($note) { Write-Log "  $note" }
        if ($note -like 'SKIP*') { $active = $null; continue }
        $passed = 0
        foreach ($i in 1..$Boots) {
            if (-not (Test-Boot "boot $i")) { break }
            $passed++
        }
        if ($passed -eq $Boots) { $winner = $c.Text; $active = $null; break }
        . $c.Undo
        $active = $null
    }
} finally {
    if ($active) { Write-Log "Undoing: $($active.Text)"; . $active.Undo }
    Stop-TestVM
    Remove-PSSession $session
}
if ($winner) { Write-Log "RESULT: PASSED with '$winner'. It stays applied." } else { Write-Log 'RESULT: NO FIX FOUND. All settings are back as they were.' }
