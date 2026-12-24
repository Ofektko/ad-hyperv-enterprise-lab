#Requires -RunAsAdministrator
#Requires -Modules Hyper-V
<#
.SYNOPSIS
    Moves the domain join to the very end of the MDT task sequences. Run on the Hyper-V host.
.DESCRIPTION
    Why: MDT resumes after a reboot by logging on as the local Administrator. LAPS changes that password right
    after the computer joins the domain, so the automatic logon fails. Joining as the last step, without a reboot
    in the middle, lets MDT finish first. LAPS is not changed and takes over after the final reboot.

    Through PowerShell Direct, on the domain controller, the script:
    1. Writes Z-JoinDomainAtEnd.wsf to the deployment share. It joins the domain and does not reboot.
    2. In each task sequence: disables the built-in join step ("Recover From Domain") and adds the new step at the end of State Restore.
    3. In each Unattend.xml: removes the join done by Windows Setup, and stops Windows 11 from encrypting the
       disk by itself (that caused the error "Enable BDE Protectors 0x80310007").
    4. Sets FinishAction=REBOOT, so the computer restarts after the MDT summary.
    Every task sequence file is backed up before it changes. Running the script again changes nothing.
.EXAMPLE
    C:\Pxe\Set-MdtJoinAtEnd.ps1
#>
[CmdletBinding()]
param(
    [string]$VMName = 'DC01.lab.local',
    [ValidatePattern('^[A-Za-z0-9_-]+$')][string[]]$TaskSequenceID = @('WIN10-PRO', 'WIN11-PRO'),
    [string]$DeploymentShare = 'C:\DeploymentShare',
    [pscredential]$Credential
)

$ErrorActionPreference = 'Stop'
if (-not $Credential) { $Credential = Get-Credential -Message "Administrator of $VMName (DOMAIN\user)" }
$session = New-PSSession -VMName $VMName -Credential $Credential

