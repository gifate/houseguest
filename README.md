# Houseguest

Shared folders and guest services for QNX 8.0 on VirtualBox.

Houseguest lets a QNX 8.0 virtual machine running in VirtualBox on Windows read and write Windows folders
directly. Save a file on Windows and it is there under `/host` on QNX; build a program on Windows and run
it on QNX without copying it. Houseguest also keeps the QNX clock on the host's time and tells Windows the
VM's IP address and when it is ready.

It has two halves:

- **houseguestd**, a QNX program that drives VirtualBox's virtual device for guests (the VMMDev, PCI
  `80EE:CAFE`) and serves the host's shared folders as a QNX resource manager under `/host/<share>/`.
- **houseguest**, a Windows command (PowerShell 5.1, nothing to install) that starts the VM, shares a
  folder, waits for houseguestd and runs programs on QNX.

```
C:\work\hello> houseguest up
ready: QNX at 192.168.56.103 sees C:\work\hello as /host/hello
C:\work\hello> houseguest run .\hello
Hello from QNX!
```

## Why

`mkqnximage` makes VirtualBox VMs for QNX 8.0, but the only ways to move files in and out are scp and
sftp, so every change means build, copy, run. VirtualBox offers shared folders, a host clock and guest
properties through its Guest Additions, which exist for Windows, Linux and a few others, not for QNX.
Houseguest plays that role for QNX: the copy step disappears.

## Requirements

- Windows 10 or 11 with Windows PowerShell 5.1 and the OpenSSH client (both built in)
- VirtualBox 7 (tested with 7.2.22)
- QNX Software Development Platform 8.0 for x86_64 targets (tested with the 8.0.6 update): `qcc`,
  `mkqnximage`
- A QNX 8.0 x86_64 VM made with `mkqnximage --type=vbox` (tested with 1 GB of RAM and 2 CPUs)

## Quick start

1. **Build.** In a Command Prompt, in the repository folder, after running your SDP's
   `qnxsdp-env.bat` (or `set QNX_SDP=<your SDP folder>`, which build.cmd then uses):

   ```
   .\build.cmd
   ```

   This makes `out\houseguestd`, `out\hgprobe` (diagnostics) and the test tools `out\hgtest` and
   `out\hgrace`. Two `-Wformat-truncation` warnings in `tests\hgtest.c` are harmless.

2. **Make a VM** (skip if you have one). Houseguest uses ssh with a key for `houseguest run`:

   ```
   ssh-keygen -t ed25519
   mkdir C:\qnxvm
   cd C:\qnxvm
   set PATH=C:\Program Files\Oracle\VirtualBox;%PATH%
   mkqnximage --type=vbox --ssh-ident=%USERPROFILE%\.ssh\id_ed25519.pub --run=-h
   ```

3. **Put houseguestd into the image** and rebuild its system partition. houseguestd then starts at every boot.
   The rebuild also recreates the data partition, so anything you put in `/data` is gone.

   ```
   host\houseguest.cmd image C:\qnxvm
   cd C:\qnxvm
   mkqnximage --build=s --run=-h
   ```

4. **Use it.** Put `tools` on your PATH (or call `host\houseguest.cmd`). If your key is not
   `%USERPROFILE%\.ssh\id_ed25519` or the VM is not called `qnxvm`, set `HOUSEGUEST_KEY` / `HOUSEGUEST_VM`
   (Command Prompt: `set HOUSEGUEST_KEY=C:\keys\qnx_ed25519`; PowerShell:
   `$env:HOUSEGUEST_KEY = "C:\keys\qnx_ed25519"`). Build your program on Windows with `qcc` in the folder
   you share, then run it on QNX:

   ```
   cd C:\work\hello
   qcc -Vgcc_ntox86_64 -o hello hello.c
   houseguest up
   houseguest run .\hello arg1 arg2
   houseguest status
   ```

## The houseguest command

| Command | What it does |
|---|---|
| `houseguest up [folder] [-Name share]` | Starts the VM if needed (no window), shares the folder (default: the current one) for this run of the VM, waits until houseguestd says ready, then checks once that QNX really sees `/host/<share>` |
| `houseguest run <file> [args...]` | Runs a program that sits in a shared folder, on QNX, from that folder; returns its exit status |
| `houseguest sh "<command>"` | Runs a shell command on QNX |
| `houseguest status` | houseguestd's state; exit status 0 only if houseguestd answers |
| `houseguest share <folder> [-Name share] [-ReadOnly]` / `houseguest unshare <share>` | Shares or unshares a folder while the VM runs; houseguestd picks the change up by itself |
| `houseguest restart` | Restarts houseguestd on QNX |
| `houseguest image <mkqnximage dir>` | Adds houseguestd to a mkqnximage VirtualBox image (then `mkqnximage --build=s`) |
| `houseguest down` | Shuts the VM down |

