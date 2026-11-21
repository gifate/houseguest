# Limits

Tested with Windows 11, VirtualBox 7.2.22, QNX SDP 8.0.6 and x86_64 VMs with 1 GB and 5 GB of RAM.
Anything else is untested.

## The host is Windows

- A file open on either side cannot be deleted or renamed over until it is closed ("Permission denied"
  on QNX). A folder cannot be removed while something has it open on Windows.
- Names are not case-sensitive. Names with `:` or `?` are refused ("Illegal byte sequence"); Windows
  drops a trailing dot or space. There are no symbolic or hard links.
- A shell script saved on Windows with CRLF line endings does not run on QNX; save it with LF.
- Permissions are not enforced: every file shows as `rwx` for everyone, and `chmod`/`chown` succeed
  without changing anything (so `cp -p`, `tar` and `chmod +x` work). Any QNX user can read and write.

## File system

- `fcntl()` locks work only within one process. Shared writable `mmap()` of a host file is not supported.
- Small differences from a local file system: `O_APPEND` set later with `fcntl()` has no effect;
  `UTIME_OMIT` sets the time to 0 on a file opened without write access; opening `file/` does not fail
  with `ENOTDIR`.
- `/host` speed depends on Windows and VirtualBox. Do not put it on a deadline-critical path.

## Running commands

- `houseguest run` runs commands as root, like the ssh access mkqnximage images already give. Start
  `houseguestd -R` to turn it off; `houseguest run` then falls back to ssh.
- One `houseguest run` job at a time. No input (stdin is `/dev/null`); use `houseguest sh` for
  interactive work, which needs the network.

## Recovery

- If the worker is killed, the supervisor starts a new one within about a second; it disconnects the old
  one's host connections, so Windows releases the files QNX had open. If both the supervisor and the
  worker are killed, `houseguest status` says houseguestd does not answer; `houseguest restart` fixes it.
- `slay houseguestd` (SIGTERM) stops it cleanly.

## VirtualBox only

VMware uses a different guest protocol (HGFS) and is not supported. VirtualBox 6.0 or later is needed
for share changes to reach QNX at once (older hosts are checked when a share is used).
