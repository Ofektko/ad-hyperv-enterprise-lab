#Requires -RunAsAdministrator
#Requires -Modules Hyper-V
<#
.SYNOPSIS
    Makes every MDT installation join the domain by itself. Run on the Hyper-V host.
.DESCRIPTION
    Connects to the domain controller with PowerShell Direct and does three things there:
    1. Creates an OU for the new computers, if it is missing.
    2. Creates a service account that may only join computers to that OU. It is not an administrator.
    3. Writes the join settings to MDT's CustomSettings.ini, after making a backup of it.
    The password is random, is created inside the VM and is never shown. MDT needs it as plain text in
    CustomSettings.ini, so that file must never reach Git. Running the script again replaces the password.
.EXAMPLE
    C:\Pxe\Set-MdtDomainJoin.ps1
#>
[CmdletBinding()]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '',
    Justification = 'The password is random and is generated on the server. MDT needs it as plain text.')]
param(
    [string]$VMName = 'DC01.lab.local',
    [ValidatePattern('^[A-Za-z0-9 _-]+$')][string]$OUName = 'Workstations',
    [ValidatePattern('^[A-Za-z0-9-]{1,20}$')][string]$AccountName = 'svc-mdt-join',
    [string]$DeploymentShare = 'C:\DeploymentShare'
)

$ErrorActionPreference = 'Stop'
$session = New-PSSession -VMName $VMName -Credential (Get-Credential -Message "Administrator of $VMName (DOMAIN\user)")