Settings (environment variables): `HOUSEGUEST_VM` (VM name, default `qnxvm`), `HOUSEGUEST_KEY` (ssh private
key, default `%USERPROFILE%\.ssh\id_ed25519`), `HOUSEGUEST_USER` (default `root`), `HOUSEGUEST_IP` (only needed
before houseguestd has ever run), `HOUSEGUEST_SSH_OPTS`. The VM's address comes from houseguestd itself, not from
an address scan.

## On QNX

```
houseguestd [-d] [-v] [-t sec] [-m /host]
```

Without options houseguestd prints one "ready" line and becomes a daemon. `-d` keeps it in the foreground,
`-v` logs every request, `-t` sets the seconds between clock and address checks (0 leaves the clock
alone), `-m` changes the mount point.

- `/host/<share>/...` — the shared folders: read, write, create, mkdir, rm (also `rm -r`), rename,
  truncate, times, `df`, and running programs straight from the share
- `cat /dev/houseguest` — status: host version, interrupts, shares in use, address, clock difference
- Guest properties, readable on Windows with `VBoxManage guestproperty enumerate qnxvm --patterns "/Houseguest/*"`:
  `/Houseguest/Status` (`ready` / `stopped`), `/Houseguest/Version`, `/Houseguest/IP`, `/Houseguest/Stats`
  (counters, refreshed on `slay -s SIGHUP houseguestd`)
- Clock: a difference of 2 s or more (100 ms at start) is set at once; smaller ones are slewed with
  `ClockAdjust()`, so time never jumps backwards in normal running

## How it works

```
 Windows                              |  QNX 8.0 (VirtualBox VM)
                                      |
 houseguest.cmd --- ssh ---------------->|  your program in /host/<share>
      |                               |        |  open/read/write/readdir (messages)
 VBoxManage (shares, properties)      |  houseguestd: resource manager on /host  (iofunc, thread pool)
      |                               |        |  HGCM calls: shared folders, guest properties
 VirtualBox VMMDev  <---- I/O port: request (physical address) --|
 (PCI 80EE:CAFE)    ----- interrupt -> pulse -> wake waiters --->|  houseguestd IRQ thread
```

houseguestd finds the VMMDev with `libpci` and attaches to it as owner, gets I/O privilege with
`ThreadCtl(_NTO_TCTL_IO_LEVEL)`, and submits requests by writing their physical address to the device's I/O
port. Requests and buffers live in physically contiguous memory below 4 GB (typed memory
`/memory/below4G/ram/sysram`, `mem_offset64()`); data goes to the host as lists of physical pages, up to
512 KB per call. Completions arrive by interrupt: `InterruptAttachEvent()` turns the device's interrupt
into a pulse, a thread acknowledges the device and wakes the waiting request; a 50 ms timer is only a
fallback, and a request the host never finishes is cancelled after 30 s.

The file system is a QNX resource manager (`resmgr_attach()` on `/host`, a `dispatch` thread pool, the
`iofunc` layer). Directories are listed in one go and copied into the reply before the handler returns,
because each thread's DMA buffer is reused at once. The host keeps no directory open between reads
(Windows cannot remove an open directory). Programs run from the share: QNX opens them for execute and
maps them, so houseguestd gives the memory manager's own open a lazy host handle; Windows can still replace
or delete a program after it ran.

| File | QNX parts it uses |
|---|---|
| `src/vmmdev.c` | `libpci` (`pci_device_find`, `pci_device_attach` as owner, `pci_device_read_ba`), `ThreadCtl(_NTO_TCTL_IO_LEVEL)`, `mmap_device_io`, `out32`, `posix_typed_mem_open`, `mem_offset64`, `InterruptAttachEvent`, `MsgReceivePulse`, `InterruptUnmask` |
| `src/houseguestd.c` | `resmgr_attach`, `dispatch_create_channel`, `thread_pool_create`, `iofunc_*` (OCBs, attributes, `iofunc_ocb_calloc` hook for mmap), `resmgr_msgwrite`/`resmgr_msgget`, `MsgInfo` (`_NTO_MI_UNBLOCK_REQ` to stop long reads on Ctrl+C), `_IO_XTYPE_READDIR`, `DCMD_FSYS_STATVFS`, `ClockAdjust`, `ClockPeriod`, `procmgr_daemon`, `sigwait` |
| `src/shfl.c`, `src/guestprop.c` | HGCM services `VBoxSharedFolders` and `VBoxGuestPropSvc` |
| `src/hgprobe.c` | diagnostics: `hgprobe info`, `time`, `shares`, `ls`, `prop-get`, `hgcm-timeout` |
| `image/snippets/` | `mkqnximage` snippets: install houseguestd and start it at boot |
| `host/houseguest.ps1` | the Windows command |

