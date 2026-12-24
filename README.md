# Enterprise On-Premises Lab: Active Directory on Hyper-V

![Windows Server](https://img.shields.io/badge/Windows_Server-2019-0078D6?logo=windows&logoColor=white)
![Hyper-V](https://img.shields.io/badge/Hyper--V-0078D6?logo=windows&logoColor=white)
![Active Directory](https://img.shields.io/badge/Active_Directory-0078D4?logo=microsoft&logoColor=white)
![PowerShell](https://img.shields.io/badge/PowerShell-5391FE?logo=powershell&logoColor=white)
![Veeam](https://img.shields.io/badge/Veeam_B%26R-00B336?logo=veeam&logoColor=white)

A virtualized enterprise environment built from scratch on Hyper-V: domain services, core network services,
Group Policy software distribution, PowerShell user-lifecycle automation, backup and OS deployment -
including the real problems hit along the way and how they were diagnosed.

**Highlights**
- **User lifecycle as code** - onboarding and offboarding scripts that support `-WhatIf` and leave an audit trail.
- **Network OS deployment** - a blank UEFI VM boots from the network and installs Windows through MDT/WDS.
- **Hands-free domain join** - the installed computer lands in the right OU with a LAPS-managed local admin password, after [fixing a conflict between MDT and LAPS](docs/automated-deployment.md).
- **Root-cause troubleshooting** - a PXE failure traced through three separate faults, [measured before and after the fix](docs/mdt-pxe-uefi-troubleshooting.md).

**Contents:** [Architecture](#architecture) | [Directory design](#directory-design) | [What was built](#what-was-built) | [Scripts](#scripts) | [Troubleshooting log](#troubleshooting-log)

---

## Architecture

```mermaid
flowchart TB
    subgraph HV["Hyper-V host - internal virtual switch 192.0.2.0/24"]
        DC["DC01 - Windows Server 2019<br/>AD DS - DNS - DHCP - File shares<br/>WDS / MDT"]
        SRV["SERVER1<br/>Member server"]
        CL["Windows 11 Enterprise<br/>Domain-joined client"]
    end
    VB["Veeam Backup & Replication<br/>on the physical Hyper-V host"]
    CL -- "DHCP lease / DNS / Kerberos" --> DC
    SRV -- "DNS / Kerberos" --> DC
    CL -- "GPO: startup MSI install<br/>from \\DC01\Software" --> DC
    VB -- "VM-level backups via Hyper-V" --> DC
```

The servers are **Generation 2** (UEFI) VMs.

> IP addresses in this repository are placeholders from the documentation range `192.0.2.0/24` (RFC 5737), not the real lab addresses.

## Directory design

```
lab.local
├── Corporate-Users        # standard user accounts (created by onboarding script)
├── Disabled-Users         # quarantine OU for offboarded accounts
├── Admin-Accounts         # separate privileged accounts (no daily-use admin)
├── Groups                 # GG_<Department> security groups
├── Servers                # member servers (fleet-automation target OU)
├── Workstations           # client computers (software deployment GPO linked here)
└── Service-Accounts
```

Separating users, admins, computers and service objects allows each GPO and delegation to target exactly one object type.

---

## What was built

| Area | Implementation |
|---|---|
| **Directory** | New forest `lab.local`, DC01 as first domain controller, OU hierarchy above |
| **DNS** | AD-integrated forward lookup zone; clients use DC01 as their only DNS server |
| **DHCP** | Scope on DC01 with reservations; authorized in AD |
| **User lifecycle** | PowerShell onboarding / offboarding from CSV - see [scripts](#scripts) |
| **Software distribution** | Computer-configuration GPO that installs MSI packages silently at startup |
| **File services** | Home folders with least-privilege NTFS permissions, SMB shares |
| **Backup & DR** | Veeam Backup & Replication installed on the physical Hyper-V host, backing up the lab VMs at hypervisor level (no agent inside the guests); retention points and restore verification |
| **OS deployment** | MDT deployment share; Generation 2 VMs PXE-boot from WDS into the LiteTouch wizard and install Windows - see [case study](docs/mdt-pxe-uefi-troubleshooting.md). Windows 10 and 11 install hands-free after the wizard, join the domain and get a LAPS-managed local admin password - see [automated deployment](docs/automated-deployment.md) |

---

## Scripts

| Script | Purpose |
|---|---|
| [`New-LabOUStructure.ps1`](scripts/New-LabOUStructure.ps1) | Builds the OU hierarchy idempotently (protected from accidental deletion). |
| [`Invoke-UserOnboarding.ps1`](scripts/Invoke-UserOnboarding.ps1) | Reads [`data/NewUsers.csv`](data/NewUsers.csv); creates accounts with a standard naming convention (collision-safe), a **unique random initial password**, forced change at first logon, department group membership and a home folder with locked-down NTFS ACLs. Safe to re-run (existing users are matched by display name) and supports `-WhatIf`. |
| [`Invoke-UserOffboarding.ps1`](scripts/Invoke-UserOffboarding.ps1) | Disables the account, scrambles the password, records and removes all group memberships, stamps date / operator / ticket, moves it to `Disabled-Users` and appends to a CSV audit log. Supports `-WhatIf`. |

```powershell
# Preview, then run
.\scripts\Invoke-UserOnboarding.ps1 -CsvPath .\data\NewUsers.csv -WhatIf
.\scripts\Invoke-UserOnboarding.ps1 -CsvPath .\data\NewUsers.csv -PasswordReportPath C:\Secure\initial.csv

.\scripts\Invoke-UserOffboarding.ps1 -SamAccountName mmizrahi -Ticket INC-1042
```

---

## Troubleshooting log

### 1. Client could not join the domain
- **Symptom:** domain join failed - *"An Active Directory Domain Controller for the domain could not be contacted."*
- **Diagnosis:** `Get-DnsClientServerAddress` showed the client resolving through the gateway / an IPv6 DNS server, not DC01. AD relies on DNS SRV records that only DC01 serves.
- **Fix:** set DC01 as the primary DNS server on the client adapter and removed the unmanaged IPv6 DNS precedence:
  ```powershell
  Set-DnsClientServerAddress -InterfaceAlias "Ethernet" -ServerAddresses 192.0.2.10
  Resolve-DnsName -Type SRV _ldap._tcp.dc._msdcs.lab.local   # must return DC01
  ```
- **Lesson:** domain members must use **only** AD DNS servers; external resolution is handled by forwarders on the DC.

### 2. GPO software installation triggered but nothing was installed
- **Symptom:** `gpresult` showed the policy applied, but the MSI never installed.
- **Diagnosis:**
  1. The package was added from a **local path** (`C:\...`) - clients cannot resolve it.
  2. Startup installs run as the **computer account** (`SYSTEM`), which had no access to the share.
- **Fix:** re-added the package from a **UNC path** (`\\DC01\Software\app.msi`) and granted **Read to `Domain Computers`** on both the share and NTFS.
- **Verification:** `gpupdate /force` + reboot, `gpresult /r /scope computer`, and MsiInstaller success events (ID 11707) in the Application log.

### 3. PXE boot of Gen-2 VMs from WDS
- **Symptom:** a blank UEFI VM got an IP address but never reached the MDT wizard.
- **Diagnosis:** three independent faults - a missing `wdsmgfw.efi`, a boot manager that stalled before requesting its BCD, and a `bcdboot` version mismatch that left the installed disk unbootable.
- **Result:** 6 of 6 measured network boots succeeded (0 of 6 before), followed by a complete Windows 10 installation over PXE.

Full write-up: [docs/mdt-pxe-uefi-troubleshooting.md](docs/mdt-pxe-uefi-troubleshooting.md)

---

Related: [powershell-fleet-automation](https://github.com/ofektko/powershell-fleet-automation) - fleet health auditing built on this lab.

**Author:** Ofek Cohen - System Administrator | Windows Infrastructure & Endpoint Management
