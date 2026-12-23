# Case Study: PXE Boot of a Hyper-V Gen-2 (UEFI) VM from MDT/WDS

**Environment:** Hyper-V, Windows Server 2019 (`DC01`: AD DS + DNS + DHCP + WDS + MDT on one server),
Generation-2 client VM (UEFI, Secure Boot), MDT LiteTouch boot image (WinPE x64).

**Goal:** network-boot a blank Gen-2 VM into the MDT LiteTouch wizard and install Windows.

**Outcome:** solved. The failure was three separate faults, each hidden behind the previous one. After the fixes,
6 of 6 measured network boots succeeded (0 of 6 before), and a new VM installed Windows 10 over PXE to the desktop
with no manual repair.

---

## 1. What was actually broken

| # | Symptom | Root cause | Fix |
|---|---|---|---|
| 1 | No UEFI network boot | `wdsmgfw.efi` (the UEFI network boot program) was missing from `RemoteInstall\Boot\x64` | Restored it from `C:\Windows\System32\RemInst\boot\x64` |
| 2 | `0xc0000001` on `\Tmp\x64uefi{...}.bcd` | The `bootmgfw.efi` served by WDS (build 17763) stalled and never requested its BCD | Replaced it with the newer build from the Windows ADK (28000), keeping a backup |
| 3 | Windows was copied to disk, then the VM fell back to PXE | MDT ran `bcdboot` from ADK 26100 against a Windows 10 image (build 19041); it failed with error 193, so no boot files were written | Gave MDT the `bcdboot` version that belongs to the image |

**Still unknown:** *why* the older `bootmgfw.efi` stalls in this environment. The fix rests on measurement, not on a
confirmed explanation.

## 2. How fault 2 was found

WDS writes every file transfer to the `Deployment-Services-Diagnostics` event log. Comparing one successful boot with
the failed ones showed exactly where they diverged:

| Boot | `bootmgfw.efi` transfer | Next request |
|---|---|---|
| Successful | Finished in about 0.1 s | The `.bcd` file, immediately |
| Failed | Finished after about 2 s | None - the `.bcd` file was never requested |

So the BCD itself was not the problem: the client never asked for it. From there one variable was changed at a time,
and each candidate was measured over repeated boots.

**Tested and ruled out:** Variable Window Extension, a TFTP maximum block size of 1456, restarting and re-initializing
WDS, a broken default-boot-image reference, a second DHCP server, and the VM's virtual CPU count.

One of these, the block size, *looked* like a fix because the next boot happened to work. The error came back after a
reboot, which is why the final fix was accepted only after six consecutive successes.

## 3. DHCP and WDS on the same server

Both services want UDP port 67. The supported design is:

1. WDS **does not** listen on the DHCP port.
2. DHCP advertises **Option 60 = `PXEClient`**, telling the client that a PXE server exists on the same host.
3. The client contacts WDS on **UDP 4011**, and WDS returns the right boot file **per architecture**.

```powershell
# Remove hard-coded PXE options from the scope
Remove-DhcpServerv4OptionValue -ScopeId 192.0.2.0 -OptionId 66, 67 -ErrorAction SilentlyContinue

# WDS: release the DHCP port, advertise Option 60
wdsutil /Set-Server /UseDhcpPorts:No /DhcpOption60:Yes

# Register the MDT boot image (MDT does not import it into WDS automatically)
Import-WdsBootImage -Path "C:\DeploymentShare\Boot\LiteTouchPE_x64.wim" -NewImageName "MDT LiteTouch x64"
Restart-Service WDSServer
```

Options 66/67 are not needed. Hard-coding them gives every client the same file and bypasses WDS's architecture detection.

## 4. Earlier attempts that did not work

| Attempt | Result | Why |
|---|---|---|
| Option 67 = `boot\x64\bootmgfw.efi` | `0xc000000f \Boot\BCD` | This is the Windows Boot Manager. Loaded directly, it does not receive the BCD path from WDS and looks for `\Boot\BCD` at the TFTP root. |
| Option 67 = `boot\x64\wdsmgmt.efi` | Same or other errors | Wrong file name: the real file is `wdsmgfw.efi`. |
| Copying `default.bcd` over `boot.sdi` | Harmful, reverted | `boot.sdi` is the RAM-disk image; overwriting it breaks WinPE. |
| `icacls C:\RemoteInstall /grant Everyone:...` | Unnecessary | WDS already has access to its own folder. |

Until PXE worked, deployments ran by booting the MDT-generated `LiteTouchPE_x64.iso` as a virtual DVD.

## 5. Maintenance notes

- **Updating the MDT deployment share** can bring back the newer `bcdboot` (fault 3).
- **Updating or re-initializing WDS** can bring back the old `bootmgfw.efi` (fault 2). Compare the file version afterwards.
- MDT was [retired by Microsoft](https://learn.microsoft.com/en-us/troubleshoot/mem/configmgr/mdt/mdt-retirement) in
  January 2026. It still works in this lab, but a new production design should use a supported deployment tool.

## 6. Lessons learned

- **Isolate layers.** DHCP lease -> TFTP -> boot program -> BCD -> boot image -> installed disk. Each error points to one layer.
- **Compare a good run with a bad run.** The log difference gave the answer that the on-screen error did not.
- **One success is not a fix.** Change one thing, repeat the test, and undo what did not help.
- **Say what is still unknown.** A measured fix is valid without a full explanation, as long as that is stated.
