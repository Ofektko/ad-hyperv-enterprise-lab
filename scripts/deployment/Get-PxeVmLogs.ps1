#Requires -RunAsAdministrator
#Requires -Modules Hyper-V
<#
.SYNOPSIS
    Copies MDT log files out of a powered-off VM's disk. Run on the Hyper-V host.
.DESCRIPTION
    Mounts the VM disk read-only, lists its partitions, copies only *.log files, and unmounts.
    Logs can contain computer names and addresses: do not commit them to Git.
.EXAMPLE
    C:\Pxe\Get-PxeVmLogs.ps1
#>
[CmdletBinding()]
param(
    [string]$VMName = 'PXE01',
    [string]$OutputFolder = 'C:\Pxe\PXE01-logs'
)

$ErrorActionPreference = 'Stop'
$vm = Get-VM -Name $VMName
if ("$($vm.State)" -ne 'Off') { throw "$VMName is $($vm.State). Turn it off first." }
$vhd = (Get-VMHardDiskDrive -VMName $VMName | Select-Object -First 1).Path

New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null
$report = @("VM: $VMName", "Time: $(Get-Date -Format s)", "VHDX size on host: $([math]::Round((Get-Item $vhd).Length / 1GB, 2)) GB")

# Read-only: nothing on the VM disk can change.
$disk = Mount-VHD -Path $vhd -ReadOnly -Passthru | Get-Disk
try {
    $report += "Partition style: $($disk.PartitionStyle)"
    $n = 0
    foreach ($part in @(Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue)) {
        $report += "Partition $($part.PartitionNumber): $($part.Type), $([math]::Round($part.Size / 1GB, 2)) GB"
        # The volume path works even when Windows did not assign a drive letter.
        $root = $part.AccessPaths | Where-Object { $_ -like '\\?\Volume*' } | Select-Object -First 1
        if (-not $root) { continue }
        foreach ($file in 'EFI\Microsoft\Boot\bootmgfw.efi', 'EFI\Boot\bootx64.efi', 'Windows\System32\ntoskrnl.exe', 'Windows\System32\winload.efi') {
            if ([IO.File]::Exists($root + $file)) { $report += "  found: $file" }
        }
        foreach ($dir in 'MININT\SMSOSD\OSDLOGS', '_SMSTaskSequence\Logs', 'Windows\Temp\DeploymentLogs', 'Windows\Panther', 'Windows\debug') {
            if (-not [IO.Directory]::Exists($root + $dir)) { continue }
            try {
                foreach ($log in [IO.Directory]::GetFiles($root + $dir, '*.log', 'AllDirectories')) {
                    $n++
                    $target = Join-Path $OutputFolder ('{0:d2}-{1}' -f $n, [IO.Path]::GetFileName($log))
                    [IO.File]::Copy($log, $target, $true)
                    $report += "  log: $dir -> $(Split-Path $target -Leaf)"
                }
            } catch { $report += "  could not read ${dir}: $($_.Exception.Message)" }
        }
    }
    $report += "Logs copied: $n"
} finally {
    Dismount-VHD -Path $vhd
}
$report | Set-Content (Join-Path $OutputFolder 'summary.txt') -Encoding UTF8
$report
