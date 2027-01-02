# Hands-Free Domain Join After Network Installation (MDT + LAPS)

**Environment:** Hyper-V, Windows Server 2019 (`DC01`: AD DS, DNS, DHCP, WDS, MDT), blank Generation-2 clients.

**Goal:** boot a blank VM from the network, choose Windows 10 or Windows 11, and get a computer that is already in the
right OU, with its local administrator password managed by LAPS. No manual domain join.

**Outcome:** Windows 10 and Windows 11 both install from the network with 0 errors and 0 warnings, and join the
domain without anyone logging on. The technician only answers the MDT wizard at the start and clicks **Finish** at the end.

The network boot itself had its own three faults. They are covered in [the PXE case study](mdt-pxe-uefi-troubleshooting.md).

---

## 1. How it works

```mermaid
flowchart LR
    A["Blank Gen-2 VM"] -- "PXE" --> B["WDS boots WinPE"]
    B --> C["MDT wizard: Windows version, name"]
    C --> D["Windows is installed"]
    D --> E["MDT finishes its steps"]
    E --> F["Domain join, last step"]
    F -- "reboot" --> G["LAPS sets the local admin password"]
```

## 2. Least-privilege join account

MDT needs a domain account to join computers, and stores its password in plain text in `CustomSettings.ini`, which every
client can read from the deployment share. Using a Domain Admin there would hand the domain to anyone who opens the file.

[`Set-MdtDomainJoin.ps1`](../scripts/deployment/Set-MdtDomainJoin.ps1) creates a dedicated account that can only join
computers to the `Workstations` OU, with a random 32-character password that is generated on the server and never displayed.
`CustomSettings.ini` and its backups are never committed to this repository.

## 3. The conflict between LAPS and MDT

**Symptom:** the computer joined the domain, then stopped at the logon screen. The installation did not finish, and the
local Administrator password chosen in the wizard was rejected.

**Evidence:**

| Time | Event | Source |
|---|---|---|
| 04:36:21 | `JoinDomain Succeeded`, reboot requested | MDT log `ZTIDomainJoin.log` |
| 04:36:41 | Local Administrator password changed | `net user Administrator` |
| After the reboot | No further MDT entries | `BDD.log` |

`gpresult /r /scope computer` showed the LAPS policy applied to the new computer.

**Root cause:** MDT continues after every reboot by logging on automatically as the local Administrator. It joined the
domain in the middle of the installation, so LAPS replaced that password 20 seconds later and the next automatic logon failed.
Both products worked as designed. The order was wrong.

**Fix:** keep LAPS unchanged and join the domain as the **last** step, without a reboot in the middle.
[`Set-MdtJoinAtEnd.ps1`](../scripts/deployment/Set-MdtJoinAtEnd.ps1) does this in every task sequence:

1. Disables the built-in join step and removes the join from `Unattend.xml`.
2. Adds a final step that joins the domain and does not reboot.
3. Sets `FinishAction=REBOOT`. After that reboot MDT is done, and LAPS takes over.

**Alternatives considered:** excluding new computers from the LAPS policy would leave a window with an unmanaged, shared
password. Logging on by hand to let MDT continue works, but defeats the purpose of automation.

## 4. Windows 11 encrypts the disk by itself

The MDT summary reported `Enable BDE Protectors 0x80310007` on Windows 11. The MDT log showed the disk already being encrypted
during the installation, although no BitLocker step had been configured. The same script sets `PreventDeviceEncryption`
in `Unattend.xml`, so encryption stays a deliberate decision with a known place for the recovery key.

## 5. End-to-end test

[`Test-DeploymentEndToEnd.ps1`](../scripts/deployment/Test-DeploymentEndToEnd.ps1) creates one VM per Windows version, saves
a screenshot whenever a VM screen changes, and checks in Active Directory that each computer reached the OU and that LAPS set
its password. It reads only the LAPS expiration time, never the password.

**Results, 24 December 2026:**

| Check | Windows 10 Pro | Windows 11 Pro |
|---|---|---|
| Automatic logon until MDT finished | Yes | Yes |
| MDT summary | 0 errors, 0 warnings | 0 errors, 0 warnings |
| Computer account in the `Workstations` OU | Yes | Yes |
| Password set by LAPS after the last reboot | Yes, about 2 minutes after the join | Yes, about 2 minutes after the join |

**Choosing the Windows version in the MDT wizard**

![MDT wizard with Windows 10 Pro and Windows 11 Pro](images/deploy-wizard-os-choice.png)

**Windows 10 and Windows 11 after the installation**

![Windows 10 deployment summary: 0 errors and 0 warnings](images/deploy-windows10-success.png)

![Windows 11 deployment summary: 0 errors and 0 warnings](images/deploy-windows11-success.png)

