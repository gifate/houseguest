/*
 * Houseguest - VirtualBox guest properties (HGCM service "VBoxGuestPropSvc")
 * SPDX-License-Identifier: MIT
 */
#ifndef HOUSEGUEST_GUESTPROP_H
#define HOUSEGUEST_GUESTPROP_H

#include <stdint.h>
#include "vmmdev.h"

#define GP_FN_GET_PROP        1
#define GP_FN_SET_PROP        2   /* name, value, flags */
#define GP_FN_SET_PROP_VALUE  3
#define GP_FN_DEL_PROP        4
#define GP_FN_GET_NOTIFICATION 6   /* waits on the host until a matching property changes */

#define GP_MAX_NAME   64
#define GP_MAX_VALUE  1024

typedef struct {
    hg_dev_t *dev;
    uint32_t  client;
    hg_dma_t  buf;     /* 8 KB scratch */
    hg_dma_t *req;     /* if set, gp_wait() sends its request from here (a fixed address) */
} gp_ctx_t;

int  gp_open(gp_ctx_t *g, hg_dev_t *dev);
void gp_close(gp_ctx_t *g);
int  gp_set(gp_ctx_t *g, const char *name, const char *value);   /* value NULL = delete */
/* with flags, e.g. "TRANSRESET": the host deletes the property when the VM resets or powers off */
int  gp_set_flags(gp_ctx_t *g, const char *name, const char *value, const char *flags);
int  gp_get(gp_ctx_t *g, const char *name, char *value, size_t len, uint64_t *ts_ns);
/* Wait on the host (as long as it takes) until a property matching patterns ("|" separated,
 * * wildcards) changes after *ts_ns; *ts_ns becomes the change's time stamp, name and value get
 * the changed property (either may be NULL). Passing the last time stamp back gets every change in
 * order, also those made while no wait was pending. Use its own context: the call holds the
 * context's buffer and HGCM client until it returns. */
int  gp_wait(gp_ctx_t *g, const char *patterns, uint64_t *ts_ns, char *name, size_t nlen,
             char *value, size_t vlen);

#endif
