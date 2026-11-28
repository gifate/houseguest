# Limits

Tested with Windows 11, VirtualBox 7.2.22, QNX SDP 8.0.6 and x86_64 VMs made by `mkqnximage --type=vbox`
with 1 GB and 5 GB of RAM. Anything else is untested, including:

- a PC where Hyper-V, WSL2 or memory integrity runs under Windows (VirtualBox then runs on top of
  that hypervisor; `houseguest doctor` prints a note when one is present),
- saved VM states and paused VMs,
- images that use SLM or security policies (`mkqnximage --policy`).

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
- A program that is running from `/host` can be replaced on Windows; the running copy keeps working
  and the next start runs the new file.

## Running commands

- `houseguest run` runs commands as root, like the ssh access mkqnximage images already give. To turn
  it off, see the end of [SETUP.md](SETUP.md); `houseguest run` then uses ssh.
- Up to 8 `houseguest run` commands at a time. No input (stdin is `/dev/null`); use `houseguest sh` for
  interactive work, which needs the network.
- Each word after `houseguest run` is passed as one argument. For pipes, `&&` or redirection, run a shell:
  `houseguest run sh -c "make && ./app"`.
- Ctrl+C stops the command on QNX too. In a Command Prompt, cmd.exe then asks "Terminate batch job
  (Y/N)?"; either answer is fine, the command has already stopped. `houseguest run --cancel` stops every
  command started by `houseguest run`, for example after a window was closed.
- Shared folders are added each time by `houseguest up`. Start the VM with `houseguest up`, not from
  VirtualBox Manager.

## Recovery

- If the worker is killed, the supervisor starts a new one at once. The new worker cancels what the old
  one left waiting on the host and disconnects its host connections, so Windows releases the files QNX
  had open.
- A `houseguest run` started before the new worker is up ends with 125 ("houseguestd stopped or was
  restarted"). Wait until `houseguest status` shows houseguestd ready, then run the command again.
- If both the supervisor and the worker are killed, `houseguest status` says houseguestd does not answer
  and `houseguest restart` brings it back.
- `slay houseguestd` (SIGTERM) stops it cleanly: nothing is left waiting on the host.

## VirtualBox only

VMware uses a different guest protocol (HGFS) and is not supported. VirtualBox 6.0 or later is needed
for share changes to reach QNX at once (older hosts are checked when a share is used).
