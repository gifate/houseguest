/*
 * Houseguest - VirtualBox shared folders client
 * SPDX-License-Identifier: MIT
 */
#include <errno.h>
#include <string.h>
#include "shfl.h"

int sf_ctx_init(sf_ctx_t *c, hg_dev_t *dev, uint32_t client)
{
    c->dev = dev;
    c->client = client;
    return hg_dma_alloc(&c->buf, SF_CTX_DATA + SF_CTX_DATALEN, 0);
}

void sf_ctx_fini(sf_ctx_t *c)
{
    hg_dma_free(&c->buf);
}

int sf_connect(hg_dev_t *dev, uint32_t *client)
{
    return hg_hgcm_connect(dev, "VBoxSharedFolders", client);
}

static int call(sf_ctx_t *c, uint32_t fn, hg_parm_t *p, unsigned n)
{
    int32_t result = 0;
    int rc = hg_hgcm_call(c->dev, c->client, fn, p, n, &result);
    if (rc < 0)
        return rc;
    return result;
}

static void p32(hg_parm_t *p, uint32_t v)
{
    memset(p, 0, sizeof(*p));
    p->type = HG_HGCM_PARM_32BIT;
    p->v32 = v;
}

static void p64(hg_parm_t *p, uint64_t v)
{
    memset(p, 0, sizeof(*p));
    p->type = HG_HGCM_PARM_64BIT;
    p->v64 = v;
}

static void pbuf(hg_parm_t *p, sf_ctx_t *c, uint32_t off, uint32_t size, uint32_t dir)
{
    memset(p, 0, sizeof(*p));
    p->type = HG_HGCM_PARM_PAGELIST;
    p->buf = &c->buf;
    p->off = off;
    p->size = size;
    p->dir = dir;
}

/* put a UTF-8 shared-folder string at offset off; returns its byte size, 0 if too long */
static uint32_t put_string(sf_ctx_t *c, uint32_t off, const char *s)
{
    size_t n = strlen(s);
    sf_string_t *str = (sf_string_t *)((uint8_t *)c->buf.va + off);

    if (n + 1 > 8192 - 4)
        return 0;
    str->size = (uint16_t)(n + 1);
    str->length = (uint16_t)n;
    memcpy(str->utf8, s, n + 1);
    return (uint32_t)(4 + n + 1);
}

int sf_set_utf8(sf_ctx_t *c)
{
    return call(c, SF_FN_SET_UTF8, NULL, 0);
}

int sf_query_mappings(sf_ctx_t *c, sf_mapping_t *out, uint32_t *count)
{
    hg_parm_t p[3];
    uint32_t cap = *count;
    int rc;

    if (cap > 64)
        cap = 64;
    p32(&p[0], SF_MF_UTF8);
    p32(&p[1], cap);
    pbuf(&p[2], c, SF_CTX_DATA, cap * (uint32_t)sizeof(sf_mapping_t), HG_HGCM_DIR_FROM_HOST);
    rc = call(c, SF_FN_QUERY_MAPPINGS, p, 3);
    if (rc >= 0) {
        uint32_t got = p[1].v32;
        if (got > cap)
            got = cap;
        memcpy(out, sf_data(c), got * sizeof(sf_mapping_t));
        *count = got;
    }
    return rc;
}

int sf_query_map_name(sf_ctx_t *c, uint32_t root, char *name, size_t len)
{
    hg_parm_t p[2];
    sf_string_t *s = (sf_string_t *)sf_data(c);
    int rc;

    memset(s, 0, 4 + 1024);
    s->size = 1024;
    p32(&p[0], root);
    pbuf(&p[1], c, SF_CTX_DATA, 4 + 1024, HG_HGCM_DIR_BOTH);
    rc = call(c, SF_FN_QUERY_MAP_NAME, p, 2);
    if (rc >= 0) {
        size_t n = s->length < len - 1 ? s->length : len - 1;
        memcpy(name, s->utf8, n);
        name[n] = '\0';
    }
    return rc;
}

