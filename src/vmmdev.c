/*
 * Houseguest - VMMDev access layer for QNX 8.0
 * SPDX-License-Identifier: MIT
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/neutrino.h>
#include <hw/inout.h>
#include <pci/pci.h>

#include "vmmdev.h"

#define PAGE_SZ 4096u

static uint64_t now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

/* ------------------------------------------------------------------ */
/* physically contiguous memory                                        */

int hg_dma_alloc(hg_dma_t *d, size_t len, int below4g)
{
    void *va = MAP_FAILED;
    off64_t pa = 0;
    size_t contig = 0;
    int typed = 0;

    len = (len + PAGE_SZ - 1) & ~(size_t)(PAGE_SZ - 1);
    if (below4g) {
        /* Contiguous system RAM below 4 GB. The pool is /memory/below4G, not /memory/below4G/ram/sysram:
         * in mkqnximage's VirtualBox VM the startup files only 16-96 MB under that narrower name
         * (pidin syspage=asinfo), and that range can be used up at boot, which makes mmap() fail
         * with ENOMEM. */
        int tm = posix_typed_mem_open("/memory/below4G", O_RDWR, POSIX_TYPED_MEM_ALLOCATE_CONTIG);
        if (tm >= 0) {
            va = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, tm, 0);
            close(tm);
        }
        typed = (va != MAP_FAILED);
    }
    if (va == MAP_FAILED) {
        va = mmap(NULL, len, PROT_READ | PROT_WRITE,
                  MAP_PHYS | MAP_ANON | MAP_PRIVATE, NOFD, 0);
    }
    if (va == MAP_FAILED)
        return -1;
    if (mem_offset64(va, NOFD, len, &pa, &contig) != 0 || contig < len) {
        munmap(va, len);
        errno = EFAULT;
        return -1;
    }
    if (below4g && (uint64_t)pa + len > 0x100000000ull) {
        munmap(va, len);
        errno = ENOMEM;
        return -1;
    }
    memset(va, 0, len);
    d->va = va;
    d->pa = (uint64_t)pa;
    d->len = len;
    d->typed = typed;
    return 0;
}

void hg_dma_free(hg_dma_t *d)
{
    if (d->va) {
        munmap(d->va, d->len);
        d->va = NULL;
    }
}

/* ------------------------------------------------------------------ */
/* request slots (small requests, below 4 GB, one request each)        */

void *hg_slot_get(hg_dev_t *dev, uint64_t *pa)
{
    unsigned i;

    pthread_mutex_lock(&dev->lock);
    for (;;) {
        for (i = 0; i < HG_SLOT_COUNT; i++) {
            if (!(dev->slot_used & (1u << i)))
                break;
        }
        if (i < HG_SLOT_COUNT)
            break;
        pthread_cond_wait(&dev->cond, &dev->lock);
    }
    dev->slot_used |= 1u << i;
    pthread_mutex_unlock(&dev->lock);

    uint8_t *va = (uint8_t *)dev->slots.va + (size_t)i * HG_SLOT_SIZE;
    memset(va, 0, HG_SLOT_SIZE);
    *pa = dev->slots.pa + (uint64_t)i * HG_SLOT_SIZE;
    return va;
}

void hg_slot_put(hg_dev_t *dev, void *va)
{
    unsigned i = (unsigned)(((uint8_t *)va - (uint8_t *)dev->slots.va) / HG_SLOT_SIZE);

    pthread_mutex_lock(&dev->lock);
    dev->slot_used &= ~(1u << i);
    pthread_cond_broadcast(&dev->cond);
    pthread_mutex_unlock(&dev->lock);
}

static void req_init(hg_req_hdr_t *h, uint32_t type, uint32_t size)
{
    h->size = size;
    h->version = HG_REQ_HDR_VERSION;
    h->type = type;
    h->rc = HG_VERR_GENERAL_FAILURE;
    h->reserved1 = 0;
    h->requestor = 0;
}

static __thread int tl_io_ok;