$remote = {
    param($OUName, $AccountName, $DeploymentShare)
    $ErrorActionPreference = 'Stop'
    $ini = Join-Path $DeploymentShare 'Control\CustomSettings.ini'
    if (-not (Test-Path $ini)) { throw "$ini was not found." }
    $domain = Get-ADDomain

    # --- 1. OU ---
    $ouDN = "OU=$OUName,$($domain.DistinguishedName)"
    if (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$ouDN'") { "OU exists:       $ouDN" }
    else { New-ADOrganizationalUnit -Name $OUName -Path $domain.DistinguishedName; "OU created:      $ouDN" }

    # --- 2. Account ---
    # Letters and digits only, because MDT copies the value into INI and XML files. 32 characters give over 180 bits.
    $chars = [char[]]'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    do {
        $password = -join (1..32 | ForEach-Object {
                # Values of 228 and up are skipped, so that every one of the 57 characters is equally likely.
                $byte = New-Object byte[] 1
                do { $rng.GetBytes($byte) } while ($byte[0] -ge 228)
                $chars[$byte[0] % 57]
            })
    } until ($password -cmatch '[A-Z]' -and $password -cmatch '[a-z]' -and $password -match '\d')
    $secure = ConvertTo-SecureString $password -AsPlainText -Force

    $user = Get-ADUser -Filter "SamAccountName -eq '$AccountName'" -Properties MemberOf
    if ($user) {
        if ($user.MemberOf) { throw "$AccountName already exists and belongs to other groups. Choose another -AccountName." }
        Set-ADAccountPassword -Identity $user -Reset -NewPassword $secure
        "Account exists:  $AccountName (password replaced)"
    } else {
        New-ADUser -Name $AccountName -SamAccountName $AccountName -UserPrincipalName "$AccountName@$($domain.DNSRoot)" `
            -AccountPassword $secure -Enabled $true -PasswordNeverExpires $true -CannotChangePassword $true `
            -Description 'MDT: joins computers to the Workstations OU only'
        "Account created: $AccountName"
    }

    # --- Permissions ---
    # CC = create child. /I:S puts the other rights on the computer objects inside the OU, not on the OU itself.
    $who = "$($domain.NetBIOSName)\$AccountName"
    $grants = @(
        @{ Scope = '/I:T'; Right = "${who}:CC;computer" }
        @{ Scope = '/I:S'; Right = "${who}:CA;Reset Password;computer" }
        @{ Scope = '/I:S'; Right = "${who}:RPWP;Account Restrictions;computer" }
        @{ Scope = '/I:S'; Right = "${who}:WS;Validated write to DNS host name;computer" }
        @{ Scope = '/I:S'; Right = "${who}:WS;Validated write to service principal name;computer" }
    )
    foreach ($g in $grants) {
        $text = & dsacls.exe $ouDN $g.Scope /G $g.Right
        if ($LASTEXITCODE -ne 0) { throw "dsacls failed for '$($g.Right)': $($text | Select-Object -Last 2)" }
    }
    "Permissions:     join computers to $OUName only"

    # --- 3. CustomSettings.ini ---
    $reader = New-Object IO.StreamReader($ini, [Text.Encoding]::Default, $true)
    $content = $reader.ReadToEnd()
    $encoding = $reader.CurrentEncoding
    $reader.Close()
    $settings = [ordered]@{
        JoinDomain           = $domain.DNSRoot
        DomainAdmin          = $AccountName
        DomainAdminDomain    = $domain.DNSRoot
        DomainAdminPassword  = $password
        MachineObjectOU      = $ouDN
        SkipDomainMembership = 'YES'
    }
    $section = ''
    $done = $false
    $lines = foreach ($line in ($content.TrimEnd() -split '\r?\n')) {
        if ($line -match '^\s*\[(.+?)\]') { $section = $Matches[1] }
        # Old values of these settings are dropped from [Default], so that no line appears twice.
        elseif ($section -eq 'Default' -and $line -match '^\s*([^=;\s]+)\s*=' -and ($settings.Contains($Matches[1]) -or $Matches[1] -eq 'JoinWorkgroup')) { continue }
        $line
        if (-not $done -and $line -match '^\s*\[Default\]') {
            $settings.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }
            $done = $true
        }
    }
    if (-not $done) { throw "[Default] was not found in $ini. The file was not changed." }
    Copy-Item $ini "$ini.$(Get-Date -Format yyyyMMdd-HHmmss).bak"
    [IO.File]::WriteAllText($ini, (($lines -join "`r`n") + "`r`n"), $encoding)
    'MDT rules:       updated, backup is next to the file'
    '--- CustomSettings.ini now (passwords hidden) ---'
    $lines -replace '^(\s*[^=]*Password\s*=).*', '$1********'

    # --- Checks ---
    '--- Checks ---'
    # A client finds the domain through DNS, so DHCP must hand out this server as the DNS server.
    $myIPs = (Get-NetIPAddress -AddressFamily IPv4).IPAddress
    $dns = @(Get-DhcpServerv4OptionValue -OptionId 6 -ErrorAction SilentlyContinue) +
        @(Get-DhcpServerv4Scope | ForEach-Object { Get-DhcpServerv4OptionValue -ScopeId $_.ScopeId -OptionId 6 -ErrorAction SilentlyContinue })
    if ($dns | Where-Object { $_.Value | Where-Object { $_ -in $myIPs } }) { 'DNS from DHCP:   OK' } else { 'DNS from DHCP:   PROBLEM, option 006 does not point to this server' }
    '--- Windows versions in MDT ---'
    $osFile = Join-Path $DeploymentShare 'Control\OperatingSystems.xml'
    if (Test-Path $osFile) { ([xml](Get-Content $osFile)).oss.os | ForEach-Object { "$($_.Name)  [$($_.Platform)]" } }
    '--- Task sequences ---'
    $tsFile = Join-Path $DeploymentShare 'Control\TaskSequences.xml'
    if (Test-Path $tsFile) { ([xml](Get-Content $tsFile)).tss.ts | ForEach-Object { "$($_.ID)  $($_.Name)" } }
    '--- bcdboot used by MDT ---'
    "$((Get-Item (Join-Path $DeploymentShare 'Tools\x64\bcdboot.exe') -ErrorAction SilentlyContinue).VersionInfo.ProductVersion)"
}

try {
    Invoke-Command -Session $session -ScriptBlock $remote -ArgumentList $OUName, $AccountName, $DeploymentShare
    Write-Host 'RESULT: OK' -ForegroundColor Green
} finally {
    Remove-PSSession $session
}