int sf_map_folder(sf_ctx_t *c, const char *name, uint32_t *root)
{
    hg_parm_t p[4];
    uint32_t sz = put_string(c, SF_CTX_PATH1, name);
    int rc;

    if (sz == 0)
        return VERR_FILENAME_TOO_LONG_LOCAL;
    pbuf(&p[0], c, SF_CTX_PATH1, sz, HG_HGCM_DIR_TO_HOST);
    p32(&p[1], SF_ROOT_NIL);
    p32(&p[2], '/');
    p32(&p[3], 1);
    rc = call(c, SF_FN_MAP_FOLDER, p, 4);
    if (rc >= 0)
        *root = p[1].v32;
    return rc;
}

int sf_unmap_folder(sf_ctx_t *c, uint32_t root)
{
    hg_parm_t p[1];
    p32(&p[0], root);
    return call(c, SF_FN_UNMAP_FOLDER, p, 1);
}

int sf_create(sf_ctx_t *c, uint32_t root, const char *path, uint32_t flags,
              sf_createparms_t *out)
{
    hg_parm_t p[3];
    sf_createparms_t *cp = (sf_createparms_t *)((uint8_t *)c->buf.va + SF_CTX_PARMS);
    uint32_t sz = put_string(c, SF_CTX_PATH1, path);
    int rc;

    if (sz == 0)
        return VERR_FILENAME_TOO_LONG_LOCAL;
    memset(cp, 0, sizeof(*cp));
    cp->handle = SF_HANDLE_NIL;
    cp->create_flags = flags;
    if (out)
        cp->info = out->info;   /* initial attributes (mode) for new objects */
    p32(&p[0], root);
    pbuf(&p[1], c, SF_CTX_PATH1, sz, HG_HGCM_DIR_TO_HOST);
    pbuf(&p[2], c, SF_CTX_PARMS, sizeof(*cp), HG_HGCM_DIR_BOTH);
    rc = call(c, SF_FN_CREATE, p, 3);
    if (rc >= 0 && out)
        *out = *cp;
    return rc;
}

int sf_close(sf_ctx_t *c, uint32_t root, uint64_t handle)
{
    hg_parm_t p[2];
    p32(&p[0], root);
    p64(&p[1], handle);
    return call(c, SF_FN_CLOSE, p, 2);
}

static int rw(sf_ctx_t *c, uint32_t fn, uint32_t root, uint64_t handle, uint64_t off,
              uint32_t *len, uint32_t dir)
{
    hg_parm_t p[5];
    int rc;

    if (*len > SF_CTX_DATALEN)
        *len = SF_CTX_DATALEN;
    p32(&p[0], root);
    p64(&p[1], handle);
    p64(&p[2], off);
    p32(&p[3], *len);
    pbuf(&p[4], c, SF_CTX_DATA, *len, dir);
    rc = call(c, fn, p, 5);
    if (rc >= 0)
        *len = p[3].v32;
    return rc;
}

int sf_read(sf_ctx_t *c, uint32_t root, uint64_t handle, uint64_t off, uint32_t *len)
{
    return rw(c, SF_FN_READ, root, handle, off, len, HG_HGCM_DIR_FROM_HOST);
}

int sf_write(sf_ctx_t *c, uint32_t root, uint64_t handle, uint64_t off, uint32_t *len)
{
    return rw(c, SF_FN_WRITE, root, handle, off, len, HG_HGCM_DIR_TO_HOST);
}

int sf_list(sf_ctx_t *c, uint32_t root, uint64_t handle, uint32_t *len,
            uint32_t *resume, uint32_t *count)
{
    hg_parm_t p[8];
    int rc;

    if (*len > SF_CTX_DATALEN)
        *len = SF_CTX_DATALEN;
    p32(&p[0], root);
    p64(&p[1], handle);
    p32(&p[2], SF_LIST_NONE);
    p32(&p[3], *len);
    pbuf(&p[4], c, 0, 0, HG_HGCM_DIR_TO_HOST);          /* no wildcard */
    pbuf(&p[5], c, SF_CTX_DATA, *len, HG_HGCM_DIR_FROM_HOST);
    p32(&p[6], *resume);
    p32(&p[7], 0);
    rc = call(c, SF_FN_LIST, p, 8);
    if (rc >= 0) {
        *len = p[3].v32;
        *resume = p[6].v32;
        *count = p[7].v32;
    }
    return rc;
}

