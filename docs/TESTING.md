# Testing

The tests check Houseguest's own behaviour on a real VM. They print one PASS or FAIL line per check; a
missing line, an unexpected line or a failing command counts as a failure, and the result count must
match the number the script expects. A script exits with status 0 only if every check passed.

In the Command Prompt of the README's Quick start, or a later one with its `set PATH` line, after
`houseguest setup` (it saves the SDP folder the build needs) and with the VM up (`houseguest up`):

```
houseguest test
```

It says what it will do and asks first (`--yes` skips the question; with no console to answer, as from a
script or an agent, it stops unless `--yes` is given). It builds the test programs, copies them to
`/data/home/root` on the VM over ssh (`tools\dev-deploy.ps1 -NoStart`), then runs `tests\run_rw.ps1` and
`tests\run_break.ps1`. `run_break.ps1` resets the VM 10 times and unplugs its network cable for a while;
the cable is plugged back in at the end, also after a failure. On the PC it was tested on (VirtualBox
7.2.22, a VM with 1 GB of RAM), the whole run takes about 7 minutes: about 1 minute for `run_rw.ps1`
and about 6 minutes for `run_break.ps1`. Leave the window open until both `SUMMARY` lines are printed.

The scripts keep their own settings in `tests\work`, but they test only the VM your settings name
(`houseguest test` passes it as `-Vm`). If that VM is not running, or `-Vm` names another one, they stop
before they touch anything: they never start a VM. At the end `houseguest test` puts your shares back.

Each script writes two logs to `tests\results\`: `<date>-rw.log` and `<date>-break.log` with the PASS and
FAIL lines only, and `.info.log` files that also have INFO lines (times, counts, byte numbers). The head
of each log names the commit, the VirtualBox version, the VM's memory, the QNX release and the SHA-256
(all 64 hex digits) of `out\houseguestd`, the `houseguestd` that was built.

- `run_rw.ps1`: SHA-256 both ways for 0 bytes to 64 MB and every size from 0 to 4097 bytes, single
  reads and writes around the 512 KB transfer size, offsets past 4 GB, a 4 GB `read()`, append,
  truncate, pread/pwrite, rename, rmdir, `rm -r`, error numbers, names with spaces and Japanese, 1,000
  files, 8 parallel writers, listings while 11 other threads use `/host`, Ctrl+C in a 256 MB read,
  programs run from the share and replaced on Windows (also with the same size and time stamp), the
  daemon started without flags (supervisor and worker), and the interrupt counters.
- `run_break.ps1`: the `houseguest` command (share, up, run with output, errors, exit status, long and
  Japanese output, status and `--json`, doctor on four broken setups), output streaming, a second run
  and `status` while a long job runs, cancelling a job, Ctrl+C sent to the console of `houseguest run`,
  `run --cancel`, a job too long to run, SIGTERM and what it leaves on the host, `kill -9` of the worker
  and of everything, 20 restarts in a row, shares removed and added, clock jumps of an hour and a slew,
  a cancelled HGCM request, a run whose VM is reset, 10 VM resets, a folder with a Japanese name across
  `down` and `up`, and the VM with its network cable unplugged. It checks first that the VM image runs
  the `houseguestd` that was just built. It also checks that `setup` and `test` stop and ask for
  `--yes` when nobody can answer their question, that `setup` answered N changes nothing in the VM
  folder (a `-R` added to the `houseguestd` line stays), that `status` and `status --json` say when
  run is off (`houseguestd -R`), that `run` says so when it runs outside every shared folder, that
  `down` turns the VM off and says so, that `run`, `sh` and `restart` on the VM that is off say only
  that it is not running and exit with 3, and that `houseguest help` shows the settings file in use and
  the same environment variables as [SETUP.md](SETUP.md). It checks that `houseguest doctor` in a
  window without `qnxsdp-env.bat` finds the SDP folder and the key that `setup` saved. It checks that
  `setup` gives the SDP's tools a plain TEMP and TMP when the user's have a space, Japanese letters or
  an accented letter such as é (`mkqnximage` cannot use a space or Japanese letters there), and that
  `test` does the same for its scripts (on a Japanese PC, `Add-Type` cannot compile in a TEMP with é).
  Both use the VM folder when neither TEMP nor the Houseguest folder has a plain path. `setup` runs
  `mkqnximage` in the short name of a VM folder with a space. Last, it checks that the first
  `houseguest sh` prints no known-hosts warning while a changed host key still stops ssh, also when
  the settings folder has a space or an accented letter in its path (as under a user name like
  "First Last").

Each script also proved that it can fail. The checks added after a review were run against the code
before the fix they guard, and the interrupt counters were checked with a build that never wakes on
interrupts. The small `tests\check_*.ps1` scripts repeat single checks so they can be broken on purpose
quickly. The checks of the `houseguest` command run the command itself, the way a person types it, so a
check fails when the command stops doing its part. `check_test_vm.ps1` checks that the scripts above use the user's
VM and stop otherwise (it uses VM names that do not exist, so it starts nothing). `check_help.ps1` and
`check_setup_no.ps1` need no VM and no SDP (`check_setup_no.ps1` answers N in a console of its own,
with a stand-in VM folder in `tests\work`). `check_sdp.ps1` and `check_temp.ps1` need VirtualBox, but
no VM and no SDP. They run `houseguest setup --yes` and `houseguest test --yes` with stand-ins
(`tests\standin.ps1`): this clone's `host\houseguest.ps1` and `host\common.ps1` next to a `build.cmd`
that builds nothing, a stand-in SDP and `mkqnximage` that print the TEMP they got, and a VM name that
VirtualBox does not have. `check_ssh_quiet.ps1` and `check_status_run.ps1` need the VM up;
`check_status_run.ps1` restarts `houseguestd` with `-R`, then without flags. One step of
`check_ssh_quiet.ps1` runs ssh itself: the form for a settings folder with a space and no short name,
which `houseguest sh` uses only on a drive without short names. `check_vm_off.ps1` needs the VM off
(`houseguest down`; it checks that the VM is still off afterwards). `check_temp.ps1` and
`check_sdp.ps1` need a folder with a plain path for their stand-ins: `tests\work` in the clone, else
TEMP, else the VM folder (or their short names). When the clone's path has a space or Japanese letters,
`check_temp.ps1` says on an INFO line which one it used. If none of them is plain, they print one FAIL
line that says to clone Houseguest to a plain path such as `C:\qnx\houseguest`.