static void req_kick(hg_dev_t *dev, uint64_t pa)
{
    if (!tl_io_ok) {
        /* I/O privilege for this thread (pool threads call in here too) */
        ThreadCtl(_NTO_TCTL_IO_LEVEL, (void *)(uintptr_t)_NTO_IO_LEVEL_1);
        tl_io_ok = 1;
    }
    __sync_synchronize();
    out32(dev->io, (uint32_t)pa);
    __sync_synchronize();
}

/* ------------------------------------------------------------------ */
/* device                                                              */

int hg_dev_open(hg_dev_t *dev, int exclusive)
{
    pci_err_t err = PCI_ERR_OK;
    pci_ba_t ba[6];
    int_t nba = 6;
    pci_irq_t irq[1];
    int_t nirq = 1;
    int i;

    memset(dev, 0, sizeof(*dev));
    dev->irq = -1;
    dev->timeout_ms = 30000;
    pthread_mutex_init(&dev->lock, NULL);
    {
        pthread_condattr_t ca;
        pthread_condattr_init(&ca);
        pthread_condattr_setclock(&ca, CLOCK_MONOTONIC);
        pthread_cond_init(&dev->cond, &ca);
        pthread_condattr_destroy(&ca);
    }

    /* in/out instructions only (level 1); _NTO_TCTL_IO is no longer recommended in 8.0 */
    if (ThreadCtl(_NTO_TCTL_IO_LEVEL, (void *)(uintptr_t)_NTO_IO_LEVEL_1) == -1) {
        fprintf(stderr, "houseguest: I/O privilege refused (%s) - run as root\n", strerror(errno));
        return -1;
    }

    pci_bdf_t bdf = pci_device_find(0, HG_VMMDEV_VENDOR, HG_VMMDEV_DEVICE, PCI_CCODE_ANY);
    if (bdf == PCI_BDF_NONE) {
        fprintf(stderr, "houseguest: VMMDev 80EE:CAFE not found (not a VirtualBox VM?)\n");
        errno = ENODEV;
        return -1;
    }
    dev->bdf = bdf;

    pci_devhdl_t h = pci_device_attach(bdf, exclusive ? pci_attachFlags_e_OWNER
                                                      : pci_attachFlags_e_SHARED, &err);
    if (h == NULL) {
        fprintf(stderr, "houseguest: pci_device_attach failed (%d)\n", (int)err);
        errno = EBUSY;
        return -1;
    }
    dev->pci_hdl = (void *)h;

    err = pci_device_read_ba(h, &nba, ba, pci_reqType_e_UNSPECIFIED);
    if (err == PCI_ERR_OK) {
        for (i = 0; i < nba; i++) {
            if (ba[i].type == pci_asType_e_IO && dev->io_port == 0)
                dev->io_port = ba[i].addr;
            else if (ba[i].type == pci_asType_e_MEM && dev->mmio_pa == 0) {
                dev->mmio_pa = ba[i].addr;
                dev->mmio_len = (size_t)ba[i].size;
            }
        }
        if (pci_device_read_irq(h, &nirq, irq) == PCI_ERR_OK && nirq > 0)
            dev->irq = irq[0];
    } else if (err == PCI_ERR_NOT_OWNER) {
        /* shared attach (diagnostics while the daemon owns the device):
         * BAR0 = I/O ports, BAR1 = VMMDev memory, read from config space */
        uint32_t b0 = 0, b1 = 0, il = 0;
        pci_device_cfg_rd32(bdf, 0x10, &b0);
        pci_device_cfg_rd32(bdf, 0x14, &b1);
        pci_device_cfg_rd32(bdf, 0x3C, &il);
        if (b0 & 1u)
            dev->io_port = b0 & ~3u;
        if (b1 && !(b1 & 1u))
            dev->mmio_pa = b1 & ~0xFu;
        dev->irq = (int)(il & 0xFFu);
    } else {
        fprintf(stderr, "houseguest: pci_device_read_ba failed (%d)\n", (int)err);
        goto fail;
    }
    if (dev->io_port == 0) {
        fprintf(stderr, "houseguest: VMMDev has no I/O BAR\n");
        goto fail;
    }

    dev->io = mmap_device_io(4, dev->io_port);
    if (dev->io == (uintptr_t)MAP_FAILED) {
        fprintf(stderr, "houseguest: mmap_device_io failed (%s)\n", strerror(errno));
        goto fail;
    }
    if (dev->mmio_pa) {
        void *m = mmap_device_memory(NULL, PAGE_SZ, PROT_READ | PROT_WRITE | PROT_NOCACHE,
                                     0, dev->mmio_pa);
        if (m != MAP_FAILED)
            dev->mmio = (volatile hg_vmmdev_memory_t *)m;
    }

    if (hg_dma_alloc(&dev->slots, (size_t)HG_SLOT_SIZE * HG_SLOT_COUNT, 1) != 0) {
        fprintf(stderr, "houseguest: no memory below 4 GB for requests (%s)\n", strerror(errno));
        goto fail;
    }

    /* host version (always allowed, even before the guest reports) */
    {
        uint64_t pa;
        hg_req_hostver_t *r = hg_slot_get(dev, &pa);
        req_init(&r->hdr, HG_REQ_GET_HOST_VERSION, sizeof(*r));
        req_kick(dev, pa);
        if (r->hdr.rc >= 0) {
            dev->host_major = r->major;
            dev->host_minor = r->minor;
            dev->host_build = r->build;
            dev->host_rev = r->revision;
            dev->host_features = r->features;
        }
        hg_slot_put(dev, r);
    }
    return 0;

fail:
    hg_dev_close(dev);
    return -1;
}

