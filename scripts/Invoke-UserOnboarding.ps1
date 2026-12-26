<#
.SYNOPSIS
    Bulk user onboarding for Active Directory from a CSV file.

.DESCRIPTION
    For each row in the CSV (FirstName, LastName, Department, Title):
      1. Builds a standard SamAccountName (first initial + last name), resolving collisions (jdoe, jdoe2, ...).
      2. Creates the account in the target OU with a unique random initial password
         and "change password at next logon".
      3. Adds the user to the department security group (GG_<Department>).
      4. Creates a home folder and sets least-privilege NTFS permissions
         (inheritance disabled; Administrators + SYSTEM Full Control; the user Modify).
      5. Maps the home folder as the user's home drive.

    Idempotent: re-running for an existing user skips creation and re-verifies group membership and folder ACLs.
    Supports -WhatIf.

.PARAMETER CsvPath
    Path to the CSV file. Columns: FirstName, LastName, Department, Title.

.PARAMETER TargetOU
    Distinguished name of the OU for new accounts.

.PARAMETER HomeRoot
    Root path for home folders (local path on the file server, or UNC).

.PARAMETER HomeShareUnc
    UNC path of the home-folder root as users reach it, e.g. \\DC01\Shares\Homes.

.PARAMETER PasswordReportPath
    Optional. Writes SamAccountName + initial password to a CSV for secure hand-over.
    Delete the file after the passwords have been delivered.

.EXAMPLE
    .\Invoke-UserOnboarding.ps1 -CsvPath ..\data\NewUsers.csv -WhatIf

.EXAMPLE
    .\Invoke-UserOnboarding.ps1 -CsvPath ..\data\NewUsers.csv -PasswordReportPath C:\Secure\initial-passwords.csv
#>
[CmdletBinding(SupportsShouldProcess)]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '',
    Justification = 'The password is random, is generated in memory and must be changed at first logon.')]
param (
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path $_ -PathType Leaf })]
    [string]$CsvPath,

    [string]$TargetOU = "OU=Corporate-Users,DC=lab,DC=local",
    [string]$HomeRoot = "E:\Shares\Homes",
    [string]$HomeShareUnc = "\\DC01\Shares\Homes",
    [string]$HomeDrive = "H:",
    [string]$PasswordReportPath
)

Import-Module ActiveDirectory -ErrorAction Stop

$Domain  = Get-ADDomain
$UpnSuffix = $Domain.DNSRoot
$NetBios   = $Domain.NetBIOSName