**The new computers in Active Directory** (`SERVER6` runs Windows 10, `SERVER8` runs Windows 11; the others are earlier lab machines)

![Active Directory Users and Computers, Workstations OU with SERVER6 and SERVER8](images/ad-workstations-ou.png)

**Reading a managed password with LAPS UI (password redacted)**

![LAPS UI showing a computer, a redacted password and its expiration date](images/laps-ui-redacted.png)

### What the tests caught

- **First run on Windows 11 failed on the new join step.** The script file used a `CDATA` block without an XML declaration
  line, so Windows Script Host read it as script text and stopped. Removing the block fixed it.
- **The same run stopped at a logon screen, the next one did not.** The likely cause is Hyper-V Enhanced Session, which
  works like Remote Desktop: it asks for a password and locks the VM's own screen, where MDT is working. The test script now
  turns it off while it runs and restores it at the end. This was confirmed by one run, not isolated as a single change.

## 6. Four faults after a network move

On 2 January 2027 a new computer was installed after the lab had moved to another address range. The network boot and the domain
join were tested again, and four things needed a fix:

| Symptom | Evidence | Root cause | Fix |
|---|---|---|---|
| The boot image was prepared for the old server address | `DeployRoot` in `Bootstrap.ini` is built **into** the image | Changing the address on the server does not change an existing image | Update the deployment share, replace the image in WDS, run `Repair-MdtBcdBoot.ps1` again |
| LAPS did not manage the new computer | `AdmPwd.dll` was missing, and Group Policy reported a pending software installation | The LAPS package had a **local source path** (`E:\...`) that only the server could open | Package added again from a network path (`\\DC01\Software\...`) |
| LAPS would have failed later | LAPS was set to 10 characters, the domain now required 14 | The domain password policy had been raised without checking LAPS. Found before it caused a failure | LAPS length raised to 16 |
| The clock was on US Pacific time | `BDD.log`: the rule `Israel Standard Time` was read correctly, then the wizard changed it to `Jerusalem Standard Time` | The wizard page saves a name that Windows does not recognise | `SkipTimeZone=YES`, so the page cannot overwrite the rule |

The wizard no longer asks for an administrator password either. New computers get a temporary one from `CustomSettings.ini`, and
LAPS replaces it after the domain join. A computer that fails to join keeps the temporary password and must be checked by hand.

**Result:** the next computer was installed with only two decisions left for the technician, the Windows version and the computer
name, and it came up in the domain with the right time zone.

## 7. Scripts

| Script | Runs on | Purpose |
|---|---|---|
| [`Test-PxeServer.ps1`](../scripts/deployment/Test-PxeServer.ps1) | DC01 | Read-only check of the PXE chain in the order a client uses it. Masks IP addresses. |
| [`Find-PxeFix.ps1`](../scripts/deployment/Find-PxeFix.ps1) | Hyper-V host | Boots a test VM with one changed setting at a time, measures the result and undoes what did not help. |
| [`Repair-MdtBcdBoot.ps1`](../scripts/deployment/Repair-MdtBcdBoot.ps1) | DC01 | Gives MDT the `bcdboot` version that matches the Windows image. |
| [`Set-MdtDomainJoin.ps1`](../scripts/deployment/Set-MdtDomainJoin.ps1) | Hyper-V host | Creates the join-only account and writes the MDT rules. |
| [`Set-MdtJoinAtEnd.ps1`](../scripts/deployment/Set-MdtJoinAtEnd.ps1) | Hyper-V host | Moves the domain join to the end of the installation. |
| [`New-PxeTestVM.ps1`](../scripts/deployment/New-PxeTestVM.ps1) | Hyper-V host | Creates a blank Generation-2 VM on the same switch as WDS. |
| [`Get-PxeVmLogs.ps1`](../scripts/deployment/Get-PxeVmLogs.ps1) | Hyper-V host | Copies the MDT logs out of a powered-off VM, read-only. |
| [`Test-DeploymentEndToEnd.ps1`](../scripts/deployment/Test-DeploymentEndToEnd.ps1) | Hyper-V host | The end-to-end test described above. |

The host scripts use PowerShell Direct, so they need no network path or open firewall port to the server.

## 8. Limits

- MDT was [retired by Microsoft](https://learn.microsoft.com/en-us/troubleshoot/mem/configmgr/mdt/mdt-retirement) in
  January 2026. For a new production design, consider Windows Autopilot with Intune, or Configuration Manager.
- The join password is still readable by anyone with access to the deployment share. The account's narrow rights limit the
  damage; they do not remove the exposure.
- The clocks in the screenshots are not in local time. They were taken before the time zone fix in section 6.
- The temporary local administrator password is in the same readable file, so it must not be used anywhere else.
- `Set-MdtDomainJoin.ps1` can be run again to replace the password.