$remote = {
    param([string[]]$TaskSequenceID, $DeploymentShare)
    $ErrorActionPreference = 'Stop'
    $stepName = 'Join Domain at end'
    $stamp = Get-Date -Format yyyyMMdd-HHmmss

    function Open-Xml($Path) {
        $xml = New-Object Xml
        $xml.PreserveWhitespace = $true
        $xml.Load($Path)
        $xml
    }

    # --- Check everything first, so that a missing file or step stops the script before any change. ---
    $plan = foreach ($id in $TaskSequenceID) {
        $folder = Join-Path $DeploymentShare "Control\$id"
        $ts = Open-Xml (Join-Path $folder 'ts.xml')
        # The join step is found by the script it runs. Its display name differs between templates, even in upper and lower case.
        $steps = @($ts.SelectNodes("//*[local-name()='step']"))
        $recover = @($steps | Where-Object {
                $_.GetAttribute('type') -eq 'BDD_RecoverDomainJoin' -or $_.InnerText -match 'ZTIDomainJoin' -or $_.GetAttribute('name') -match '^Recover.*Domain' })
        $group = @($ts.SelectNodes("//*[local-name()='group']")) | Where-Object { $_.GetAttribute('name') -eq 'State Restore' } | Select-Object -First 1
        if (-not $group -or -not $recover) {
            $names = $ts.SelectNodes("//*[local-name()='group' or local-name()='step']") | ForEach-Object { "$($_.LocalName): $($_.GetAttribute('name')) [$($_.GetAttribute('type'))]" }
            throw "$id\ts.xml: State Restore group found: $([bool]$group), domain join step found: $([bool]$recover). Nothing was changed. The file has:`n$($names -join "`n")"
        }
        $unattend = Open-Xml (Join-Path $folder 'Unattend.xml')
        $deploy = $unattend.SelectSingleNode("//*[local-name()='settings' and @pass='specialize']/*[local-name()='component' and @name='Microsoft-Windows-Deployment']/*[local-name()='RunSynchronous']")
        if (-not $deploy) { throw "$id\Unattend.xml has no RunSynchronous list in the specialize pass." }
        @{ ID = $id; Folder = $folder; Ts = $ts; Group = $group; Recover = $recover; Unattend = $unattend; Deploy = $deploy }
    }
    $ini = Join-Path $DeploymentShare 'Control\CustomSettings.ini'
    $reader = New-Object IO.StreamReader($ini, [Text.Encoding]::Default, $true)
    $content = $reader.ReadToEnd()
    $encoding = $reader.CurrentEncoding
    $reader.Close()
    if ($content -notmatch '(?m)^\s*\[Default\]') { throw "[Default] was not found in $ini." }

    # --- 1. The join script. It reads the same settings that Set-MdtDomainJoin.ps1 wrote. ---
    # No CDATA here: Windows Script Host reads it as script text, because the file has no <?xml?> line.
    $wsf = @'
<job id="Z-JoinDomainAtEnd">
  <script language="VBScript" src="ZTIUtility.vbs"/>
  <script language="VBScript">
    ' Joins the domain without a reboot. oEnvironment and oLogging come from ZTIUtility.vbs.
    WScript.Quit JoinDomainNow()

    Function JoinDomainNow()
      Dim oService, oSystem, iCode
      iCode = 1
      Set oService = GetObject("winmgmts:{impersonationLevel=impersonate,authenticationLevel=pktPrivacy}!\\.\root\cimv2")
      For Each oSystem In oService.InstancesOf("Win32_ComputerSystem")
        ' 3 = join a domain (1) and create the computer account (2).
        iCode = oSystem.JoinDomainOrWorkgroup(oEnvironment.Item("JoinDomain"), _
          oEnvironment.Item("DomainAdminPassword"), _
          oEnvironment.Item("DomainAdminDomain") & "\" & oEnvironment.Item("DomainAdmin"), _
          oEnvironment.Item("MachineObjectOU"), 3)
      Next
      oLogging.CreateEntry "Join domain " & oEnvironment.Item("JoinDomain") & " returned " & iCode, LogTypeInfo
      WScript.Echo "Join domain returned " & iCode
      JoinDomainNow = iCode
    End Function
  </script>
</job>
'@
    [IO.File]::WriteAllText((Join-Path $DeploymentShare 'Scripts\Z-JoinDomainAtEnd.wsf'), $wsf, [Text.Encoding]::ASCII)
    'Script:  Scripts\Z-JoinDomainAtEnd.wsf written'

    foreach ($item in $plan) {
        $changed = $false
        # --- 2. Task sequence ---
        foreach ($join in $item.Recover) { $join.SetAttribute('disable', 'true') }
        if (-not $item.Ts.SelectSingleNode("//*[local-name()='step' and @name='$stepName']")) {
            $step = $item.Ts.CreateElement('step', $item.Group.NamespaceURI)
            foreach ($pair in @{ type = 'SMS_TaskSequence_RunCommandLineAction'; name = $stepName; description = ''
                    disable = 'false'; continueOnError = 'false'; successCodeList = '0 3010'; startIn = '' }.GetEnumerator()) {
                $step.SetAttribute($pair.Key, $pair.Value)
            }
            $action = $item.Ts.CreateElement('action', $item.Group.NamespaceURI)
            $action.InnerText = 'cscript.exe "%SCRIPTROOT%\Z-JoinDomainAtEnd.wsf"'
            [void]$step.AppendChild($action)
            [void]$item.Group.AppendChild($step)
        }

        # --- 3. Unattend.xml ---
        $unattend = $item.Unattend
        foreach ($node in @($unattend.SelectNodes("//*[local-name()='component' and @name='Microsoft-Windows-UnattendedJoin']"))) {
            [void]$node.ParentNode.RemoveChild($node)
        }
        if ($item.Deploy.InnerText -notmatch 'PreventDeviceEncryption') {
            $ns = $unattend.DocumentElement.NamespaceURI
            $wcm = 'http://schemas.microsoft.com/WMIConfig/2002/State'
            $orders = $item.Deploy.SelectNodes("*/*[local-name()='Order']") | ForEach-Object { [int]$_.InnerText }
            $next = 1 + ($orders | Measure-Object -Maximum).Maximum
            $command = $unattend.CreateElement('RunSynchronousCommand', $ns)
            $attribute = $unattend.CreateAttribute('wcm', 'action', $wcm)
            $attribute.Value = 'add'
            [void]$command.Attributes.Append($attribute)
            foreach ($pair in @(
                    @('Description', 'No automatic disk encryption'), @('Order', "$next"),
                    @('Path', 'reg add HKLM\SYSTEM\CurrentControlSet\Control\BitLocker /v PreventDeviceEncryption /t REG_DWORD /d 1 /f'))) {
                $child = $unattend.CreateElement($pair[0], $ns)
                $child.InnerText = $pair[1]
                [void]$command.AppendChild($child)
            }
            [void]$item.Deploy.AppendChild($command)
        }

        foreach ($file in @{ Name = 'ts.xml'; Xml = $item.Ts }, @{ Name = 'Unattend.xml'; Xml = $unattend }) {
            $path = Join-Path $item.Folder $file.Name
            if ((Open-Xml $path).OuterXml -eq $file.Xml.OuterXml) { continue }
            Copy-Item $path "$path.$stamp.bak"
            $file.Xml.Save($path)
            $changed = $true
        }
        "$($item.ID): $(if ($changed) { 'updated (backups next to the files)' } else { 'already up to date' })"
    }

    # --- 4. CustomSettings.ini ---
    # No backup here: the file holds the join password, and one extra copy of it is one too many.
    if ($content -notmatch '(?m)^\s*FinishAction\s*=') {
        $content = ([regex]'(?m)^([ \t]*\[Default\][^\r\n]*)').Replace($content, "`$1`r`nFinishAction=REBOOT", 1)
        [IO.File]::WriteAllText($ini, $content, $encoding)
    }
    'Rules:   FinishAction is set'
}

try {
    Invoke-Command -Session $session -ScriptBlock $remote -ArgumentList $TaskSequenceID, $DeploymentShare
    Write-Host 'RESULT: OK' -ForegroundColor Green
} finally {
    Remove-PSSession $session
}
