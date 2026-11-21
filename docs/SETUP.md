# Making a QNX 8.0 VM for Houseguest

Houseguest uses a VM made by `mkqnximage` (part of the QNX SDP 8.0). If you have one, skip to
`houseguest setup` in the README.

In a Command Prompt where `qnxsdp-env.bat` ran:

```
ssh-keygen -t ed25519
mkdir C:\qnxvm
cd C:\qnxvm
set PATH=C:\Program Files\Oracle\VirtualBox;%PATH%
mkqnximage --type=vbox --ssh-ident=%USERPROFILE%\.ssh\id_ed25519.pub --run=-h
```

This makes a VM named after the host name in `local\options` (default settings: 1 GB of RAM, 2 CPUs,
a host-only network with DHCP). Then:

```
houseguest setup C:\qnxvm
```

Settings live in `%USERPROFILE%\.houseguest\settings.json`. Environment variables override them:
`HOUSEGUEST_VM` (VM name, default `qnxvm`), `HOUSEGUEST_KEY` (ssh private key, default
`%USERPROFILE%\.ssh\id_ed25519`), `QNX_SDP` (SDP folder).
