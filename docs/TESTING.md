# Testing

The tests check Houseguest's own behaviour on a real VM. They print one PASS or FAIL line per check; a
missing line, an unexpected line or a failing command counts as a failure, and the result count must
match the number the script expects.

From the repository folder, with `QNX_SDP` set and the VM up (`houseguest up`):

```
powershell -ExecutionPolicy Bypass -File tools\dev-deploy.ps1 -NoStart
powershell -ExecutionPolicy Bypass -File tests\run_rw.ps1
powershell -ExecutionPolicy Bypass -File tests\run_break.ps1
```

`dev-deploy.ps1` builds and copies the programs to `/data/home/root` (`-NoStart`: the tests start
houseguestd themselves). Logs go to `tests\results\`.

- `run_rw.ps1`: SHA-256 both ways for 0 bytes to 64 MB and every size from 0 to 4097 bytes, single
  reads and writes around the 512 KB transfer size, offsets past 4 GB, a 4 GB `read()`, append,
  truncate, pread/pwrite, rename, rmdir, `rm -r`, error numbers, names with spaces and Japanese, 1,000
  files, 8 parallel writers, listings while 11 other threads use `/host`, Ctrl+C in a 256 MB read,
  programs run from the share and replaced on Windows (also with the same size and time stamp), the
  daemon started without flags, and interrupt counters.
- `run_break.ps1`: the `houseguest` command (share, up, run with output, errors, exit status, long and
  Japanese output, status and `--json`, doctor on four broken setups), output streaming, cancelling a
  job, SIGTERM, `kill -9` of the worker and of everything, shares removed and added, clock jumps of an
  hour and an 800 ms slew, a cancelled HGCM request, 10 VM resets, and the VM with its network cable
  unplugged. It shares `tests\work\share-up`, kills houseguestd and resets the VM.

Each script also proved that it can fail: the new checks were run against the code before the fixes
they guard, and the counters were checked with a build that never wakes on interrupts.