void hg_dev_close(hg_dev_t *dev)
{
    if (dev->slots.va)
        hg_dma_free(&dev->slots);
    if (dev->mmio) {
        munmap((void *)dev->mmio, PAGE_SZ);
        dev->mmio = NULL;
    }
    if (dev->io && dev->io != (uintptr_t)MAP_FAILED) {
        munmap_device_io(dev->io, 4);
        dev->io = 0;
    }
    if (dev->pci_hdl) {
        pci_device_detach((pci_devhdl_t)dev->pci_hdl);
        dev->pci_hdl = NULL;
    }
}

int hg_req_submit(hg_dev_t *dev, hg_req_hdr_t *req)
{
    uint64_t pa = dev->slots.pa + (uint64_t)((uint8_t *)req - (uint8_t *)dev->slots.va);
    req_kick(dev, pa);
    return req->rc;
}

int hg_get_host_time(hg_dev_t *dev, uint64_t *ms)
{
    uint64_t pa;
    hg_req_hosttime_t *r = hg_slot_get(dev, &pa);
    int rc;

    req_init(&r->hdr, HG_REQ_GET_HOST_TIME, sizeof(*r));
    req_kick(dev, pa);
    rc = r->hdr.rc;
    if (rc >= 0)
        *ms = r->time_ms;
    hg_slot_put(dev, r);
    return rc;
}

int hg_report_guest_info(hg_dev_t *dev)
{
    uint64_t pa;
    hg_req_guestinfo_t *r = hg_slot_get(dev, &pa);
    int rc;

    req_init(&r->hdr, HG_REQ_REPORT_GUEST_INFO, sizeof(*r));
    r->iface_version = HG_VMMDEV_VERSION;
    r->os_type = HG_OSTYPE_QNX | HG_OSTYPE_X64;
    req_kick(dev, pa);
    rc = r->hdr.rc;
    hg_slot_put(dev, r);
    return rc;
}

/* ------------------------------------------------------------------ */
/* HGCM                                                                */

__thread unsigned hg_tl_lost;      /* requests this thread gave up whose memory the host may still write */

/* Ask the host to drop the HGCM request at physical address pa (CANCEL2).
 * VINF_SUCCESS: the host let go of it and will not write into it any more.
 * VERR_NOT_FOUND: the host holds no such request (done, or never there). */
