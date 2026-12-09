<#
.SYNOPSIS
    Creates the lab OU hierarchy (idempotent - existing OUs are left untouched).

.EXAMPLE
    .\New-LabOUStructure.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param (
    [string[]]$OUNames = @(
        "Corporate-Users",
        "Disabled-Users",
        "Admin-Accounts",
        "Groups",
        "Servers",
        "Workstations",
        "Service-Accounts"
    )
)

Import-Module ActiveDirectory -ErrorAction Stop
$DomainDN = (Get-ADDomain).DistinguishedName

foreach ($Name in $OUNames) {
    $DN = "OU=$Name,$DomainDN"
    if (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$DN'" -ErrorAction SilentlyContinue) {
        Write-Host "[=] $DN already exists" -ForegroundColor DarkGray
    }
    elseif ($PSCmdlet.ShouldProcess($DN, "Create OU")) {
        New-ADOrganizationalUnit -Name $Name -Path $DomainDN -ProtectedFromAccidentalDeletion $true
        Write-Host "[+] Created $DN" -ForegroundColor Green
    }
}