## Behaviour to know

- Windows rules apply. A file open on either side cannot be deleted or renamed over until it is closed
  ("Permission denied" on QNX). Names with `:` or `?` are refused (`Illegal byte sequence`); Windows drops
  a trailing dot or space. There are no symbolic or hard links.
- Permissions are not enforced: every file shows as `rwx` for everyone, and `chmod`/`chown` succeed
  without changing anything (so `cp -p`, `tar` and `chmod +x` work). Any QNX user can read and write.
- `fcntl()` locks work within one process only; shared writable `mmap()` of a host file is not
  supported.
- If houseguestd is killed with `kill -9`, files that QNX had open stay locked on Windows until the VM
  restarts, and `/Houseguest/Status` still says `ready`; `houseguest status` and `houseguest up` ask QNX
  directly, and `houseguest restart` brings `/host` back. `slay houseguestd` (SIGTERM) is clean.
- A share removed while in use fails at once with `No such file or directory`; added back, it works
  again without restarting houseguestd.
- Tested with a 1 GB VM; VMs with more than 4 GB of RAM are untested.

## Tests

The tests run from Windows against a running VM made as in the quick start, from the repository folder,
with `QNX_SDP` and (if needed) `HOUSEGUEST_KEY` / `HOUSEGUEST_VM` set as above. First build and copy the
programs to `/data/home/root` on QNX (`-NoStart`: do not start houseguestd from there; the tests start it
themselves):

```
powershell -ExecutionPolicy Bypass -File tools\dev-deploy.ps1 -NoStart
powershell -ExecutionPolicy Bypass -File tests\run_rw.ps1      # about 1 minute, log in tests\last_rw.log
powershell -ExecutionPolicy Bypass -File tests\run_break.ps1   # about 3 minutes, log in tests\last_break.log
```

The tests share folders under `tests\work\` with the VM as `hgtest`, `hgro` and `hgup` (until the VM
stops), restart houseguestd, move the QNX clock, and `run_break.ps1` resets the VM 10 times. Every result
is a PASS or FAIL line; a missing result, an unexpected line or a failing command counts as a failure. `run_rw.ps1` starts houseguestd the default way and checks: SHA-256 both ways for sizes 0 to
64 MB and every size from 0 to 4097 bytes, single reads and writes around the 512 KB transfer size,
offsets past 4 GB, append, truncate, pread/pwrite, rename, rmdir, `rm -r`, error numbers, names with
spaces and Japanese, 1,000 files, 8 parallel writers, directory listings while 11 other threads use
`/host`, Ctrl+C in the middle of a 256 MB read, running a program from the share and replacing it on
Windows (also with the same size and time stamp), that the shell gets control back and SIGHUP does not
stop the daemon, and that completions come by interrupt. `run_break.ps1` checks the `houseguest` command,
SIGTERM, `kill -9`, a share removed and added back, clock jumps and slewing, an HGCM request that is
cancelled, and VM resets.

## Repository

```
src/        houseguestd, hgprobe and the VMMDev / HGCM / shared-folder layers (C, QNX 8.0)
tools/      houseguest.cmd / houseguest.ps1 (Windows), common.ps1, dev-deploy.ps1
image/      mkqnximage snippets
tests/      hgtest.c, hgrace.c (QNX side), run_rw.ps1, run_break.ps1, qnx_rw.sh
build.cmd   builds everything into out\ (QNX binaries are not kept in the repository)
```

## How it was made

Houseguest was written with an AI coding assistant (Anthropic's Claude) doing most of the typing, during
the QNX Global Hackathon. The author chose the problem and the scope, decided the design questions and
how each part is proven on a real VM, and reviewed the findings of a separate AI review. The tests above
are how the result was checked.

## License and trademarks

MIT, see `LICENSE`. Two headers follow interfaces Oracle published under the MIT license; see
`THIRD-PARTY-NOTICES.md`.

Houseguest is an independent project, not affiliated with or endorsed by Oracle, Microsoft or BlackBerry.
It works with Oracle VirtualBox. Oracle, Java, MySQL, and NetSuite are registered trademarks of Oracle
and/or its affiliates. QNX is a trademark of BlackBerry Limited. Windows is a trademark of the Microsoft
group of companies. Other names may be trademarks of their respective owners.
