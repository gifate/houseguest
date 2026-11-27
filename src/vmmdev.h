/*
 * Houseguest - VirtualBox guest services for QNX 8.0
 * VMMDev (PCI 80EE:CAFE) access layer.
 *
 * SPDX-License-Identifier: MIT
 *
 * The request layouts below describe the VirtualBox VMMDev guest/host
 * interface. They are written for this project (not copied from the
 * VirtualBox or Linux sources); field sizes are checked with
 * static asserts against the documented sizes of the interface.
 */
#ifndef HOUSEGUEST_VMMDEV_H
#define HOUSEGUEST_VMMDEV_H

#include <stdint.h>
#include <stddef.h>
#include <pthread.h>

#define HG_VMMDEV_VENDOR        0x80EEu
#define HG_VMMDEV_DEVICE        0xCAFEu

#define HG_VMMDEV_VERSION       0x00010004u   /* interface version 1.4 */
#define HG_REQ_HDR_VERSION      0x00010001u

/* VBOXOSTYPE: QNX family, 64-bit flag */
#define HG_OSTYPE_QNX           0x000A0000u
#define HG_OSTYPE_X64           0x00000100u

/* request types */
enum {
    HG_REQ_GET_HOST_VERSION   = 4,
    HG_REQ_GET_HOST_TIME      = 10,
    HG_REQ_ACK_EVENTS         = 41,
    HG_REQ_CTL_FILTER_MASK    = 42,
    HG_REQ_REPORT_GUEST_INFO  = 50,
    HG_REQ_HGCM_CONNECT       = 60,
    HG_REQ_HGCM_DISCONNECT    = 61,
    HG_REQ_HGCM_CALL64        = 63,
    HG_REQ_HGCM_CANCEL2       = 65,
};

/* host feature bits (GET_HOST_VERSION) */
#define HG_HOSTF_HGCM_PHYS_PAGE_LIST   0x00000001u

/* event bits */
#define HG_EVENT_HGCM                  0x00000002u

/* HGCM */
#define HG_HGCM_LOC_LOCALHOST_EXISTING 2u
#define HG_HGCM_REQ_DONE               0x00000001u
#define HG_HGCM_REQ_CANCELLED          0x00000002u

enum {
    HG_HGCM_PARM_32BIT    = 1,
    HG_HGCM_PARM_64BIT    = 2,
    HG_HGCM_PARM_LINADDR  = 4,     /* only used with size 0 (empty buffer) */
    HG_HGCM_PARM_PAGELIST = 10,
};

#define HG_HGCM_DIR_TO_HOST    0x00000001u
#define HG_HGCM_DIR_FROM_HOST  0x00000002u
#define HG_HGCM_DIR_BOTH       0x00000003u

/* VirtualBox status codes used here */
#define HG_VINF_SUCCESS                0
#define HG_VINF_HGCM_ASYNC_EXECUTE     2903
#define HG_VERR_GENERAL_FAILURE        (-1)
#define HG_VERR_INVALID_PARAMETER      (-2)
#define HG_VERR_NOT_SUPPORTED          (-37)
#define HG_VERR_TIMEOUT                (-40)
#define HG_VERR_NOT_FOUND              (-78)
#define HG_VERR_BUFFER_OVERFLOW        (-41)

#pragma pack(push, 4)

typedef struct {
    uint32_t size;          /* whole request, bytes */
    uint32_t version;       /* HG_REQ_HDR_VERSION */
    uint32_t type;          /* HG_REQ_* */
    int32_t  rc;            /* filled by host */
    uint32_t reserved1;
    uint32_t requestor;     /* 0 = legacy */
} hg_req_hdr_t;

typedef struct {
    hg_req_hdr_t hdr;
    uint64_t     time_ms;   /* host UTC, milliseconds since 1970 */
} hg_req_hosttime_t;

typedef struct {
    hg_req_hdr_t hdr;
    uint16_t     major;
    uint16_t     minor;
    uint32_t     build;
    uint32_t     revision;
    uint32_t     features;
} hg_req_hostver_t;

typedef struct {
    hg_req_hdr_t hdr;
    uint32_t     iface_version;
    uint32_t     os_type;
} hg_req_guestinfo_t;

typedef struct {
    hg_req_hdr_t hdr;
    uint32_t     events;
} hg_req_events_t;

typedef struct {
    hg_req_hdr_t hdr;
    uint32_t     or_mask;
    uint32_t     not_mask;
} hg_req_mask_t;

typedef struct {
    hg_req_hdr_t hdr;
    uint32_t     flags;     /* HG_HGCM_REQ_* */
    int32_t      result;    /* service result */
} hg_hgcm_hdr_t;

typedef struct {
    hg_hgcm_hdr_t h;
    uint32_t      loc_type;
    char          name[128];
    uint32_t      client_id;
} hg_hgcm_connect_t;

typedef struct {
    hg_hgcm_hdr_t h;
    uint32_t      client_id;
} hg_hgcm_disconnect_t;

typedef struct {
    hg_hgcm_hdr_t h;
    uint32_t      client_id;
    uint32_t      function;
    uint32_t      parm_count;
} hg_hgcm_call_t;

typedef struct {
    hg_req_hdr_t hdr;
    uint32_t     phys_req;  /* physical address of the request to cancel */
} hg_hgcm_cancel2_t;

typedef struct {
    uint32_t type;
    union {
        uint32_t v32;
        uint64_t v64;
        struct { uint32_t size; uint64_t addr; } ptr;
        struct { uint32_t size; uint32_t offset; } pl;
    } u;
} hg_hgcm_parm_t;