int hg_hgcm_cancel(hg_dev_t *dev, uint64_t pa)
{
    uint64_t cpa;
    int crc;
    hg_hgcm_cancel2_t *c = hg_slot_get(dev, &cpa);

    req_init(&c->hdr, HG_REQ_HGCM_CANCEL2, sizeof(*c));
    c->phys_req = (uint32_t)pa;
    req_kick(dev, cpa);
    crc = c->hdr.rc;
    hg_slot_put(dev, c);
    return crc;
}

/* Wait for an HGCM request to complete. *lost = 1 means the host may still
 * write into the request later: the caller must not reuse its slot.
 * timeout_ms 0: a long wait by design (a notification): no time limit, and it
 * is not counted in the fallback-timer statistics. */
static int hgcm_wait(hg_dev_t *dev, volatile hg_hgcm_hdr_t *h, uint64_t pa, int *lost, unsigned timeout_ms)
{
    uint64_t deadline;
    unsigned delay_us = 5;
    int forever = (timeout_ms == 0);

    if (h->hdr.rc != HG_VINF_HGCM_ASYNC_EXECUTE)
        return h->hdr.rc;

    deadline = forever ? UINT64_MAX : now_ms() + timeout_ms;
    if (!forever)
        dev->waits++;
    if (dev->use_irq) {
        pthread_mutex_lock(&dev->lock);
        while (!(h->flags & HG_HGCM_REQ_DONE)) {
            struct timespec ts;
            uint64_t t = now_ms();
            if (t >= deadline)
                break;
            clock_gettime(CLOCK_MONOTONIC, &ts);
            if (forever) {
                ts.tv_sec++;
                pthread_cond_timedwait(&dev->cond, &dev->lock, &ts);
                continue;
            }
            ts.tv_nsec += 50 * 1000000L;
            if (ts.tv_nsec >= 1000000000L) {
                ts.tv_sec++;
                ts.tv_nsec -= 1000000000L;
            }
            if (pthread_cond_timedwait(&dev->cond, &dev->lock, &ts) == ETIMEDOUT) {
                __sync_synchronize();
                if (h->flags & HG_HGCM_REQ_DONE)
                    dev->missed_wakeups++;
                else
                    dev->slow_waits++;
            }
        }
        pthread_mutex_unlock(&dev->lock);
    } else {
        while (!(h->flags & HG_HGCM_REQ_DONE) && now_ms() < deadline) {
            struct timespec ts = { 0, (long)delay_us * 1000L };
            nanosleep(&ts, NULL);
            if (delay_us < 2000)
                delay_us *= 2;
        }
    }
    __sync_synchronize();
    if (!(h->flags & HG_HGCM_REQ_DONE)) {
        /* Give up and ask the host to cancel. Success: the host has let go
         * of the request (it does not mark the original one). VERR_NOT_FOUND:
         * it was completing at that moment, so wait a little for DONE.
         * Anything else: the host may still write into the request later. */
        int crc = hg_hgcm_cancel(dev, pa);
        dev->timeouts++;
        dev->last_cancel_rc = crc;
        if (crc >= 0)
            return HG_VERR_TIMEOUT;
        if (crc == HG_VERR_NOT_FOUND) {
            deadline = now_ms() + 1000;
            while (!(h->flags & HG_HGCM_REQ_DONE) && now_ms() < deadline) {
                struct timespec ts = { 0, 1000000L };
                nanosleep(&ts, NULL);
            }
            __sync_synchronize();
            if (h->flags & HG_HGCM_REQ_DONE)
                return h->hdr.rc;
        }
        *lost = 1;
        dev->lost_slots++;
        hg_tl_lost++;
        return HG_VERR_TIMEOUT;
    }
    return h->hdr.rc;
}

