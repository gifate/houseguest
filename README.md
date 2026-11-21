# Houseguest

Shared folders, clock sync and a run command that needs no network, for QNX 8.0 guests on VirtualBox.
Save a file on Windows and QNX sees it under `/host`; build on Windows and run it on QNX without copying.

```
C:\work\hello> houseguest up
C:\work -> /host/work
clock: QNX is in step with the host
ready: QNX at 192.168.56.103
C:\work\hello> houseguest run ./hello
Hello from QNX 8.0.0 on x86pc
```

## For judges

1. Watch the video (link on the Devpost page).
2. Read the test logs in `tests/results/` (every check prints one PASS or FAIL line).
3. Run it: Windows 11 with VirtualBox 7 and the QNX SDP 8.0.

## Quick start

You need a QNX 8.0 x86_64 VM made with `mkqnximage --type=vbox --ssh-ident=<your .pub>` (see
[docs/SETUP.md](docs/SETUP.md) if you do not have one) and a Command Prompt where the SDP's
`qnxsdp-env.bat` ran (or `set QNX_SDP=<SDP folder>`). Keep the repository in a path without spaces.

```
git clone https://github.com/gifate/houseguest C:\qnx\houseguest
set PATH=C:\qnx\houseguest\host;%PATH%
houseguest setup C:\qnxvm
houseguest share add work C:\work
houseguest up
cd C:\work\hello
qcc -Vgcc_ntox86_64 -o hello hello.c
houseguest run ./hello
```

`setup` builds `houseguestd` with `qcc`, adds it to the VM image with mkqnximage snippets and rebuilds the
image's system partition (this empties `/data` in the VM; it asks first). `houseguest doctor` checks
VirtualBox, the VM and its network, the SDP and the ssh key, and says how to fix each problem.

## What you get

- `/host/<share>/` on QNX: read, write, create, rename, delete, `rm -r`, `df`, and run programs in place.
- `houseguest run`: runs a command on QNX from the matching folder, with its output and exit status.
  It needs no network: the job goes through a guest property and a small share.
- The QNX clock follows the host clock (slewed with `ClockAdjust`, set at once after a jump).
- Windows sees the VM's state: `houseguest status`, and the guest properties `/Houseguest/*`.
- `houseguestd` restarts itself if killed; `houseguest doctor` names what is missing.

## How it works

```
 Windows                               |  QNX 8.0 (VirtualBox VM)
 houseguest.cmd --- VBoxManage -------->|  guest properties  <-- notifications --+
       |   (shares, /Houseguest/Run)    |                                       |
 VirtualBox VMMDev (PCI 80EE:CAFE) <-- I/O port: request address --- houseguestd (resource manager /host)
       ---- interrupt -> pulse -> thread wakes the waiting request ---->  ^ open/read/write from programs
```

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
| `posix_typed_mem_open` (`/memory/below4G/ram/sysram`), `mem_offset64` | src/vmmdev.c | contiguous request memory below 4 GB |
| `InterruptAttachEvent`, `MsgReceivePulse`, `InterruptUnmask` | src/vmmdev.c | host completions as interrupt pulses |
| `resmgr_attach` (`_RESMGR_FLAG_DIR`), `iofunc_*`, `_IO_XTYPE_READDIR`, `DCMD_FSYS_STATVFS` | src/houseguestd.c | the `/host` file system |
| `ClockAdjust`, `ClockPeriod`, `clock_settime` | src/houseguestd.c | keep the clock on host time |
| `procmgr_daemon`, `fork`/`waitpid` supervisor, `posix_spawn` with process groups | src/houseguestd.c | daemon, restart after a crash, `houseguest run` jobs |
| mkqnximage snippets | image/snippets/ | start with the VM image |
| `qcc -Vgcc_ntox86_64` | build.cmd | build |

Requests on `/host` run at the caller's priority (the receiving thread inherits it; seen with `pidin`).

## Tested with, and limits

Tested with Windows 11, VirtualBox 7.2.22, QNX SDP 8.0.6, x86_64 VMs with 1 GB and 5 GB of RAM. Other
versions are untested. VirtualBox only: VMware uses a different guest protocol. Windows rules apply to
names, open files and permissions. `/host` speed depends on Windows; keep it off deadline-critical paths.
Details: [docs/LIMITS.md](docs/LIMITS.md).

Related work: passerelle (QEMU, virtio 9P and virtiofs), qnx-hostshare (QEMU, read-only virtio-9p),
qnxrun (QEMU, serial transfer), and MINIX 3's vbox and vbfs (2012, the same VirtualBox device driven from
user space). Houseguest takes the VirtualBox route: the VMMDev and its shared-folder protocol.

## Tests

`houseguest test` (or `tests\run_rw.ps1` and `tests\run_break.ps1`) runs on a real VM and writes logs to
`tests\results\`: file data both ways from 0 bytes to 64 MB, names, 1,000 files, parallel writers,
listings under load, Ctrl+C in a read, programs replaced on Windows, the run command, recovery after
`kill -9`, shares removed and added, clock jumps, no network, VM resets. See [docs/TESTING.md](docs/TESTING.md).

## License and provenance

MIT (`LICENSE`). The shared-folder interface follows Linux headers Oracle published under MIT; see
`THIRD-PARTY-NOTICES.md`. VMMDev.h and shflsvc.h are MIT, but they include headers under GPL-3.0 or
CDDL-1.0, so this project defines the wire structures itself.

## How this was built

Houseguest was written with an AI coding assistant (Anthropic's Claude) doing most of the typing. The
author chose the problem and scope, made the design decisions, and decided how each part is proven on a
real VM; a separate AI reviewed the work, and its findings were fixed and turned into tests.

Oracle and VirtualBox are trademarks or registered trademarks of Oracle and/or its affiliates. QNX is a
trademark of BlackBerry Limited. Windows is a trademark of the Microsoft group of companies. Houseguest
is an independent project. It is not affiliated with or endorsed by any of them.
