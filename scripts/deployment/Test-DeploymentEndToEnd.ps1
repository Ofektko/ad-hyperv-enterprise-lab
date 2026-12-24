#Requires -RunAsAdministrator
#Requires -Modules Hyper-V
<#
.SYNOPSIS
    Runs the final test: Windows 10 and Windows 11 installed over PXE and joined to the domain. Run on the Hyper-V host.
.DESCRIPTION
    Asks for the domain administrator once, then:
    1. Runs Set-MdtJoinAtEnd.ps1, which moves the domain join to the end of the installation.
    2. Creates one VM for each Windows version and starts it.
    3. Saves a picture of each VM screen whenever it changes, until the end of the test.
    4. Checks in Active Directory that each new computer is in the OU and that LAPS has set its password.
       Only the LAPS expiration time is read. The password itself is never read or saved.
    The person only answers the MDT wizard in each VM and clicks Finish at the end.
    Enhanced Session is turned off on the host during the test and restored at the end. It works like RDP: it asks for
    a password and locks the VM's own screen, so it could hide whether the automatic logon works.
.EXAMPLE
    C:\Pxe\Test-DeploymentEndToEnd.ps1
.EXAMPLE
    C:\Pxe\Test-DeploymentEndToEnd.ps1 -Windows11VM W11-04
    Tests Windows 11 only.
#>
[CmdletBinding()]
param(
    [string]$DcVMName = 'DC01.lab.local',
    # With no names, one VM of each version is tested.
    [string[]]$Windows11VM,
    [string[]]$Windows10VM,
    [string]$OUName = 'Workstations',
    [string]$OutputFolder = 'C:\Pxe\final-test',
    [ValidateRange(10, 240)][int]$TimeoutMinutes = 120
)

$ErrorActionPreference = 'Stop'
# Windows 11 needs a TPM, Windows 10 does not.
if (-not $Windows11VM -and -not $Windows10VM) { $Windows11VM = 'W11-03'; $Windows10VM = 'W10-03' }
$tests = @($Windows11VM | Where-Object { $_ } | ForEach-Object { @{ VM = $_; Tpm = $true } }) +
    @($Windows10VM | Where-Object { $_ } | ForEach-Object { @{ VM = $_; Tpm = $false } })
foreach ($t in $tests) { if (Get-VM -Name $t.VM -ErrorAction SilentlyContinue) { throw "VM $($t.VM) already exists. Nothing was changed." } }

$credential = Get-Credential -Message "Administrator of $DcVMName (DOMAIN\user)"
& (Join-Path $PSScriptRoot 'Set-MdtJoinAtEnd.ps1') -VMName $DcVMName -Credential $credential

New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null
$report = Join-Path $OutputFolder 'report.txt'
function Write-Report([string]$Text) {
    $line = "$(Get-Date -Format 'HH:mm:ss')  $Text"
    Write-Host $line
    Add-Content -Path $report -Value $line -Encoding UTF8
}

Add-Type -AssemblyName System.Drawing
$ns = 'root\virtualization\v2'
$service = Get-WmiObject -Namespace $ns -Class Msvm_VirtualSystemManagementService

function Get-VMScreen([string]$VMName) {
    # Returns the screen as raw RGB565 bytes (2 bytes for each pixel), or nothing when there is no picture.
    $vm = Get-WmiObject -Namespace $ns -Class Msvm_ComputerSystem -Filter "ElementName='$VMName'"
    $video = @($vm.GetRelated('Msvm_VideoHead'))[0]
    if (-not $video -or -not $video.CurrentHorizontalResolution) { return }
    $width = [int]$video.CurrentHorizontalResolution
    $height = [int]$video.CurrentVerticalResolution
    $bytes = $service.GetVirtualSystemThumbnailImage($vm, $width, $height).ImageData
    if ($bytes) { @{ Width = $width; Height = $height; Bytes = [byte[]]$bytes } }
}

function Test-ScreenChanged($Old, $New) {
    if (-not $Old -or $Old.Bytes.Length -ne $New.Bytes.Length) { return $true }
    # Compares about 4,000 points. Less than 1% is only a blinking cursor or a clock.
    $step = [Math]::Max(1, [int]($New.Bytes.Length / 4000))
    $different = 0
    for ($i = 0; $i -lt $New.Bytes.Length; $i += $step) { if ($Old.Bytes[$i] -ne $New.Bytes[$i]) { $different++ } }
    $different -gt 40
}

