# Using Houseguest from a coding agent

This file is for AI coding agents (and people) who build QNX programs on Windows and want to run them
in a QNX 8.0 VirtualBox VM. Every step is one `houseguest` command; its exit status tells you whether it
worked.

## Check the setup

```
houseguest status --json
```

Read the JSON: `vm_state` must be `running`, `houseguestd` must be `ready` and `answers` must be `true`.
`shares` lists the Windows folders and their names under `/host`. `run` is `on` when `houseguest run`
needs no network; `off (-R)` means it was turned off and `houseguest run` uses ssh. Exit status: 0
ready, 2 houseguestd does not answer, 3 the VM is not running.

- VM not running: `houseguest up`
- houseguestd does not answer: `houseguest restart`
- anything else: `houseguest doctor` prints one line per problem with the fix

## Build on Windows, run on QNX

Work inside a shared folder, so the same files are under `/host/<name>` on QNX.

```
houseguest share add work C:\work
cd C:\work\app
qcc -Vgcc_ntox86_64 -o app main.c
houseguest run ./app --some-flag
```

`houseguest run` runs in the matching folder (`C:\work\app` is `/host/work/app`), passes stdout and
stderr through separately and exits with the program's exit status. It needs no network. Each word is
one argument; for pipes or `&&` use `houseguest run sh -c "make && ./app"`.

## Rules that save time

- Stdin is `/dev/null`. Commands must not wait for input.
- Up to 8 `houseguest run` commands may run at once.
- A command that does not end: `houseguest run --cancel` stops every command started by `houseguest run`.
- Save shell scripts with LF line endings; QNX does not run CRLF scripts.
- File names are not case-sensitive (Windows). `:` and `?` are not allowed in names.
- `/host` is not for deadline-critical paths; copy data to `/tmp` first if timing matters.
- `houseguest sh "<command>"` uses ssh and needs the VM's network; `houseguest run` does not.
- Outside every shared folder `houseguest run` runs in `/` and says so on stderr.
- With the VM off, `houseguest run`, `sh` and `restart` exit with 3 and print one line on stderr:
  `houseguest: the VM '<name>' is not running (houseguest up)`. Run `houseguest up` first.
- `houseguest setup` and `houseguest test` ask before they change the VM. An agent cannot answer, so they
  stop unless you pass `--yes`. Pass it only when the user asked for that step: `setup` empties `/data`
  in the VM, and `test` resets the VM and unplugs its network cable for a while.

More: [README.md](README.md), [docs/LIMITS.md](docs/LIMITS.md).
