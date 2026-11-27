# Architecture

![Parts of Houseguest](houseguest-parts.svg)

Houseguest has a Windows side (`host\houseguest.ps1`, called through `houseguest.cmd`) and a QNX side
(`houseguestd`, from `src\`). They meet in two places that VirtualBox provides: the VMMDev, a PCI device
(80EE:CAFE) every VirtualBox VM has, and `VBoxManage`, which sets guest properties and shared folders.

## Processes and threads

`houseguestd` (default mode) is two processes: a small supervisor and the worker. The worker has:

| Thread | Job |
|---|---|
| main | start-up, then `sigwait` for SIGHUP (statistics) and SIGTERM/SIGINT (stop) |
| resource manager pool (2-16) | `/host` and `/dev/houseguest` requests, at the caller's priority |
| houseguest-irq | receives the device interrupt as a pulse at priority 21, acknowledges the host events, wakes waiting requests |
| houseguest-sync | every 10 s: clock check, IPv4 address |
| houseguest-shares | waits on the host for share changes (shared-folder function 22) |
| houseguest-run | waits on the host for `/Houseguest/Run` and `/Houseguest/Cancel` (guest-property notifications) |
| one per job | runs a `houseguest run` command and copies its output to the host |

## One read on /host

1. A program calls `read()`; the kernel sends the message to a pool thread of `houseguestd`. The thread
   runs at the priority of the program that sent it (QNX message passing passes the priority on).
2. The thread takes a per-request DMA buffer (512 KB, physically contiguous) and builds an HGCM call
   whose data buffer is a list of physical pages.
3. It writes the request's physical address (below 4 GB, typed memory from `/memory/below4G`) to the
   VMMDev I/O port. The host answers "in progress".
4. The host finishes and raises the device interrupt. `InterruptAttachEvent` turns it into a pulse for
   the IRQ thread, which runs at priority 21. It acknowledges the events and wakes the waiting thread.
   A 50 ms timer is only a fallback; the statistics count how often it fired.
5. The thread copies the data into the caller's buffer (`resmgr_msgwrite`) before replying, because the
   DMA buffer goes back to the pool at once.

From step 3 on, the time a request takes depends on Windows and VirtualBox, not on QNX priorities.

## Requests the host keeps

An ordinary request that takes longer than 30 s is cancelled (`HGCM_CANCEL2`). If the host does not
confirm the cancel, the request's slot and its data buffer are never used again, because the host might
still write into them. `/dev/houseguest` counts these (`timeouts`, `lost`, `ctx_kept`).

The two notification waits (functions 6 and 22) have no time limit, their own HGCM clients and fixed
request buffers. Those buffers live in a named shared memory object, `/dev/shmem/houseguestd-waits`,
made from contiguous typed memory below 4 GB (`shm_ctl` with `SHMCTL_TYMEM`). The object stays until the
VM reboots, so its pages stay allocated even if every `houseguestd` process is killed while the host
still holds a wait. The worker lists its waits and clients in `/dev/shmem/houseguestd.state`.

- On SIGTERM the worker cancels both waits, then disconnects all four of its clients, and writes
  "stopped" into the state file.
- After `kill -9`, the next worker reads the state file and does the same for the old worker before it
  uses the device. Cancelling comes first: disconnecting a client completes its waits, and the host
  would write the answers into the old request memory.

## Running commands (houseguest run)

Windows writes `jobs\<id>.job` (folder and command) into a small share `hg-run` and sets the guest
property `/Houseguest/Run` to `<id>`. The run thread gets the id from the notification itself and
passes the time stamp of each notification back, so ids written one right after another are all seen.
Each job runs in its own thread: `/bin/sh -c` in its own process group, with stdout and stderr written to
`out\<id>.out` and `out\<id>.err` through HGCM as they arrive, and the exit status to `out\<id>.rc` at
the end. `hg-run` is used only inside `houseguestd`; it does not appear under `/host`. A cancel (the
job id, or `*` for all) sends SIGINT to the job's process group, then SIGKILL after 2 s. A cancel that
arrives before the process exists is kept and applied right after it starts.

## Running programs from /host

QNX opens a program for execute and maps it. The memory manager keeps its own open after the program
exits; `houseguestd` gives that open a host handle only while it reads, so Windows can replace or delete
the program at any time.

## Errors from Windows

Windows reports "path not found" both when a folder is missing and when a parent is a file;
`houseguestd` looks at the parent and returns `ENOTDIR` for the second case. Other host status codes are
mapped to `errno` in `src\shfl.c` (`sf_errno`).