function Save-Screen($Screen, [string]$Path) {
    $format = [Drawing.Imaging.PixelFormat]::Format16bppRgb565
    $bitmap = New-Object Drawing.Bitmap($Screen.Width, $Screen.Height, $format)
    try {
        $area = New-Object Drawing.Rectangle(0, 0, $Screen.Width, $Screen.Height)
        $data = $bitmap.LockBits($area, [Drawing.Imaging.ImageLockMode]::WriteOnly, $format)
        $length = [Math]::Min($Screen.Bytes.Length, $data.Stride * $data.Height)
        [Runtime.InteropServices.Marshal]::Copy($Screen.Bytes, 0, $data.Scan0, $length)
        $bitmap.UnlockBits($data)
        $bitmap.Save($Path, [Drawing.Imaging.ImageFormat]::Png)
    } finally { $bitmap.Dispose() }
}

# Runs on the domain controller: lists the computers that were created in the OU since the test started.
$query = {
    param($OUName, $MinutesAgo)
    $ou = "OU=$OUName,$((Get-ADDomain).DistinguishedName)"
    $since = (Get-Date).AddMinutes(-$MinutesAgo)
    $schema = (Get-ADRootDSE).schemaNamingContext
    # Old LAPS and Windows LAPS keep the expiration time in different attributes.
    $laps = @('ms-Mcs-AdmPwdExpirationTime', 'msLAPS-PasswordExpirationTime' | Where-Object {
            Get-ADObject -SearchBase $schema -LDAPFilter "(lDAPDisplayName=$_)" })
    Get-ADComputer -SearchBase $ou -Filter * -Properties (@('whenCreated', 'OperatingSystem') + $laps) |
        Where-Object { $_.whenCreated -ge $since } | ForEach-Object {
            $computer = $_
            [pscustomobject]@{
                Name = $computer.Name; DN = $computer.DistinguishedName; OS = $computer.OperatingSystem
                Laps = @($laps | Where-Object { $computer.$_ }) -join ','
            }
        }
}

$start = Get-Date
$enhanced = (Get-VMHost).EnableEnhancedSessionMode
$session = $null
try {
    Set-VMHost -EnableEnhancedSessionMode $false
    foreach ($t in $tests) {
        & (Join-Path $PSScriptRoot 'New-PxeTestVM.ps1') -Name $t.VM -VMRoot (Get-VMHost).VirtualMachinePath -WdsVMName $DcVMName -EnableTpm:$t.Tpm | Out-Null
        Start-Process vmconnect.exe -ArgumentList 'localhost', $t.VM
        Start-VM -Name $t.VM
        Write-Report "$($t.VM) created and started"
    }
    Write-Host 'Now answer the MDT wizard in every VM window. Leave this window open.' -ForegroundColor Yellow

    $last = @{}
    $count = 0
    $reported = @{}
    $finishedAt = $null
    $nextCheck = Get-Date
    while ((Get-Date) -lt $start.AddMinutes($TimeoutMinutes)) {
        foreach ($t in $tests) {
            try {
                $screen = Get-VMScreen $t.VM
                if ($screen -and (Test-ScreenChanged $last[$t.VM] $screen)) {
                    $count++
                    Save-Screen $screen (Join-Path $OutputFolder ('{0:d3}-{1}-{2:HHmmss}.png' -f $count, $t.VM, (Get-Date)))
                    $last[$t.VM] = $screen
                }
            } catch { Write-Verbose "No picture of $($t.VM): $($_.Exception.Message)" }
        }

        if ((Get-Date) -ge $nextCheck) {
            $nextCheck = (Get-Date).AddSeconds(30)
            try {
                if (-not $session -or $session.State -ne 'Opened') { $session = New-PSSession -VMName $DcVMName -Credential $credential }
                $minutes = [int]((Get-Date) - $start).TotalMinutes + 1
                $computers = @(Invoke-Command -Session $session -ScriptBlock $query -ArgumentList $OUName, $minutes)
                foreach ($c in $computers) {
                    $state = "$($c.DN) | $($c.OS) | LAPS: $(if ($c.Laps) { "password set ($($c.Laps))" } else { 'not yet' })"
                    if ($reported[$c.Name] -ne $state) { Write-Report $state; $reported[$c.Name] = $state }
                }
                if (-not $finishedAt -and @($computers | Where-Object Laps).Count -ge $tests.Count) { $finishedAt = Get-Date }
            } catch { Write-Report "Check on $DcVMName failed: $($_.Exception.Message)" }
        }
        # Two more minutes of pictures after all computers are ready, to catch the logon screen.
        if ($finishedAt -and (Get-Date) -gt $finishedAt.AddMinutes(2)) { break }
        Start-Sleep -Seconds 5
    }
} finally {
    Set-VMHost -EnableEnhancedSessionMode $enhanced
    if ($session) { Remove-PSSession $session }
}

if ($finishedAt) { Write-Report "RESULT: OK, all $($tests.Count) computers joined the domain and LAPS manages them. Pictures: $count" }
else { Write-Report "RESULT: NOT FINISHED after $TimeoutMinutes minutes. Pictures: $count" }
