# Provenance of the interface values

Houseguest talks to VirtualBox through a fixed guest/host interface: request numbers, field order and
sizes, flag bits and status codes. These values are the interface itself, so they have to match. This
page says where each group was checked, under which license that source is, and whether anything was
copied. Names, comments and code in this repository are Houseguest's own.

The VirtualBox headers `VMMDev.h`, `VMMDevCoreTypes.h` and `shflsvc.h` carry the MIT permission notice
(they have no SPDX line). They include `VBox/types.h` and `VBox/ostypes.h`, which are `GPL-3.0-only OR CDDL-1.0`, so this
project defines the wire structures itself instead of including them. (Headers of the `v7.2.22` tag of
github.com/VirtualBox/virtualbox, read on 2026-11-27.)

| Values | Used in | Checked against | License of that source | Copied? |
|---|---|---|---|---|
| VMMDev request header, request types 4, 10, 41, 42, 50, 60, 61, 63, 65, header version 1.1, interface version 1.4 | `src/vmmdev.h` | VirtualBox `include/VBox/VMMDev.h` and `VMMDevCoreTypes.h` (7.2) | MIT | No. Written for this project; sizes are checked with `_Static_assert` |
| Host feature bit "page lists" (0x1), event bit "HGCM" (0x2), HGCM request flags "done" (0x1) and "cancelled" (0x2), parameter types 1, 2, 4, 10, page-list directions | `src/vmmdev.h` | VirtualBox `VMMDev.h`, `VMMDevCoreTypes.h` (7.2) | MIT | No |
| HGCM connect location type 2 ("existing service") | `src/vmmdev.h` | VirtualBox `VMMDevCoreTypes.h` (7.2) | MIT | No |
| Shared-folder function numbers 1 to 17, create flags, info flags, remove and rename flags, object info and directory entry layouts | `src/shfl.h` | Linux `fs/vboxsf/shfl_hostintf.h` | MIT (notice in `THIRD-PARTY-NOTICES.md`) | Layouts follow that header; its notice is reproduced |
| Shared-folder function 22, "wait for mapping changes" | `src/shfl.h` | VirtualBox `include/VBox/shflsvc.h` (7.2). Not in the Linux header | MIT | No |
| Mapping flags UTF-8 (0x1) and auto-mount (0x10) | `src/shfl.h` | VirtualBox `include/VBox/shflsvc.h` (7.2) | MIT | No |
| VirtualBox status codes in `sf_errno` and `hg_rc_str` | `src/shfl.c`, `src/vmmdev.c` | Linux `include/uapi/linux/vbox_err.h` | MIT (notice in `THIRD-PARTY-NOTICES.md`) | Numbers only |
| Status -70 (cancelled) that the host gives a finished "wait for mapping changes" | comment in `src/houseguestd.c` | seen on VirtualBox 7.2.22; the code looks at the version number, not at this status | - | - |
| Guest-property service name `VBoxGuestPropSvc`, function numbers 1, 2, 3, 4, 6, name limit 64, value limit 1024, flag `TRANSRESET` | `src/guestprop.h`, `src/guestprop.c` | VirtualBox `include/VBox/HostServices/GuestPropertySvc.h` (7.2) | GPL-3.0-only or CDDL-1.0 | No. Numbers and limits only, as interface values |
| Guest OS type QNX (0xA0000) and the 64-bit bit (0x100) | `src/vmmdev.h` | VirtualBox `include/VBox/ostypes.h` (7.2) | GPL-3.0-only or CDDL-1.0 | No. Numbers only |
| PCI vendor 0x80EE and device 0xCAFE | `src/vmmdev.h` | `pci-tool` on the VM: "VirtualBox Guest Service" | - | - |
| Guest property names `/VirtualBox/GuestInfo/OS/Product`, `/OS/Release`, `/Net/0/V4/IP` | `src/houseguestd.c` | the VirtualBox manual, chapter "Guest Properties" | documentation | Names only |

Not used and not opened: the GPL-2.0 Linux guest driver (`drivers/virt/vboxguest/`), its
`vbox_vmmdev_types.h`, and the GPL-3.0 VirtualBox Guest Additions services (`VBoxServiceTimeSync.cpp`,
`VBoxServiceVMInfo.cpp`). The clock behaviour follows the VirtualBox manual's description of time
synchronisation (a 10-second check, small differences slewed), not that code.

The interface headers of VirtualBox 6.1.4, 7.0.0, 7.1.0, 7.2.0 and 7.2.22 show no difference in the
shared-folder parts used here. Only 7.2.22 was tested.

QNX headers and libraries are not in this repository. The code includes them by name and is built
with your own QNX SDP.
