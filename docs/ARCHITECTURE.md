# Architecture (draft)

## Processes and threads

`houseguestd` (default mode) is two processes: a small supervisor and the worker. The worker has:

| Thread | Job |
|---|---|
| main | start-up, then `sigwait` for SIGHUP (statistics) and SIGTERM/SIGINT (stop) |
| resource manager pool (2-16) | `/host` and `/dev/houseguest` requests, at the caller's priority |
| houseguest-irq | receives the device interrupt as a pulse, acknowledges the host events, wakes waiting requests |
| houseguest-sync | every 10 s: clock check, IPv4 address |
| houseguest-shares | waits on the host for share changes (shared-folder function 22) |
| houseguest-run | waits on the host for `/Houseguest/Run` and `/Houseguest/Cancel` (guest-property notifications) |

## One read on /host

1. A program calls `read()`; the kernel sends the message to a pool thread of `houseguestd`.
2. The thread takes a per-request DMA buffer (512 KB, physically contiguous) and builds an HGCM call
   whose data buffer is a list of physical pages.
3. It writes the request's physical address (below 4 GB, from `/memory/below4G/ram/sysram`) to the
   VMMDev I/O port. The host answers "in progress".
4. The host finishes and raises the device interrupt; `InterruptAttachEvent` turns it into a pulse, the
   IRQ thread acknowledges the events and wakes the waiting thread (a 50 ms timer is only a fallback).
5. The thread copies the data into the caller's buffer (`resmgr_msgwrite`) before replying, because the
   DMA buffer goes back to the pool at once.

## Requests the host keeps

A request that takes longer than 30 s is cancelled (`HGCM_CANCEL2`). If the host does not confirm the
cancel, the request's memory is never used again, because the host might still write into it.
Notification waits (functions 6 and 22) have no time limit and their own HGCM clients.

## Running programs from /host

QNX opens a program for execute and maps it. The memory manager keeps its own open after the program
exits; `houseguestd` gives that open a host handle only while it reads, so Windows can replace or delete
the program at any time.

## After a crash

The worker publishes its HGCM client ids in a guest property that disappears with a VM reset. A new
worker disconnects those clients first, which makes the host close the files the old worker had open.
