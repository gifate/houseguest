# Third-party notices

Houseguest's own code is under the MIT license (see `LICENSE`). It contains no code copied from
VirtualBox or Linux. Two parts follow interfaces that Oracle published under the MIT license in the
Linux kernel; their notices are reproduced here.

The VMMDev request layouts in `src/vmmdev.h` are written for this project: the request numbers, field
order and sizes are the guest/host interface itself; names, comments and code are Houseguest's own.
`docs/PROVENANCE.md` lists every group of interface values, where it was checked and under which
license that source is.

## VirtualBox shared folders host interface

`src/shfl.h` follows the function numbers and structure layouts of the shared-folder host interface
in Linux `fs/vboxsf/shfl_hostintf.h`:

    SPDX-License-Identifier: MIT
    VirtualBox Shared Folders: host interface definition.
    Copyright (C) 2006-2018 Oracle Corporation

## VirtualBox status codes

The status numbers used in `src/shfl.c` (`sf_errno`) and `src/vmmdev.c` (`hg_rc_str`) are those
listed in Linux `include/uapi/linux/vbox_err.h`:

    SPDX-License-Identifier: MIT
    Copyright (C) 2017 Oracle Corporation

## MIT License (applies to the notices above)

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and
associated documentation files (the "Software"), to deal in the Software without restriction,
including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense,
and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so,
subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial
portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT
LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN
NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