int hg_hgcm_connect(hg_dev_t *dev, const char *service, uint32_t *client_id)
{
    uint64_t pa;
    hg_hgcm_connect_t *r = hg_slot_get(dev, &pa);
    int rc, lost = 0;

    req_init(&r->h.hdr, HG_REQ_HGCM_CONNECT, sizeof(*r));
    r->loc_type = HG_HGCM_LOC_LOCALHOST_EXISTING;
    strncpy(r->name, service, sizeof(r->name) - 1);
    req_kick(dev, pa);
    rc = hgcm_wait(dev, &r->h, pa, &lost, dev->timeout_ms);
    if (rc >= 0)
        rc = r->h.result;
    if (rc >= 0)
        *client_id = r->client_id;
    if (!lost)
        hg_slot_put(dev, r);
    return rc;
}

int hg_hgcm_disconnect(hg_dev_t *dev, uint32_t client_id)
{
    uint64_t pa;
    hg_hgcm_disconnect_t *r = hg_slot_get(dev, &pa);
    int rc, lost = 0;

    req_init(&r->h.hdr, HG_REQ_HGCM_DISCONNECT, sizeof(*r));
    r->client_id = client_id;
    req_kick(dev, pa);
    rc = hgcm_wait(dev, &r->h, pa, &lost, dev->timeout_ms);
    if (rc >= 0)
        rc = r->h.result;
    if (!lost)
        hg_slot_put(dev, r);
    return rc;
}

int hg_hgcm_call(hg_dev_t *dev, uint32_t client_id, uint32_t fn,
                 hg_parm_t *p, unsigned n, int32_t *result)
{
    return hg_hgcm_call_to(dev, client_id, fn, p, n, result, dev->timeout_ms);
}

static int hgcm_call(hg_dev_t *dev, uint8_t *base, uint64_t pa, int own, uint32_t client_id, uint32_t fn,
                     hg_parm_t *p, unsigned n, int32_t *result, unsigned timeout_ms);

int hg_hgcm_call_to(hg_dev_t *dev, uint32_t client_id, uint32_t fn,
                    hg_parm_t *p, unsigned n, int32_t *result, unsigned timeout_ms)
{
    uint64_t pa;
    uint8_t *base = hg_slot_get(dev, &pa);
    return hgcm_call(dev, base, pa, 0, client_id, fn, p, n, result, timeout_ms);
}

/* The same with a request buffer the caller owns (below 4 GB, HG_SLOT_SIZE bytes): a long wait
 * keeps one fixed physical address, which a later worker can cancel if this one is killed. */
int hg_hgcm_call_buf(hg_dev_t *dev, hg_dma_t *req, uint32_t client_id, uint32_t fn,
                     hg_parm_t *p, unsigned n, int32_t *result, unsigned timeout_ms)
{
    if (req->len < HG_SLOT_SIZE || req->pa + req->len > 0x100000000ull)
        return HG_VERR_INVALID_PARAMETER;
    memset(req->va, 0, HG_SLOT_SIZE);
    return hgcm_call(dev, req->va, req->pa, 1, client_id, fn, p, n, result, timeout_ms);
}

