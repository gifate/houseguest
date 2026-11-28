# Making a QNX 8.0 VM for Houseguest

This is step 2 of the Quick start in the [README](../README.md). Run it in the same Command Prompt as
step 1, where the SDP's `qnxsdp-env.bat` ran. If you already have a VM made with
`mkqnximage --type=vbox --ssh-ident=<your .pub>`, set `HOUSEGUEST_KEY` to the matching private key and
skip to step 3 there, with the VM's folder in place of `C:\qnxvm`.

## Before you start

- VirtualBox needs a host-only network with a DHCP server before `mkqnximage` can make the VM (the
  `mkqnximage` page in the QNX documentation says so). See first whether you have one:

  ```
  "C:\Program Files\Oracle\VirtualBox\VBoxManage" list dhcpservers
  ```

  It shows `Enabled:        Yes` for a DHCP server that is on. Only if it shows none, make one in
  VirtualBox Manager: Network, Host-only Networks, create one and enable its DHCP server.
- Use a key without a passphrase. Houseguest runs `ssh` without prompts (`BatchMode`), so a key that asks
  for a passphrase cannot log in.
- Give `mkqnximage` a TEMP folder whose path has no space and only ASCII letters. `echo %TEMP%` shows
  the path. TEMP is under your user folder, so a Windows user name with a space or non-ASCII letters puts
  them there. In that case, first type these lines in this window (any folder with a plain path will do):

  ```
  mkdir C:\qnxtmp
  set TEMP=C:\qnxtmp
  set TMP=C:\qnxtmp
  ```

  `houseguest setup` in step 3 does not need them: it finds a plain folder for its own `mkqnximage`.

## Make the VM

`mkqnximage` names the VirtualBox VM after the image's host name (`--hostname`; without it the name is
`noname`). Houseguest finds the VM by that name, so pick one that `VBoxManage list vms` does not show yet.
Below it is `hgvm`. A later `mkqnximage` in the same folder with another `--hostname` renames the VM; run
`houseguest setup` again after that, so the settings have the new name.

Start in a new folder (`mkdir` must not say that it already exists):

```
mkdir C:\qnxvm
cd /d C:\qnxvm
set "PATH=C:\Program Files\Oracle\VirtualBox;%PATH%"
VBoxManage list vms
ssh-keygen -t ed25519 -N "" -f hg_key
mkqnximage --type=vbox --hostname=hgvm --ssh-ident=hg_key.pub --run=-h --force
VBoxManage list vms
set HOUSEGUEST_KEY=C:\qnxvm\hg_key
```

`mkqnximage` starts only in an empty folder unless it gets `--force`. This folder already holds the key,
so the line needs `--force`. Without it, `mkqnximage` stops at once and makes nothing. `--force` changes
nothing else.

The quotes in the `set "PATH=..."` line keep the space in `Program Files` from splitting the line.
Write the paths in the arguments of `mkqnximage` with `/`, not `\`, and without spaces or non-ASCII
letters: keep the key in the VM folder as above, or give a relative path such as
`--ssh-ident=../keys/hg_key.pub`.

This makes the VM `hgvm` (default settings: 1 GB of RAM, 2 CPUs, the host-only network with DHCP) and
starts it without a window. `mkqnximage` first prints `Options changed` and is then quiet for a while;
wait until it prints the lines of the build (`Generating ...`, `Building disk . . .`), ends with
`For full list of options, run "mkqnximage --options"` and gives the prompt back. The second
`VBoxManage list vms` shows `"hgvm"` when the VM is there.

Now go back to step 3 of the Quick start and stay in this Command Prompt. A `set` line lasts only for its
window. `houseguest setup` saves the VM name, the key from `HOUSEGUEST_KEY` and the SDP folder in the
settings, so later windows find them.

## Settings

Settings live in `%USERPROFILE%\.houseguest\settings.json` (`setup` writes the VM name, the image folder,
the key and the SDP folder; `share add` and `share rm` the shares). `houseguest help` shows the file in
use. With the SDP folder there, `houseguest setup` and `houseguest test` also work in a window where
`qnxsdp-env.bat` did not run. These environment variables override the settings:

- `HOUSEGUEST_VM`: the VM name (default `qnxvm`)
- `HOUSEGUEST_KEY`: the ssh private key (default `%USERPROFILE%\.ssh\id_ed25519`)
- `HOUSEGUEST_USER`: the user on QNX (default `root`)
- `HOUSEGUEST_IP`: the VM's address, needed only before `houseguestd` has run once
- `HOUSEGUEST_SSH_OPTS`: more ssh options, separated by spaces
- `HOUSEGUEST_HOME`: another folder for the settings
- `QNX_SDP`: the SDP folder (not needed where `qnxsdp-env.bat` ran, or once `setup` has saved it)
- `VBOX_MSI_INSTALL_PATH`: the VirtualBox folder (its installer sets it)

## Turning off the run command

`houseguest run` starts commands as root on QNX. To turn it off, start `houseguestd -R`. Do it in the
Command Prompt of the Quick start, where `qnxsdp-env.bat` ran:

1. Turn the VM off with `houseguest down`. It writes the VM's disks out first; `mkqnximage` would turn a
   running VM off without that.
2. Open `local\snippets\post_start.custom` in your VM folder. Add a space and `-R` to the end of the
   line with `/system/bin/houseguestd`, and save the file.
3. Rebuild the image's system partition in the VM folder. Like `houseguest setup`, this empties `/data`
   in the VM. If `echo %TEMP%` shows a space or non-ASCII letters, first type the three lines
   from [Before you start](#before-you-start) in this window. `houseguest setup` finds a plain folder
   for its own `mkqnximage`, but this `mkqnximage` does not. (`mkdir` may say that the folder
   already exists; that is fine.)

   ```
   cd /d C:\qnxvm
   mkqnximage --build=s
   ```

4. Start the VM again with `houseguest up`. Now `houseguest status` shows that run is off: its `run`
   line says `off (-R): houseguest run uses ssh`.

With `-R`, `houseguest run` uses ssh. `houseguest setup` writes the `houseguestd` line again without
`-R`, so do these steps again after each `setup`. If you answer N to its question, `setup` changes
nothing.
