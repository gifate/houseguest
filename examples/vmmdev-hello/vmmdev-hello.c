/*
 * vmmdev-hello: a user-space PCI driver with an interrupt service thread, for the VMMDev that every
 * VirtualBox VM has. QNX 8.0, no hardware needed. The code of docs/codelab-vmmdev.md.
 * SPDX-License-Identifier: MIT
 *
 * Build:  qcc -Vgcc_ntox86_64 -o vmmdev-hello vmmdev-hello.c -lpci
 * Run it as root in the VM after "slay houseguestd" (only one process can own the device).
 * While it waits, run on Windows:  VBoxManage controlvm <vm> setvideomodehint 800 600 32
 */
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/neutrino.h>
#include <hw/inout.h>
#include <pci/pci.h>

/* The VMMDev request header and the four requests used here. The numbers are values of the
 * VirtualBox guest/host interface (VMMDev.h, MIT); the code is this project's own. */
#pragma pack(push, 4)
struct req_hdr        { uint32_t size, version, type; int32_t rc; uint32_t reserved1, requestor; };
struct req_guest_info { struct req_hdr h; uint32_t iface_version, os_type; };
struct req_host_time  { struct req_hdr h; uint64_t time_ms; };
struct req_mask       { struct req_hdr h; uint32_t or_mask, not_mask; };
struct req_events     { struct req_hdr h; uint32_t events; };
#pragma pack(pop)

enum { REQ_GET_HOST_TIME = 10, REQ_ACK_EVENTS = 41, REQ_CTL_FILTER_MASK = 42, REQ_REPORT_GUEST_INFO = 50 };
#define EVENT_DISPLAY_CHANGE  0x4u        /* the host asks the guest for another screen size */
#define OSTYPE_QNX_64         0x000A0100u

static uintptr_t port;      /* the device's I/O port, mapped for in/out */
static uint8_t  *page;      /* one page of memory the device can reach */
static uint32_t  page_pa;   /* its physical address (below 4 GB) */

/* Step 6: a request is a structure in memory. Writing its physical address to the I/O port makes
 * the host handle it before out32() returns; the answer is in the same memory. */
static void *req_new(uint32_t type, uint32_t size)
{
    struct req_hdr *h = (struct req_hdr *)page;

    memset(page, 0, 4096);
    h->size = size;
    h->version = 0x10001;
    h->type = type;
    h->rc = -1;
    return h;
}

static int req_send(void)
{
    out32(port, page_pa);
    return ((struct req_hdr *)page)->rc;
}