typedef struct {
    uint32_t flags;               /* HG_HGCM_DIR_* */
    uint16_t first_page_offset;
    uint16_t page_count;
    uint64_t pages[1];
} hg_hgcm_pagelist_t;

typedef struct {
    uint32_t size;
    uint32_t version;
    uint32_t host_events;
    uint32_t guest_event_mask;
} hg_vmmdev_memory_t;

#pragma pack(pop)

_Static_assert(sizeof(hg_req_hdr_t) == 24, "hdr");
_Static_assert(sizeof(hg_req_hosttime_t) == 32, "hosttime");
_Static_assert(sizeof(hg_req_hostver_t) == 40, "hostver");
_Static_assert(sizeof(hg_req_guestinfo_t) == 32, "guestinfo");
_Static_assert(sizeof(hg_req_events_t) == 28, "events");
_Static_assert(sizeof(hg_hgcm_hdr_t) == 32, "hgcmhdr");
_Static_assert(sizeof(hg_hgcm_connect_t) == 32 + 132 + 4, "connect");
_Static_assert(sizeof(hg_hgcm_disconnect_t) == 36, "disconnect");
_Static_assert(sizeof(hg_hgcm_call_t) == 44, "call");
_Static_assert(sizeof(hg_hgcm_parm_t) == 16, "parm64");
_Static_assert(sizeof(hg_hgcm_pagelist_t) == 16, "pagelist");

/* ---- physically contiguous buffers ---- */
typedef struct {
    void     *va;
    uint64_t  pa;
    size_t    len;
    int       typed;    /* 1: typed memory below 4 GB; 0: any contiguous memory (checked against 4 GB if asked) */
} hg_dma_t;

int  hg_dma_alloc(hg_dma_t *d, size_t len, int below4g);
void hg_dma_free(hg_dma_t *d);

/* ---- device ---- */
typedef struct hg_dev {
    void       *pci_hdl;
    uint32_t    bdf;
    uint64_t    io_port;
    uintptr_t   io;
    uint64_t    mmio_pa;
    size_t      mmio_len;
    volatile hg_vmmdev_memory_t *mmio;
    int         irq;
    uint16_t    host_major, host_minor;
    uint32_t    host_build, host_rev, host_features;
    /* small-request slots (below 4 GB) */
    hg_dma_t    slots;
    uint32_t    slot_used;     /* bitmap */
    pthread_mutex_t lock;
    pthread_cond_t  cond;
    int         use_irq;       /* completion by interrupt (else polling) */
    volatile unsigned irq_count;
    volatile unsigned waits;           /* HGCM requests that had to wait */
    /* the 50 ms fallback timer fired: the host was still busy (slow) or the
     * request was already done and the interrupt did not wake us (missed) */
    volatile unsigned slow_waits, missed_wakeups;
    volatile unsigned timeouts, lost_slots;   /* HGCM requests given up / whose slot stays taken */
    int         last_cancel_rc;
    int         filter_rc;
    int         irq_attached;      /* 0 pending, 1 ok, -1 failed */
    unsigned    timeout_ms;
} hg_dev_t;

#define HG_SLOT_SIZE   8192u
#define HG_SLOT_COUNT  32u

int  hg_dev_open(hg_dev_t *dev, int exclusive);
void hg_dev_close(hg_dev_t *dev);

/* submit a plain request in a slot; returns host rc */
int  hg_req_submit(hg_dev_t *dev, hg_req_hdr_t *req);
void *hg_slot_get(hg_dev_t *dev, uint64_t *pa);
void hg_slot_put(hg_dev_t *dev, void *va);

int  hg_get_host_time(hg_dev_t *dev, uint64_t *ms);
int  hg_report_guest_info(hg_dev_t *dev);

/* ---- HGCM ---- */
typedef struct {
    uint32_t type;          /* HG_HGCM_PARM_32BIT / 64BIT / PAGELIST */
    uint32_t v32;
    uint64_t v64;
    hg_dma_t *buf;          /* for PAGELIST: contiguous buffer */
    uint32_t off;           /* offset in buf */
    uint32_t size;          /* in: bytes; out: bytes transferred */
    uint32_t dir;           /* HG_HGCM_DIR_* */
} hg_parm_t;

int hg_hgcm_connect(hg_dev_t *dev, const char *service, uint32_t *client_id);
int hg_hgcm_disconnect(hg_dev_t *dev, uint32_t client_id);
/* returns VMMDev rc (<0 error); *result gets the service result */
int hg_hgcm_call(hg_dev_t *dev, uint32_t client_id, uint32_t fn,
                 hg_parm_t *p, unsigned n, int32_t *result);
/* the same with its own time limit; 0 = wait as long as the host takes (notifications) */
int hg_hgcm_call_to(hg_dev_t *dev, uint32_t client_id, uint32_t fn,
                    hg_parm_t *p, unsigned n, int32_t *result, unsigned timeout_ms);
/* the same in a request buffer the caller owns (below 4 GB, at least HG_SLOT_SIZE bytes) */
int hg_hgcm_call_buf(hg_dev_t *dev, hg_dma_t *req, uint32_t client_id, uint32_t fn,
                     hg_parm_t *p, unsigned n, int32_t *result, unsigned timeout_ms);
/* ask the host to drop the request at physical address pa (CANCEL2); returns the host's rc */
int hg_hgcm_cancel(hg_dev_t *dev, uint64_t pa);
/* per thread: requests given up whose memory the host may still write (their buffers must not be reused) */
extern __thread unsigned hg_tl_lost;

/* completion by interrupt: start a thread that services the VMMDev IRQ */
int hg_irq_start(hg_dev_t *dev);

const char *hg_rc_str(int rc);

#endif
