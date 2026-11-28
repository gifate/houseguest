# Houseguest

Shared folders, clock sync and a run command that needs no network, for QNX 8.0 guests on VirtualBox.
Save a file on Windows and QNX sees it under `/host`; build on Windows and run it on QNX without copying.

```
C:\qnx\houseguest\examples\hello> houseguest up
C:\qnx\houseguest\examples -> /host/examples
clock: QNX is in step with the host
ready: QNX at 192.168.56.113
C:\qnx\houseguest\examples\hello> houseguest run ./hello
Hello from QNX 8.0.0 on x86pc
```

## For judges

1. Watch the video (under three minutes, linked on the Devpost page).
2. Read what the tests check in [docs/TESTING.md](docs/TESTING.md). `houseguest test` runs them on your
   VM and writes one PASS or FAIL line per check to `tests\results\` on your PC.
3. Run it on Windows 11 with VirtualBox 7.2, the QNX SDP 8.0 and Git for Windows, following the Quick
   start below.

Built and tested with: QNX SDP 8.0.6; an x86_64 VM made by `mkqnximage --type=vbox` on VirtualBox
7.2.22 (a VirtualBox VM is a valid target, [forum topic 45859](https://qnx.devpost.com/forum_topics/45859-does-a-qnx-8-0-x86_64-image-running-in-virtualbox-count-as-a-valid-target-for-submission));
the toolchain `qcc -Vgcc_ntox86_64`; Windows 11.

## Quick start

You need VirtualBox 7.2, the QNX SDP 8.0 and [Git for Windows](https://git-scm.com/install/windows) for
`git clone` (open the window after installing it, so `git` is on its PATH).

Type all three steps in one window, in order. The commands are for a Command Prompt, so the first line is
`cmd`: in PowerShell (what Windows Terminal opens by default) it turns the window into a Command Prompt; in
a Command Prompt it starts another one, which does no harm. The second line sets up the QNX SDP for
`mkqnximage` and `qcc`; change the folder if QNX Software Center put the SDP 8.0 somewhere else. It
prints each command it runs, your whole PATH among them; that is normal.

1. Set up the window, get Houseguest and put its command on the PATH:

   ```
   cmd
   "%USERPROFILE%\qnx800\qnxsdp-env.bat"
   git clone https://github.com/gifate/houseguest C:\qnx\houseguest
   set PATH=C:\qnx\houseguest\host;%PATH%
   ```

2. Make a QNX 8.0 x86_64 VM with [docs/SETUP.md](docs/SETUP.md). It ends with the VM `hgvm` running from
   `C:\qnxvm` and `HOUSEGUEST_KEY` set to its ssh key. If you already have a VM made with
   `mkqnximage --type=vbox --ssh-ident=<your .pub>`, set `HOUSEGUEST_KEY` to the matching private key
   and use the VM's folder in place of `C:\qnxvm` below.

3. Put `houseguestd` into the VM, share a folder, and run a program built on Windows:

   ```
   houseguest setup C:\qnxvm
   houseguest doctor
   houseguest share add examples C:\qnx\houseguest\examples
   houseguest up
   cd /d C:\qnx\houseguest\examples\hello
   qcc -Vgcc_ntox86_64 -o hello hello.c
   houseguest run ./hello
   houseguest status
   houseguest down
   ```

`setup` builds `houseguestd` with `qcc`, adds it to the VM image with mkqnximage snippets and rebuilds the
image's system partition. It turns the VM off for that, so `doctor` right after it skips the `houseguestd`
checks; `houseguest up` starts the VM again. The rebuild empties `/data` in the VM, so `setup` asks first
(from a script or an agent, where nobody can answer, it stops unless you add `--yes`). It saves the VM
name, the key and the SDP folder in the settings. `houseguest doctor` checks VirtualBox, the VM and its
network, the SDP and the ssh key, and says how to fix each problem. `houseguest run` passes each word as one argument; for pipes or
`&&`, use `houseguest run sh -c "a && b"`. `houseguest down` writes the VM's disks out and turns it off;
`houseguest up` starts it again. In a new window, type `cmd` and the `set PATH` line again; `houseguest`
finds the VM, the key and the SDP in its settings, but your own `qcc` needs `qnxsdp-env.bat` again.
`houseguest help` lists every command and setting.

## What you get

- `/host/<share>/` on QNX: read, write, create, rename, delete, `rm -r`, `df`, and run programs in place.
- `houseguest run`: runs a command on QNX from the matching folder, with its output and exit status.
  It needs no network: the job goes through a guest property and a small share. Ctrl+C stops it on QNX.
- The QNX clock follows the host clock (slewed with `ClockAdjust`, set at once after a jump).
- Windows sees the VM's state: `houseguest status`, and the guest properties `/Houseguest/*`.
- A supervisor restarts the worker if it is killed; `houseguest doctor` names what is missing.
- `vscode\tasks.json`: VS Code tasks that build the open C file with `qcc` and run it on QNX with
  `houseguest run`. VS Code reads tasks from `.vscode\tasks.json` in the folder it opens, so copy the
  file there and start VS Code from the Quick start window, where `qcc` and `houseguest` are on the PATH:

  ```
  cd /d C:\qnx\houseguest\examples
  mkdir .vscode
  copy C:\qnx\houseguest\vscode\tasks.json .vscode\
  code .
  ```

  VS Code opens a new folder in Restricted Mode and shows no tasks until you answer "Do you trust the
  authors of the files in this folder?" with Trust Folder & Continue.

## How it works

![Parts of Houseguest](docs/houseguest-parts.svg)

`houseguestd` is an ordinary QNX process. It owns the VirtualBox guest device through `libpci`, writes
the physical address of each request (kept below 4 GB) to the device's I/O port, and gets completions as
interrupt pulses. On top it speaks HGCM, the host-guest call protocol, to two host services: shared
folders (served as a resource manager on `/host`) and guest properties (state, address, and the jobs of
`houseguest run`). Details: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Evidence of QNX use

| QNX API or tool | Where | What it does here |
|---|---|---|
| `pci_device_find`, `pci_device_attach`, `pci_device_read_ba`, `pci_device_read_irq` (libpci) | src/vmmdev.c | find the VMMDev (80ee:cafe) and become its owner |
| `ThreadCtl(_NTO_TCTL_IO_LEVEL)`, `mmap_device_io`, `out32` | src/vmmdev.c | write request addresses to the I/O port |
| `posix_typed_mem_open` (`/memory/below4G`), `mem_offset64` | src/vmmdev.c | contiguous request memory below 4 GB |
| `InterruptAttachEvent`, `MsgReceivePulse`, `InterruptUnmask` | src/vmmdev.c | host completions as interrupt pulses |
| `resmgr_attach` (`_RESMGR_FLAG_DIR`), `iofunc_*`, `_IO_XTYPE_READDIR`, `DCMD_FSYS_STATVFS` | src/houseguestd.c | the `/host` file system |
| `MsgInfo` (`_NTO_MI_UNBLOCK_REQ`) | src/houseguestd.c | a long read or write returns early on Ctrl+C |
| `shm_open`, `shm_ctl` (`SHMCTL_TYMEM`) | src/houseguestd.c | wait buffers that outlive a killed worker |
| `ClockAdjust`, `ClockPeriod`, `clock_settime` | src/houseguestd.c | keep the clock on host time |
| `procmgr_daemon`, `fork`/`waitpid` supervisor, `posix_spawn` with process groups | src/houseguestd.c | daemon, restart after a crash, `houseguest run` jobs |
| mkqnximage snippets | image/snippets/ | start with the VM image |
| `qcc -Vgcc_ntox86_64` | build.cmd | build |

Requests on `/host` run at the caller's priority: the receiving thread inherits it (seen with `pidin`).
The completion comes from an interrupt thread at priority 21, and the host side runs on Windows.

## Tested with, and limits

Tested with Windows 11, VirtualBox 7.2.22, QNX SDP 8.0.6, x86_64 VMs with 1 GB and 5 GB of RAM. Other
versions are untested. VirtualBox only: VMware uses a different guest protocol. Windows rules apply to
names, open files and permissions. `/host` speed depends on Windows; keep it off deadline-critical paths.
Details: [docs/LIMITS.md](docs/LIMITS.md).

## Related work

Houseguest shares folders in place: a file saved on Windows is under `/host` on QNX at once, and a
program built on Windows runs there without being copied.

Related work: passerelle (QEMU, virtio 9P and virtiofs), qnx-hostshare (QEMU, read-only virtio-9p),
qnxrun (QEMU, serial transfer), and MINIX 3's vbox and vbfs (2012, the same VirtualBox device driven from
user space). Houseguest takes the VirtualBox route: the VMMDev and its shared-folder protocol.

## Tests

`houseguest test` builds the test programs, copies them to the VM and runs `tests\run_rw.ps1` and
`tests\run_break.ps1` on a real VM. They cover file data both ways from 0 bytes to 64 MB, names, 1,000
files, parallel writers, listings under load, Ctrl+C in a read, programs replaced on Windows, the run
command, recovery after `kill -9`, shares removed and added, clock jumps, no network and VM resets.
They use only the VM your settings name and stop if it is not running; your shares are put back at the
end. Logs go to `tests\results\`. See [docs/TESTING.md](docs/TESTING.md).

## License and provenance

MIT (`LICENSE`). The VirtualBox headers `VMMDev.h` and `shflsvc.h` carry the MIT notice, but they
include headers under GPL-3.0-only OR CDDL-1.0 (`VBox/types.h`, `VBox/ostypes.h`), so this project
defines the wire structures itself. Where each interface value was checked:
[docs/PROVENANCE.md](docs/PROVENANCE.md). Notices for the MIT sources: `THIRD-PARTY-NOTICES.md`.

## How this was built

Houseguest was built with Claude Code, an AI coding agent that uses Anthropic's Claude models. The
agent wrote the C and PowerShell code, ran the tests on a QNX 8.0 VM and wrote these documents. Separate
AI review sessions read the code and the test logs. The problems they found were fixed, and many of
them now have a test.

I decided to enter the QNX hackathon.
I set the goal and the budget limits, not the technical details.
I decide what is published.

Oracle, Java, MySQL, and NetSuite are registered trademarks of Oracle and/or its affiliates. VirtualBox
is a registered trademark of Oracle and/or its affiliates. QNX is a trademark or registered trademark of
BlackBerry Limited. Microsoft, PowerShell and Windows are trademarks of the Microsoft group of companies.
Other names may be trademarks of their respective owners. Houseguest is an independent project. It is
not affiliated with or endorsed by Oracle, BlackBerry or Microsoft.
