/*
 * Houseguest - VirtualBox guest properties client
 * SPDX-License-Identifier: MIT
 */
#include <string.h>
#include "guestprop.h"

int gp_open(gp_ctx_t *g, hg_dev_t *dev)
{
    int rc;

    g->dev = dev;
    g->client = 0;
    g->req = NULL;
    if (hg_dma_alloc(&g->buf, 8192, 0) != 0)
        return HG_VERR_GENERAL_FAILURE;
    rc = hg_hgcm_connect(dev, "VBoxGuestPropSvc", &g->client);
    if (rc < 0)
        hg_dma_free(&g->buf);
    return rc;
}

void gp_close(gp_ctx_t *g)
{
    if (g->client)
        hg_hgcm_disconnect(g->dev, g->client);
    g->client = 0;
    hg_dma_free(&g->buf);
}

static void pbuf(hg_parm_t *p, gp_ctx_t *g, uint32_t off, uint32_t size, uint32_t dir)
{
    memset(p, 0, sizeof(*p));
    p->type = HG_HGCM_PARM_PAGELIST;
    p->buf = &g->buf;
    p->off = off;
    p->size = size;
    p->dir = dir;
}

int gp_set(gp_ctx_t *g, const char *name, const char *value)
{
    hg_parm_t p[2];
    char *b = g->buf.va;
    size_t nl = strlen(name) + 1, vl;
    int32_t result = 0;
    int rc;

    if (nl > GP_MAX_NAME)
        return HG_VERR_INVALID_PARAMETER;
    memcpy(b, name, nl);
    pbuf(&p[0], g, 0, (uint32_t)nl, HG_HGCM_DIR_TO_HOST);
    if (value == NULL) {
        rc = hg_hgcm_call(g->dev, g->client, GP_FN_DEL_PROP, p, 1, &result);
    } else {
        vl = strlen(value) + 1;
        if (vl > GP_MAX_VALUE)
            return HG_VERR_INVALID_PARAMETER;
        memcpy(b + 128, value, vl);
        pbuf(&p[1], g, 128, (uint32_t)vl, HG_HGCM_DIR_TO_HOST);
        rc = hg_hgcm_call(g->dev, g->client, GP_FN_SET_PROP_VALUE, p, 2, &result);
    }
    return rc < 0 ? rc : result;
}

int gp_set_flags(gp_ctx_t *g, const char *name, const char *value, const char *flags)
{
    hg_parm_t p[3];
    char *b = g->buf.va;
    size_t nl = strlen(name) + 1, vl = strlen(value) + 1, fl = strlen(flags) + 1;
    int32_t result = 0;
    int rc;

    if (nl > GP_MAX_NAME || vl > GP_MAX_VALUE || fl > 64)
        return HG_VERR_INVALID_PARAMETER;
    memcpy(b, name, nl);
    memcpy(b + 128, value, vl);
    memcpy(b + 128 + GP_MAX_VALUE + 64, flags, fl);
    pbuf(&p[0], g, 0, (uint32_t)nl, HG_HGCM_DIR_TO_HOST);
    pbuf(&p[1], g, 128, (uint32_t)vl, HG_HGCM_DIR_TO_HOST);
    pbuf(&p[2], g, 128 + GP_MAX_VALUE + 64, (uint32_t)fl, HG_HGCM_DIR_TO_HOST);
    rc = hg_hgcm_call(g->dev, g->client, GP_FN_SET_PROP, p, 3, &result);
    return rc < 0 ? rc : result;
}
int gp_wait(gp_ctx_t *g, const char *patterns, uint64_t *ts_ns, char *name, size_t nlen,
            char *value, size_t vlen)
{
    hg_parm_t p[4];
    char *b = g->buf.va;
    size_t pl = strlen(patterns) + 1;
    int32_t result = 0;
    int rc;

    if (pl > 1024)
        return HG_VERR_INVALID_PARAMETER;
    memcpy(b, patterns, pl);
    memset(b + 1024, 0, 4096 + 1);
    pbuf(&p[0], g, 0, (uint32_t)pl, HG_HGCM_DIR_TO_HOST);
    memset(&p[1], 0, sizeof(p[1]));
    p[1].type = HG_HGCM_PARM_64BIT;
    p[1].v64 = *ts_ns;
    pbuf(&p[2], g, 1024, 4096, HG_HGCM_DIR_FROM_HOST);   /* name, value, flags of the change */
    memset(&p[3], 0, sizeof(p[3]));
    p[3].type = HG_HGCM_PARM_32BIT;
    if (g->req)
        rc = hg_hgcm_call_buf(g->dev, g->req, g->client, GP_FN_GET_NOTIFICATION, p, 4, &result, 0);
    else
        rc = hg_hgcm_call_to(g->dev, g->client, GP_FN_GET_NOTIFICATION, p, 4, &result, 0);
    if (rc < 0)
        return rc;
    if (result >= 0) {
        /* the buffer holds "name\0value\0flags\0..." */
        const char *n = b + 1024;
        const char *v = memchr(n, '\0', 4096) ? n + strlen(n) + 1 : n;
        *ts_ns = p[1].v64;
        if (name && nlen) {
            strncpy(name, n, nlen - 1);
            name[nlen - 1] = '\0';
        }
        if (value && vlen) {
            strncpy(value, v < b + 1024 + 4096 ? v : "", vlen - 1);
            value[vlen - 1] = '\0';
        }
    }
    return result;
}
int gp_get(gp_ctx_t *g, const char *name, char *value, size_t len, uint64_t *ts_ns)
{
    hg_parm_t p[4];
    char *b = g->buf.va;
    size_t nl = strlen(name) + 1;
    int32_t result = 0;
    int rc;

    if (nl > GP_MAX_NAME)
        return HG_VERR_INVALID_PARAMETER;
    memcpy(b, name, nl);
    memset(b + 128, 0, 4096);
    pbuf(&p[0], g, 0, (uint32_t)nl, HG_HGCM_DIR_TO_HOST);
    pbuf(&p[1], g, 128, 4096, HG_HGCM_DIR_FROM_HOST);
    memset(&p[2], 0, sizeof(p[2]));
    p[2].type = HG_HGCM_PARM_64BIT;
    memset(&p[3], 0, sizeof(p[3]));
    p[3].type = HG_HGCM_PARM_32BIT;
    rc = hg_hgcm_call(g->dev, g->client, GP_FN_GET_PROP, p, 4, &result);
    if (rc < 0)
        return rc;
    if (result >= 0) {
        /* buffer holds "value\0flags\0" */
        strncpy(value, b + 128, len - 1);
        value[len - 1] = '\0';
        if (ts_ns)
            *ts_ns = p[2].v64;
    }
    return result;
}
