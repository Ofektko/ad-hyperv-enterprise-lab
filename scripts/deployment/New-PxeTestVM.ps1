#Requires -RunAsAdministrator
#Requires -Modules Hyper-V
<#
.SYNOPSIS
    Creates a clean Generation 2 VM that boots from the network. Run on the Hyper-V host.
.DESCRIPTION
    Connects the VM to the same switch and VLAN as the WDS server, because PXE starts with
    a broadcast that does not leave the switch.
.EXAMPLE
    .\New-PxeTestVM.ps1 -Name PXE01 -VMRoot D:\HyperV -WhatIf
    .\New-PxeTestVM.ps1 -Name PXE02 -VMRoot D:\HyperV -EnableTpm
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9-]{1,15}$')][string]$Name,
    [Parameter(Mandatory)][ValidateScript({ Test-Path $_ })][string]$VMRoot,
    [string]$WdsVMName = 'DC01',
    [ValidateRange(2, 16)][int]$MemoryGB = 4,
    [ValidateRange(32, 200)][int]$DiskGB = 64,
    # Windows 11 requires TPM 2.0.
    [switch]$EnableTpm
)

$ErrorActionPreference = 'Stop'
if (Get-VM -Name $Name -ErrorAction SilentlyContinue) { throw "VM $Name already exists." }

$wdsNics = @(Get-VMNetworkAdapter -VMName $WdsVMName | Where-Object SwitchName)
if (-not $wdsNics) { throw "$WdsVMName is not connected to any switch." }
if ($wdsNics.Count -gt 1) { Write-Warning "$WdsVMName has $($wdsNics.Count) adapters. Using switch '$($wdsNics[0].SwitchName)'." }
$switch = Get-VMSwitch -Name $wdsNics[0].SwitchName

if ($switch.Name -eq 'Default Switch') {
    throw "'Default Switch' has its own built-in DHCP that competes with DC01. Move $WdsVMName to an Internal switch first."
}
if ("$($switch.SwitchType)" -eq 'External') {
    Write-Warning 'External switch: the home router also answers DHCP. An Internal switch is safer for PXE.'
}

if (-not $PSCmdlet.ShouldProcess($Name, "Create Gen 2 PXE VM on switch '$($switch.Name)'")) { return }

$vhd = Join-Path (Join-Path $VMRoot $Name) "$Name-os.vhdx"
New-VM -Name $Name -Generation 2 -Path $VMRoot -MemoryStartupBytes ($MemoryGB * 1GB) `
    -NewVHDPath $vhd -NewVHDSizeBytes ($DiskGB * 1GB) -SwitchName $switch.Name | Out-Null

# Fixed memory: WinPE is unpacked into RAM, and a small dynamic start value can break it.
Set-VMMemory -VMName $Name -DynamicMemoryEnabled $false
Set-VMProcessor -VMName $Name -Count 2
Set-VM -Name $Name -AutomaticCheckpointsEnabled $false

if ($EnableTpm) {
    # A local key protector is enough for a lab. The VM then starts only on this host.
    Set-VMKeyProtector -VMName $Name -NewLocalKeyProtector
    Enable-VMTPM -VMName $Name
}

$vlan = Get-VMNetworkAdapterVlan -VMNetworkAdapter $wdsNics[0]
if ("$($vlan.OperationMode)" -eq 'Access') {
    Set-VMNetworkAdapterVlan -VMName $Name -Access -VlanId $vlan.AccessVlanId
}

# Disk first, network second. The empty disk is skipped, so the first start uses PXE.
# After installation the disk is bootable, so the VM does not loop back into PXE.
$disk = Get-VMHardDiskDrive -VMName $Name
$nic = Get-VMNetworkAdapter -VMName $Name
Set-VMFirmware -VMName $Name -EnableSecureBoot On -SecureBootTemplate MicrosoftWindows -BootOrder $disk, $nic

Get-VM -Name $Name | Select-Object Name, State, Generation, @{ n = 'Switch'; e = { $switch.Name } }
Write-Host "Next: vmconnect localhost $Name ; Start-VM $Name ; press Enter when asked to continue network boot."