static int hgcm_call(hg_dev_t *dev, uint8_t *base, uint64_t pa, int own, uint32_t client_id, uint32_t fn,
                     hg_parm_t *p, unsigned n, int32_t *result, unsigned timeout_ms)
{
    hg_hgcm_call_t *c = (hg_hgcm_call_t *)base;
    hg_hgcm_parm_t *hp = (hg_hgcm_parm_t *)(base + sizeof(*c));
    size_t off = sizeof(*c) + n * sizeof(hg_hgcm_parm_t);
    unsigned i;
    int rc, lost = 0;

    off = (off + 7u) & ~(size_t)7u;
    for (i = 0; i < n; i++) {
        switch (p[i].type) {
        case HG_HGCM_PARM_32BIT:
            hp[i].type = HG_HGCM_PARM_32BIT;
            hp[i].u.v32 = p[i].v32;
            break;
        case HG_HGCM_PARM_64BIT:
            hp[i].type = HG_HGCM_PARM_64BIT;
            hp[i].u.v64 = p[i].v64;
            break;
        case HG_HGCM_PARM_PAGELIST: {
            if (p[i].size == 0 || p[i].buf == NULL) {
                hp[i].type = HG_HGCM_PARM_LINADDR;
                hp[i].u.ptr.size = 0;
                hp[i].u.ptr.addr = 0;
                break;
            }
            uint64_t start = p[i].buf->pa + p[i].off;
            uint64_t first = start & ~(uint64_t)(PAGE_SZ - 1);
            uint64_t end = (start + p[i].size + PAGE_SZ - 1) & ~(uint64_t)(PAGE_SZ - 1);
            unsigned np = (unsigned)((end - first) / PAGE_SZ), k;
            hg_hgcm_pagelist_t *pl = (hg_hgcm_pagelist_t *)(base + off);

            if (off + 8 + (size_t)np * 8 > HG_SLOT_SIZE || p[i].off + p[i].size > p[i].buf->len) {
                if (!own)
                    hg_slot_put(dev, base);
                return HG_VERR_INVALID_PARAMETER;
            }
            pl->flags = p[i].dir;
            pl->first_page_offset = (uint16_t)(start & (PAGE_SZ - 1));
            pl->page_count = (uint16_t)np;
            for (k = 0; k < np; k++)
                pl->pages[k] = first + (uint64_t)k * PAGE_SZ;
            hp[i].type = HG_HGCM_PARM_PAGELIST;
            hp[i].u.pl.size = p[i].size;
            hp[i].u.pl.offset = (uint32_t)off;
            off += 8 + (size_t)np * 8;
            break;
        }
        default:
            if (!own)
                hg_slot_put(dev, base);
            return HG_VERR_INVALID_PARAMETER;
        }
    }
    req_init(&c->h.hdr, HG_REQ_HGCM_CALL64, (uint32_t)off);
    c->client_id = client_id;
    c->function = fn;
    c->parm_count = n;

    req_kick(dev, pa);
    rc = hgcm_wait(dev, &c->h, pa, &lost, timeout_ms);
    if (rc >= 0) {
        *result = c->h.result;
        for (i = 0; i < n; i++) {
            switch (p[i].type) {
            case HG_HGCM_PARM_32BIT:
                p[i].v32 = hp[i].u.v32;
                break;
            case HG_HGCM_PARM_64BIT:
                p[i].v64 = hp[i].u.v64;
                break;
            case HG_HGCM_PARM_PAGELIST:
                p[i].size = (hp[i].type == HG_HGCM_PARM_PAGELIST) ? hp[i].u.pl.size : hp[i].u.ptr.size;
                break;
            }
        }
    }
    if (!lost && !own)
        hg_slot_put(dev, base);    /* a lost request keeps its slot (and its data buffer is suspect) */
    return rc;
}

/* ------------------------------------------------------------------ */
/* interrupt: VMMDev raises its IRQ while host events are pending.     */
/* The kernel turns the IRQ into a pulse; this thread acknowledges the */
/* events (which lowers the line) and wakes the HGCM waiters.          */

#define HG_PULSE_IRQ  (_PULSE_CODE_MINAVAIL + 1)

