# Making a QNX 8.0 VM for Houseguest

Houseguest uses a VM made by `mkqnximage`, which comes with the QNX SDP 8.0. If you have one, skip to
`houseguest setup` in the README.

## Before you start

- VirtualBox needs a host-only network with a DHCP server before `mkqnximage` can make the VM (the
  `mkqnximage` page in the QNX documentation says so). In VirtualBox Manager: Network, Host-only Networks,
  create one and enable its DHCP server.
- Use a key without a passphrase. Houseguest runs `ssh` without prompts (`BatchMode`), so a key that asks
  for a passphrase cannot log in.

## Make the VM

`mkqnximage` names the VirtualBox VM after the image's host name (`--hostname`; without it the name is
`noname`). Houseguest finds the VM by that name, so pick one that `VBoxManage list vms` does not show yet.
Below it is `hgvm`. A later `mkqnximage` in the same folder with another `--hostname` renames the VM; run
`houseguest setup` again after that, so the settings have the new name.

In a Command Prompt where the SDP's `qnxsdp-env.bat` ran:

```
mkdir C:\qnxvm
cd C:\qnxvm
set "PATH=C:\Program Files\Oracle\VirtualBox;%PATH%"
VBoxManage list vms
ssh-keygen -t ed25519 -N "" -f hg_key
mkqnximage --type=vbox --hostname=hgvm --ssh-ident=hg_key.pub --run=-h
set HOUSEGUEST_KEY=C:\qnxvm\hg_key
```

The quotes in the `set "PATH=..."` line keep the space in `Program Files` from splitting the line.
`mkqnximage` passes its arguments through bash, so a `\` in them disappears: keep the key in the VM
folder as above, or give a relative path written with `/` (`--ssh-ident=../keys/hg_key.pub`). Keep spaces
and non-ASCII letters out of the arguments.

This makes the VM `hgvm` (default settings: 1 GB of RAM, 2 CPUs, the host-only network with DHCP) and
starts it without a window. Then:

```
houseguest setup C:\qnxvm
houseguest doctor
```

`setup` reads the VM name from `local\options` and keeps it, and the key in `HOUSEGUEST_KEY`, in the
settings: a new Command Prompt finds both. `doctor` checks VirtualBox, the VM, its host-only network
and DHCP server, the SDP and the ssh key, and prints one line on how to fix each problem it finds.

## Settings

Settings live in `%USERPROFILE%\.houseguest\settings.json` (`setup` writes the VM name, the image folder
and the key; `share add` and `share rm` the shares). Environment variables override them:
`HOUSEGUEST_VM` (VM name), `HOUSEGUEST_KEY` (ssh private key, default `%USERPROFILE%\.ssh\id_ed25519`),
`QNX_SDP` (SDP folder), `HOUSEGUEST_HOME` (another folder for the settings).

## Turning off the run command

`houseguest run` starts commands as root on QNX. To turn it off, start `houseguestd -R`: add `-R` to the
`houseguestd` line in `local\snippets\post_start.custom` of your VM folder and run
`mkqnximage --build=s` there. `houseguest setup` writes that line again without `-R`, so repeat this after
each `setup`. With `-R`, `houseguest run` uses ssh.