int main(void)
{
    pci_err_t err = PCI_ERR_OK;
    pci_ba_t ba[6];
    int_t nba = 6, nirq = 1;
    pci_irq_t irq[1];
    pci_devhdl_t dev;
    pci_bdf_t bdf;
    uint64_t io = 0, timeout = 60ull * 1000000000ull;
    off64_t pa = 0;
    size_t contig = 0;
    int i, tm, id, rc, flags = 0;
    struct req_guest_info *gi;
    struct req_host_time *ht;
    struct req_mask *m;
    struct req_events *ev;
    time_t t;

    setvbuf(stdout, NULL, _IOLBF, 0);           /* each line at once, also through ssh */

    /* Step 1: in/out instructions for this thread. Ask first: libpci reads the PCI configuration
     * space with in/out instructions inside this process. */
    if (ThreadCtl(_NTO_TCTL_IO_LEVEL, (void *)(uintptr_t)_NTO_IO_LEVEL_1) == -1) {
        perror("ThreadCtl (run as root)");
        return 1;
    }

    /* Step 2: find the device by vendor and device id */
    bdf = pci_device_find(0, 0x80EE, 0xCAFE, PCI_CCODE_ANY);
    if (bdf == PCI_BDF_NONE) {
        fprintf(stderr, "no VMMDev here: not a VirtualBox VM\n");
        return 1;
    }

    /* Step 3: become its owner, then read its I/O port and its interrupt */
    dev = pci_device_attach(bdf, pci_attachFlags_e_OWNER, &err);
    if (dev == NULL) {
        fprintf(stderr, "pci_device_attach failed (%d); is houseguestd running? slay houseguestd\n", (int)err);
        return 1;
    }
    if (pci_device_read_ba(dev, &nba, ba, pci_reqType_e_UNSPECIFIED) != PCI_ERR_OK ||
        pci_device_read_irq(dev, &nirq, irq) != PCI_ERR_OK || nirq < 1) {
        fprintf(stderr, "cannot read the device's resources\n");
        return 1;
    }
    for (i = 0; i < nba; i++) {
        if (ba[i].type == pci_asType_e_IO) {
            io = ba[i].addr;
            break;
        }
    }
    printf("VMMDev: I/O port 0x%" PRIx64 ", interrupt %d\n", io, (int)irq[0]);

    /* Step 4: map the I/O port */
    if ((port = mmap_device_io(4, io)) == (uintptr_t)MAP_FAILED) {
        perror("mmap_device_io");
        return 1;
    }

    /* Step 5: one physically contiguous page below 4 GB (the port takes a 32-bit address) */
    /* Typed memory: system RAM in the region below 4 GB. (The narrower /memory/below4G/ram/sysram
     * covers only 16-96 MB in this VM and can be used up; see pidin syspage=asinfo.) */
    tm = posix_typed_mem_open("/memory/below4G", O_RDWR, POSIX_TYPED_MEM_ALLOCATE_CONTIG);
    page = (tm < 0) ? MAP_FAILED : mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, tm, 0);
    if (tm >= 0)
        close(tm);
    if (page == MAP_FAILED || mem_offset64(page, NOFD, 4096, &pa, &contig) != 0) {
        perror("memory below 4 GB");
        return 1;
    }
    page_pa = (uint32_t)pa;
    printf("request page at physical address 0x%" PRIx32 "\n", page_pa);

    /* Step 6: say who we are (the host refuses most requests before this), then read its clock */
    gi = req_new(REQ_REPORT_GUEST_INFO, sizeof(*gi));
    gi->iface_version = 0x10004;
    gi->os_type = OSTYPE_QNX_64;
    rc = req_send();
    printf("report guest info: rc %d\n", rc);
    ht = req_new(REQ_GET_HOST_TIME, sizeof(*ht));
    if ((rc = req_send()) >= 0) {
        t = (time_t)(ht->time_ms / 1000);
        printf("host clock (UTC): %s", asctime(gmtime(&t)));
    }

    /* Step 7: this thread becomes the interrupt service thread for the device's interrupt */
    id = InterruptAttachThread(irq[0], 0);
    if (id == -1) {
        perror("InterruptAttachThread");
        return 1;
    }
    m = req_new(REQ_CTL_FILTER_MASK, sizeof(*m));
    m->or_mask = EVENT_DISPLAY_CHANGE;          /* raise the interrupt for this event */
    printf("filter mask: rc %d\n", req_send());
    req_new(REQ_ACK_EVENTS, sizeof(*ev));       /* drop events from before: lowers the line */
    req_send();
    printf("waiting up to 60 s; on Windows run: VBoxManage controlvm <vm> setvideomodehint 800 600 32\n");
    fflush(stdout);
    for (;;) {
        TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_INTR, NULL, &timeout, NULL);
        if (InterruptWait(flags, NULL) == -1) {
            if (errno == ETIMEDOUT)
                printf("no interrupt within 60 s\n");
            else
                printf("InterruptWait: %s\n", strerror(errno));
            break;
        }
        flags = _NTO_INTR_WAIT_FLAGS_UNMASK;    /* the kernel masked the line for us; unmask next time */
        ev = req_new(REQ_ACK_EVENTS, sizeof(*ev));
        req_send();                              /* reading the events also lowers the line */
        if (ev->events == 0)
            continue;                            /* another device on the same line */
        printf("interrupt: host events 0x%x%s\n", ev->events,
               (ev->events & EVENT_DISPLAY_CHANGE) ? " (display change request)" : "");
        break;
    }

    /* Step 8: leave the device as we found it */
    m = req_new(REQ_CTL_FILTER_MASK, sizeof(*m));
    m->not_mask = EVENT_DISPLAY_CHANGE;
    req_send();
    InterruptDetach(id);
    munmap(page, 4096);
    munmap_device_io(port, 4);
    pci_device_detach(dev);
    return 0;
}