static void *irq_thread(void *arg)
{
    hg_dev_t *dev = arg;
    int chid = ChannelCreate(_NTO_CHF_PRIVATE);
    int coid = ConnectAttach(0, 0, chid, _NTO_SIDE_CHANNEL, 0);
    struct sigevent ev;
    hg_dma_t ack;   /* own request buffer: never waits for a slot */
    int id;

    if (hg_dma_alloc(&ack, 4096, 1) != 0) {
        pthread_mutex_lock(&dev->lock);
        dev->use_irq = 0;
        dev->irq_attached = -1;        /* hg_irq_start() is waiting for this */
        pthread_cond_broadcast(&dev->cond);
        pthread_mutex_unlock(&dev->lock);
        return NULL;
    }
    SIGEV_PULSE_INIT(&ev, coid, 21, HG_PULSE_IRQ, 0);
    id = InterruptAttachEvent(dev->irq, &ev, _NTO_INTR_FLAGS_TRK_MSK);
    pthread_mutex_lock(&dev->lock);
    dev->irq_attached = (id == -1) ? -1 : 1;
    pthread_cond_broadcast(&dev->cond);
    pthread_mutex_unlock(&dev->lock);
    if (id == -1) {
        fprintf(stderr, "houseguest: InterruptAttachEvent(%d) failed (%s), polling instead\n",
                dev->irq, strerror(errno));
        dev->use_irq = 0;
        return NULL;
    }
    for (;;) {
        struct _pulse p;
        if (MsgReceivePulse(chid, &p, sizeof(p), NULL) == -1)
            continue;
        if (p.code != HG_PULSE_IRQ)
            continue;
        {
            hg_req_events_t *r = ack.va;
            req_init(&r->hdr, HG_REQ_ACK_EVENTS, sizeof(*r));
            r->events = 0;
            req_kick(dev, ack.pa);
            dev->irq_count++;
        }
        pthread_mutex_lock(&dev->lock);
        pthread_cond_broadcast(&dev->cond);
        pthread_mutex_unlock(&dev->lock);
        InterruptUnmask(dev->irq, id);
    }
    return NULL;
}

int hg_irq_start(hg_dev_t *dev)
{
    pthread_t t;
    uint64_t pa;
    hg_req_mask_t *m;
    int rc;

    if (dev->irq < 0)
        return -1;
    dev->use_irq = 1;
    if (pthread_create(&t, NULL, irq_thread, dev) != 0) {
        dev->use_irq = 0;
        return -1;
    }
    pthread_setname_np(t, "houseguest-irq");
    /* the handler must be attached before the line can rise: the first edge
     * would otherwise be lost and the line would stay high (no more edges) */
    pthread_mutex_lock(&dev->lock);
    while (dev->irq_attached == 0)
        pthread_cond_wait(&dev->cond, &dev->lock);
    pthread_mutex_unlock(&dev->lock);
    if (dev->irq_attached < 0)
        return -1;
    /* ask the host to interrupt us for HGCM completions */
    m = hg_slot_get(dev, &pa);
    req_init(&m->hdr, HG_REQ_CTL_FILTER_MASK, sizeof(*m));
    m->or_mask = HG_EVENT_HGCM;
    m->not_mask = 0;
    req_kick(dev, pa);
    rc = m->hdr.rc;
    dev->filter_rc = rc;
    /* drop events left over from earlier users (lowers the line) */
    {
        hg_req_events_t *r = (hg_req_events_t *)m;
        memset(r, 0, sizeof(*r));
        req_init(&r->hdr, HG_REQ_ACK_EVENTS, sizeof(*r));
        req_kick(dev, pa);
    }
    hg_slot_put(dev, m);
    return rc;
}

const char *hg_rc_str(int rc)
{
    static __thread char buf[32];
    switch (rc) {
    case 0: return "VINF_SUCCESS";
    case HG_VINF_HGCM_ASYNC_EXECUTE: return "VINF_HGCM_ASYNC_EXECUTE";
    case -1: return "VERR_GENERAL_FAILURE";
    case -2: return "VERR_INVALID_PARAMETER";
    case -10: return "VERR_PERMISSION_DENIED";
    case -37: return "VERR_NOT_SUPPORTED";
    case -38: return "VERR_ACCESS_DENIED";
    case -40: return "VERR_TIMEOUT";
    case -41: return "VERR_BUFFER_OVERFLOW";
    case -78: return "VERR_NOT_FOUND";
    case -102: return "VERR_FILE_NOT_FOUND";
    case -103: return "VERR_PATH_NOT_FOUND";
    case -105: return "VERR_ALREADY_EXISTS";
    case -201: return "VERR_NO_MORE_FILES";
    }
    snprintf(buf, sizeof(buf), "rc=%d", rc);
    return buf;
}