function New-RandomPassword {
    # 16 chars, guaranteed upper/lower/digit/symbol - satisfies default AD complexity
    param ([int]$Length = 16)
    $Sets = @('ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '!@#$%^&*-_=+?')
    $Rng  = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $Bytes = New-Object byte[] $Length
    $Rng.GetBytes($Bytes)
    $All   = -join $Sets
    $Chars = for ($i = 0; $i -lt $Length; $i++) {
        $Set = if ($i -lt $Sets.Count) { $Sets[$i] } else { $All }
        $Set[$Bytes[$i] % $Set.Length]
    }
    # shuffle so the guaranteed classes are not always first
    -join ($Chars | Sort-Object { Get-Random })
}

function Get-UniqueSam {
    param ([string]$Base)
    $Candidate = $Base
    $n = 2
    while (Get-ADUser -Filter "SamAccountName -eq '$Candidate'" -ErrorAction SilentlyContinue) {
        $Candidate = "$Base$n"
        $n++
    }
    $Candidate
}

$Users  = Import-Csv -Path $CsvPath
$Report = New-Object System.Collections.Generic.List[object]

foreach ($User in $Users) {
    $FirstName  = $User.FirstName.Trim()
    $LastName   = $User.LastName.Trim()
    $Department = $User.Department.Trim()
    $Title      = $User.Title.Trim()
    $DisplayName = "$FirstName $LastName"
    $Group       = "GG_$Department"

    # Existing user = same display name in the target OU (re-run safety)
    $Existing = Get-ADUser -Filter "DisplayName -eq '$DisplayName'" -SearchBase $TargetOU -ErrorAction SilentlyContinue |
        Select-Object -First 1

    if ($Existing) {
        $Sam = $Existing.SamAccountName
        Write-Host "[=] $Sam already exists - verifying group and home folder" -ForegroundColor Yellow
        $Password = $null

        # Backfill the home drive mapping on accounts created before this script set it
        $Current = Get-ADUser $Sam -Properties HomeDirectory
        if (-not $Current.HomeDirectory -and $PSCmdlet.ShouldProcess($Sam, "Set home drive $HomeDrive -> $HomeShareUnc\$Sam")) {
            Set-ADUser -Identity $Sam -HomeDirectory "$HomeShareUnc\$Sam" -HomeDrive $HomeDrive
            Write-Host "    Home drive mapped: $HomeDrive -> $HomeShareUnc\$Sam" -ForegroundColor Green
        }
    }
    else {
        $Sam      = Get-UniqueSam -Base (($FirstName.Substring(0, 1) + $LastName).ToLower() -replace '[^a-z0-9]', '')
        $Password = New-RandomPassword

        if ($PSCmdlet.ShouldProcess($Sam, "Create AD user '$DisplayName' in $TargetOU")) {
            New-ADUser -Name $DisplayName `
                       -GivenName $FirstName `
                       -Surname $LastName `
                       -DisplayName $DisplayName `
                       -SamAccountName $Sam `
                       -UserPrincipalName "$Sam@$UpnSuffix" `
                       -AccountPassword (ConvertTo-SecureString $Password -AsPlainText -Force) `
                       -Path $TargetOU `
                       -Department $Department `
                       -Title $Title `
                       -HomeDirectory "$HomeShareUnc\$Sam" `
                       -HomeDrive $HomeDrive `
                       -Enabled $true `
                       -ChangePasswordAtLogon $true
            Write-Host "[+] Created $Sam ($DisplayName)" -ForegroundColor Green
        }
    }

    # --- Group membership ---
    if (-not (Get-ADGroup -Filter "Name -eq '$Group'" -ErrorAction SilentlyContinue)) {
        Write-Warning "Group $Group does not exist - skipping membership for $Sam"
    }
    elseif ($PSCmdlet.ShouldProcess($Sam, "Add to $Group")) {
        $IsMember = Get-ADGroupMember -Identity $Group | Where-Object SamAccountName -eq $Sam
        if ($IsMember) {
            Write-Host "    $Sam is already a member of $Group" -ForegroundColor DarkGray
        }
        else {
            Add-ADGroupMember -Identity $Group -Members $Sam
            Write-Host "    Added $Sam to $Group" -ForegroundColor Green
        }
    }

    # --- Home folder + NTFS permissions ---
    $HomeDir = Join-Path $HomeRoot $Sam
    if ($PSCmdlet.ShouldProcess($HomeDir, "Create home folder and set NTFS permissions")) {
        if (-not (Test-Path $HomeDir)) {
            New-Item -Path $HomeDir -ItemType Directory | Out-Null
        }
        try {
            $Acl = Get-Acl -Path $HomeDir
            $Acl.SetAccessRuleProtection($true, $false)   # disable inheritance, drop inherited ACEs
            $Inherit = "ContainerInherit,ObjectInherit"
            foreach ($Rule in @(
                    @("BUILTIN\Administrators", "FullControl"),
                    @("NT AUTHORITY\SYSTEM", "FullControl"),
                    @("$NetBios\$Sam", "Modify"))) {
                $Ace = New-Object System.Security.AccessControl.FileSystemAccessRule(
                    $Rule[0], $Rule[1], $Inherit, "None", "Allow")
                $Acl.SetAccessRule($Ace)
            }
            Set-Acl -Path $HomeDir -AclObject $Acl
            Write-Host "    Home folder ready: $HomeDir" -ForegroundColor Green
        }
        catch {
            Write-Warning "ACL error on ${HomeDir}: $_"
        }
    }

    $Report.Add([PSCustomObject]@{
        SamAccountName  = $Sam
        DisplayName     = $DisplayName
        Department      = $Department
        Status          = if ($Existing) { "Existing" } else { "Created" }
        InitialPassword = $Password
    })
}

$Report | Select-Object SamAccountName, DisplayName, Department, Status | Format-Table -AutoSize

if ($PasswordReportPath -and -not $WhatIfPreference) {
    $Report | Where-Object InitialPassword |
        Select-Object SamAccountName, InitialPassword |
        Export-Csv -Path $PasswordReportPath -NoTypeInformation
    Write-Warning "Initial passwords written to $PasswordReportPath - deliver securely, then delete the file."
}
