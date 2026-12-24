#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Makes MDT use the bcdboot version that matches the Windows 10 image. Run on DC01.
.DESCRIPTION
    A Windows 11 24H2 ADK puts a new bcdboot in the deployment share. It fails with error 193 on a
    Windows 10 image. This script takes bcdboot.exe and its two DLLs from the Windows 10 install.wim
    (opened read-only) and puts them in Tools\x64. Existing files are kept next to them as *.adk-backup.
    "Update Deployment Share" can bring the ADK version back: run this script again after it.
.EXAMPLE
    C:\Pxe\Repair-MdtBcdBoot.ps1 -WhatIf
    C:\Pxe\Repair-MdtBcdBoot.ps1
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$DeploymentShare = 'C:\DeploymentShare',
    [string]$MountFolder = 'C:\Pxe\wim-mount'
)

$ErrorActionPreference = 'Stop'
$tools = Join-Path $DeploymentShare 'Tools\x64'
if (-not (Test-Path (Join-Path $tools 'bcdboot.exe'))) { throw "bcdboot.exe not found in $tools. Check -DeploymentShare." }

'--- Free disk space ---'
Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object { '{0} {1} GB free of {2} GB' -f $_.DeviceID, [math]::Round($_.FreeSpace / 1GB, 1), [math]::Round($_.Size / 1GB, 1) }

'--- Operating systems in MDT ---'
$images = @()
foreach ($wim in @(Get-ChildItem (Join-Path $DeploymentShare 'Operating Systems') -Filter 'install.wim' -Recurse)) {
    $info = Get-WindowsImage -ImagePath $wim.FullName -Index 1
    $images += [pscustomobject]@{ Path = $wim.FullName; Name = $info.ImageName; Build = ([version]"$($info.Version)").Build }
    '{0} (build {1})' -f $info.ImageName, ([version]"$($info.Version)").Build
}
# Windows 10 versions 2004 to 22H2 share builds 19041-19045.
$source = $images | Where-Object { $_.Build -ge 19041 -and $_.Build -le 19045 } | Select-Object -First 1
if (-not $source) { throw 'No Windows 10 2004-22H2 image found in the deployment share.' }

'--- bcdboot ---'
"Before: $((Get-Item (Join-Path $tools 'bcdboot.exe')).VersionInfo.ProductVersion)"
if (-not $PSCmdlet.ShouldProcess($tools, "Replace bcdboot with the version from '$($source.Name)'")) { return }

New-Item -ItemType Directory -Path $MountFolder -Force | Out-Null
Mount-WindowsImage -ImagePath $source.Path -Index 1 -Path $MountFolder -ReadOnly | Out-Null
try {
    # The DLLs must come along: bcdboot from one version does not work with DLLs from another.
    $files = 'bcdboot.exe', 'bcd.dll', 'bcdsrv.dll'
    foreach ($file in $files) {
        if (-not (Test-Path (Join-Path $MountFolder "Windows\System32\$file"))) { throw "$file is missing in the image. Nothing was changed." }
    }
    $firstRun = -not (Test-Path (Join-Path $tools 'bcdboot.exe.adk-backup'))
    foreach ($file in $files) {
        $target = Join-Path $tools $file
        # Back up on the first run only, so a second run does not save our own files as the original.
        if ($firstRun -and (Test-Path $target)) { Copy-Item $target "$target.adk-backup" }
        Copy-Item (Join-Path $MountFolder "Windows\System32\$file") $target -Force
    }
} finally {
    Dismount-WindowsImage -Path $MountFolder -Discard | Out-Null
}
"After:  $((Get-Item (Join-Path $tools 'bcdboot.exe')).VersionInfo.ProductVersion)"
'RESULT: OK'