int sf_info(sf_ctx_t *c, uint32_t root, uint64_t handle, uint32_t flags,
            void *info, uint32_t *len)
{
    hg_parm_t p[5];
    uint8_t *b = (uint8_t *)c->buf.va + SF_CTX_PARMS;
    int rc;

    if (*len > 8192)
        return -2;
    memcpy(b, info, *len);
    p32(&p[0], root);
    p64(&p[1], handle);
    p32(&p[2], flags);
    p32(&p[3], *len);
    pbuf(&p[4], c, SF_CTX_PARMS, *len, HG_HGCM_DIR_BOTH);
    rc = call(c, SF_FN_INFORMATION, p, 5);
    if (rc >= 0) {
        *len = p[3].v32;
        memcpy(info, b, *len);
    }
    return rc;
}

int sf_remove(sf_ctx_t *c, uint32_t root, const char *path, uint32_t flags)
{
    hg_parm_t p[3];
    uint32_t sz = put_string(c, SF_CTX_PATH1, path);

    if (sz == 0)
        return VERR_FILENAME_TOO_LONG_LOCAL;
    p32(&p[0], root);
    pbuf(&p[1], c, SF_CTX_PATH1, sz, HG_HGCM_DIR_TO_HOST);
    p32(&p[2], flags);
    return call(c, SF_FN_REMOVE, p, 3);
}

int sf_rename(sf_ctx_t *c, uint32_t root, const char *src, const char *dst, uint32_t flags)
{
    hg_parm_t p[4];
    uint32_t s1 = put_string(c, SF_CTX_PATH1, src);
    uint32_t s2 = put_string(c, SF_CTX_PATH2, dst);

    if (s1 == 0 || s2 == 0)
        return VERR_FILENAME_TOO_LONG_LOCAL;
    p32(&p[0], root);
    pbuf(&p[1], c, SF_CTX_PATH1, s1, HG_HGCM_DIR_TO_HOST);
    pbuf(&p[2], c, SF_CTX_PATH2, s2, HG_HGCM_DIR_TO_HOST);
    p32(&p[3], flags);
    return call(c, SF_FN_RENAME, p, 4);
}

int sf_flush(sf_ctx_t *c, uint32_t root, uint64_t handle)
{
    hg_parm_t p[2];
    p32(&p[0], root);
    p64(&p[1], handle);
    return call(c, SF_FN_FLUSH, p, 2);
}

int sf_errno(int vrc)
{
    switch (vrc) {
    case -2: case -4: case -6: case -22402: return EINVAL;
    case -8: return ENOMEM;
    case -10: case -38: case -114: case -116: return EACCES;
    case -12: case -36: case -37: case -19: return ENOTSUP;
    case -39: return EINTR;
    case -40: return ETIMEDOUT;
    case -41: case -42: return EOVERFLOW;
    case -52: return EAGAIN;
    case -58: case -104: return EILSEQ;
    case -70: return ECANCELED;
    case -78: case -102: case -103: return ENOENT;
    case -105: return EEXIST;
    case -106: return EMFILE;
    case -107: case -108: return EINVAL;
    case -113: return EROFS;
    case -117: return EACCES;
    case -119: return EXDEV;
    case -120: return ENAMETOOLONG;
    case -125: return ENOTEMPTY;
    case -126: return ENOTDIR;
    case -127: return EISDIR;
    case -128: return EFBIG;
    case -138: return EBUSY;
    case -139: case -140: return EINVAL;
    case -145: return ENOENT;
    case -152: return ENOSPC;
    case -156: return ELOOP;
    case -301: return EPIPE;
    case -100: case -250: case -257: return EIO;
    }
    return EIO;
}
