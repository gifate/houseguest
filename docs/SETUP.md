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

In a Command Prompt where the SDP's `qnxsdp-env.bat` ran:

```
ssh-keygen -t ed25519 -N "" -f C:\qnxvm-key\hg_key
mkdir C:\qnxvm
cd C:\qnxvm
set "PATH=C:\Program Files\Oracle\VirtualBox;%PATH%"
mkqnximage --type=vbox --ssh-ident=C:\qnxvm-key\hg_key.pub --run=-h
set HOUSEGUEST_KEY=C:\qnxvm-key\hg_key
```

Make the folder `C:\qnxvm-key` first if it does not exist. The quotes in the `set "PATH=..."` line keep
the space in `Program Files` from splitting the line.

This makes a VM named after the host name in `local\options` (default settings: 1 GB of RAM, 2 CPUs, the
host-only network with DHCP). Then:

```
houseguest setup C:\qnxvm
houseguest doctor
```

`setup` reads the VM name from `local\options`. `doctor` checks VirtualBox, the VM, its host-only network
and DHCP server, the SDP and the ssh key, and prints one line on how to fix each problem it finds.

## Settings

Settings live in `%USERPROFILE%\.houseguest\settings.json`. Environment variables override them:
`HOUSEGUEST_VM` (VM name), `HOUSEGUEST_KEY` (ssh private key, default `%USERPROFILE%\.ssh\id_ed25519`),
`QNX_SDP` (SDP folder), `HOUSEGUEST_HOME` (another folder for the settings).

## Turning off the run command

`houseguest run` starts commands as root on QNX. To turn it off, start `houseguestd -R`: add `-R` to the
`houseguestd` line in `local\snippets\post_start.custom` of your VM folder and run
`mkqnximage --build=s` there. `houseguest setup` writes that line again without `-R`, so repeat this after
each `setup`. With `-R`, `houseguest run` uses ssh.
