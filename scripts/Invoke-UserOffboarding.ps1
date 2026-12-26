<#
.SYNOPSIS
    Offboards Active Directory users: disable, strip access, quarantine and audit.

.DESCRIPTION
    For each user:
      1. Records current group memberships (for audit / possible rehire).
      2. Disables the account and resets the password to a random value.
      3. Removes all group memberships except the primary group (Domain Users).
      4. Stamps the Description with date, operator and ticket reference.
      5. Moves the account to the Disabled Users OU.
      6. Appends every action to a CSV audit log.

    The account is NOT deleted - it stays in the quarantine OU for the retention period.
    Supports -WhatIf.

.PARAMETER SamAccountName
    One or more accounts to offboard. Accepts pipeline input.

.PARAMETER DisabledOU
    Distinguished name of the quarantine OU.

.PARAMETER Ticket
    Change / ticket reference recorded on the account and in the log.

.PARAMETER AuditLogPath
    CSV audit log (appended).

.EXAMPLE
    .\Invoke-UserOffboarding.ps1 -SamAccountName mmizrahi -Ticket INC-1042 -WhatIf

.EXAMPLE
    Import-Csv .\leavers.csv | Select-Object -ExpandProperty SamAccountName |
        .\Invoke-UserOffboarding.ps1 -Ticket CHG-2001
#>
[CmdletBinding(SupportsShouldProcess)]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '',
    Justification = 'The password is random, is generated in memory and is never stored or shown.')]
param (
    [Parameter(Mandatory, ValueFromPipeline)]
    [string[]]$SamAccountName,

    [Parameter(Mandatory)]
    [string]$Ticket,

    [string]$DisabledOU = "OU=Disabled-Users,DC=lab,DC=local",
    [string]$AuditLogPath = "$PSScriptRoot\..\Logs\Offboarding.csv"
)

begin {
    Import-Module ActiveDirectory -ErrorAction Stop

    if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$DisabledOU'" -ErrorAction SilentlyContinue)) {
        throw "Quarantine OU '$DisabledOU' does not exist."
    }
    $LogDir = Split-Path $AuditLogPath -Parent
    if (-not (Test-Path $LogDir)) { New-Item -Path $LogDir -ItemType Directory -Force | Out-Null }

    $Operator = "$env:USERDOMAIN\$env:USERNAME"
    $Date     = Get-Date -Format "yyyy-MM-dd"

    function New-RandomSecret {
        $Bytes = New-Object byte[] 24
        [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($Bytes)
        [Convert]::ToBase64String($Bytes) + "aA1!"
    }
}

process {
    foreach ($Sam in $SamAccountName) {
        # Get-ADUser -Identity throws a terminating error that -ErrorAction does not suppress.
        # Without this catch, $User would keep the previous user and a mistyped name would be
        # logged as offboarded while the real account stays active.
        try {
            $User = Get-ADUser -Identity $Sam -Properties MemberOf, Description, Enabled -ErrorAction Stop
        }
        catch {
            Write-Warning "$Sam - lookup failed, skipped: $($_.Exception.Message)"
            continue
        }

        if (-not $PSCmdlet.ShouldProcess($Sam, "Disable, remove $($User.MemberOf.Count) group(s), move to $DisabledOU")) {
            continue
        }

        $Groups = $User.MemberOf | ForEach-Object { (Get-ADGroup $_).Name }

        try {
            # 1. Disable + scramble password
            Disable-ADAccount -Identity $User
            Set-ADAccountPassword -Identity $User -Reset `
                -NewPassword (ConvertTo-SecureString (New-RandomSecret) -AsPlainText -Force)

            # 2. Strip group memberships (primary group is not in MemberOf, so it stays)
            foreach ($GroupDn in $User.MemberOf) {
                Remove-ADGroupMember -Identity $GroupDn -Members $User -Confirm:$false
            }

            # 3. Audit stamp on the object
            Set-ADUser -Identity $User -Description "Disabled $Date by $Operator - $Ticket"

            # 4. Quarantine
            Move-ADObject -Identity $User.DistinguishedName -TargetPath $DisabledOU

            $Status = "Offboarded"
            Write-Host "[-] $Sam offboarded (removed from: $($Groups -join ', '))" -ForegroundColor Green
        }
        catch {
            $Status = "FAILED: $($_.Exception.Message)"
            Write-Warning "$Sam - $Status"
        }

        [PSCustomObject]@{
            Date           = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
            SamAccountName = $Sam
            Ticket         = $Ticket
            Operator       = $Operator
            RemovedGroups  = $Groups -join ';'
            Status         = $Status
        } | Export-Csv -Path $AuditLogPath -Append -NoTypeInformation
    }
}

end {
    Write-Host "Audit log: $AuditLogPath" -ForegroundColor Cyan
}
