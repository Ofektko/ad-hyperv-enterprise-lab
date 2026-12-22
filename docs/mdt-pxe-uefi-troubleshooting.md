# Case Study: PXE Boot of a Hyper-V Gen-2 (UEFI) VM from MDT/WDS

**Environment:** Hyper-V, Windows Server 2022 (`DC01`: AD DS + DNS + DHCP + WDS + MDT on one server),
Generation-2 client VM (UEFI, Secure Boot), MDT LiteTouch boot image (WinPE x64).

**Goal:** Network-boot a bare Gen-2 VM into the MDT LiteTouch wizard and deploy Windows automatically.

**Outcome:** PXE boot reached the boot manager but did not complete. Deployment was completed by booting
the MDT-generated `LiteTouchPE_x64.iso`, which proved the rest of the MDT pipeline worked end to end.
The PXE root cause analysis and the verification plan are documented below.

---

## 1. Symptoms observed

| Stage | Result | What it proves |
|---|---|---|
| DHCP lease + TFTP download of the boot file | Succeeded (client reached `192.0.2.10`) | DHCP and TFTP connectivity work |
| Boot manager | `File: \Boot\BCD` - status `0xc000000f` | The boot loader ran but could not find its BCD store |
| After changing the boot file | `A boot image was not found` | WDS answered, but had no usable boot image for this client architecture |

## 2. Why this setup is tricky

When **DHCP and WDS run on the same server**, both want UDP port 67. The supported design is:

1. WDS **does not** listen on DHCP ports.
2. The DHCP server advertises **Option 60 = `PXEClient`**, telling the client a PXE server exists on the same host.
3. The client then talks to WDS on **UDP 4011**, and WDS hands it the correct boot file **per architecture**.

In this design **Options 66/67 are not needed**. Hard-coding them bypasses WDS's architecture detection.

## 3. Analysis of each attempt

| Attempt | Result | Analysis |
|---|---|---|
| Option 67 = `boot\x64\bootmgfw.efi` | `0xc000000f \Boot\BCD` | `bootmgfw.efi` is the Windows Boot Manager itself. Loaded directly, it does not get the BCD path WDS normally supplies, so it looks for `\Boot\BCD` at the TFTP root - which does not exist. The UEFI network boot program for WDS is **`boot\x64\wdsmgfw.efi`**. |
| Option 67 = `boot\x64\wdsmgmt.efi` | Same/other errors | Typo in the suggested file name: the correct file is `wdsmgfw.efi` (**f**w = firmware), not `wdsmgmt`. |
| DHCP policy by vendor class | Command failed | `Add-DhcpServerv4Policy` has no `-Operator` parameter; the operator is part of the condition value (e.g. `-VendorClass EQ,"<class>*"`), and the vendor class must exist first. The policy was never created. |
| Option 60 + `wdsutil /Set-Server /UseDhcpPorts:No /DhcpOption60:Yes` | `A boot image was not found` | This is the correct design. Reaching this message means the PXE chain itself was working - the remaining gap was on the **boot image** side. |

### Most likely remaining root cause (to verify)
`A boot image was not found` from WDS usually means **no x64 boot image is registered in WDS**.
MDT generates `LiteTouchPE_x64.wim` in `DeploymentShare\Boot`, but it is **not** imported into WDS
automatically - it must be added under *WDS -> Boot Images*.

### Changes that should be reverted
Some steps tried along the way are harmful and should not be repeated:

- Copying `default.bcd` over `boot.sdi` - `boot.sdi` is the RAM-disk image; overwriting it breaks WinPE boot.
- `icacls C:\RemoteInstall /grant Everyone:(OI)(CI)(RX)` - unnecessary; WDS reads `RemoteInstall` as SYSTEM. Revert to default permissions.

## 4. Correct configuration (reference)

```powershell
# 1. Remove hard-coded PXE options from the scope
Remove-DhcpServerv4OptionValue -ScopeId 192.0.2.0 -OptionId 66, 67 -ErrorAction SilentlyContinue

# 2. WDS: do not bind DHCP ports, advertise Option 60, answer all clients
wdsutil /Set-Server /UseDhcpPorts:No /DhcpOption60:Yes
wdsutil /Set-Server /AnswerClients:All

# 3. Register the MDT boot image with WDS
Import-WdsBootImage -Path "C:\DeploymentShare\Boot\LiteTouchPE_x64.wim" `
                    -NewImageName "MDT LiteTouch x64"

Restart-Service WDSServer
```

Client side (Hyper-V Gen-2): network adapter first in the firmware boot order, Secure Boot template
**Microsoft Windows**.

## 5. Workaround used

Mounted `C:\DeploymentShare\Boot\LiteTouchPE_x64.iso` as a virtual DVD on the Gen-2 VM and booted from it.
WinPE connected to the deployment share over the network and completed the task sequence
(`Bootstrap.ini`, `CustomSettings.ini`, partitioning, OS install) without PXE.

## 6. Lessons learned

- **Isolate layers.** DHCP lease -> TFTP -> NBP -> BCD -> boot image. Each error message points to exactly one layer.
- **Prefer the vendor's supported design** (Option 60 with WDS) over hand-crafted DHCP options.
- **Revert failed experiments** instead of stacking changes on top of each other.
- **A workaround is a valid result** when it unblocks delivery - as long as the open issue is documented.
