/*
 * Houseguest - VirtualBox shared folders (HGCM service "VBoxSharedFolders")
 * SPDX-License-Identifier: MIT
 *
 * Function numbers and structure layouts follow the shared-folder host
 * interface as published under the MIT license in Linux
 * fs/vboxsf/shfl_hostintf.h, Copyright (C) 2006-2018 Oracle Corporation.
 * The notice and license text are in THIRD-PARTY-NOTICES.md.
 */
#ifndef HOUSEGUEST_SHFL_H
#define HOUSEGUEST_SHFL_H

#include <stdint.h>
#include "vmmdev.h"

enum {
    SF_FN_QUERY_MAPPINGS = 1,
    SF_FN_QUERY_MAP_NAME = 2,
    SF_FN_CREATE         = 3,
    SF_FN_CLOSE          = 4,
    SF_FN_READ           = 5,
    SF_FN_WRITE          = 6,
    SF_FN_LIST           = 8,
    SF_FN_INFORMATION    = 9,
    SF_FN_REMOVE         = 11,
    SF_FN_UNMAP_FOLDER   = 13,
    SF_FN_RENAME         = 14,
    SF_FN_FLUSH          = 15,
    SF_FN_SET_UTF8       = 16,
    SF_FN_MAP_FOLDER     = 17,
    SF_FN_WAIT_FOR_MAPPINGS_CHANGES = 22,   /* VirtualBox 6.0 and later */
};

#define SF_MF_UTF8          0x00000001u   /* QUERY_MAPPINGS flags: values of the host interface */
#define SF_MF_AUTOMOUNT     0x00000010u
#define VERR_FILENAME_TOO_LONG_LOCAL (-120)
#define SF_HANDLE_NIL       0xFFFFFFFFFFFFFFFFull
#define SF_ROOT_NIL         0xFFFFFFFFu

/* create flags */
#define SF_CF_LOOKUP                 0x00000001u
#define SF_CF_DIRECTORY              0x00000004u
#define SF_CF_ACT_OPEN_IF_EXISTS     0x00000000u
#define SF_CF_ACT_FAIL_IF_EXISTS     0x00000010u
#define SF_CF_ACT_REPLACE_IF_EXISTS  0x00000020u
#define SF_CF_ACT_OVERWRITE_IF_EXISTS 0x00000030u
#define SF_CF_ACT_CREATE_IF_NEW      0x00000000u
#define SF_CF_ACT_FAIL_IF_NEW        0x00000100u
#define SF_CF_ACCESS_READ            0x00001000u
#define SF_CF_ACCESS_WRITE           0x00002000u
#define SF_CF_ACCESS_READWRITE       0x00003000u
#define SF_CF_ACCESS_ATTR_READ       0x00010000u
#define SF_CF_ACCESS_ATTR_READWRITE  0x00030000u
#define SF_CF_ACCESS_APPEND          0x00040000u

/* create result */
enum { SF_NO_RESULT, SF_PATH_NOT_FOUND, SF_FILE_NOT_FOUND, SF_FILE_EXISTS,
       SF_FILE_CREATED, SF_FILE_REPLACED };

/* object type bits in mode */
#define SF_TYPE_DIRECTORY   0040000u
#define SF_TYPE_FILE        0100000u
#define SF_TYPE_SYMLINK     0120000u
#define SF_TYPE_MASK        0170000u

#define SF_INFO_GET         0x0u
#define SF_INFO_SET         0x1u
#define SF_INFO_SIZE        0x4u
#define SF_INFO_FILE        0x8u
#define SF_INFO_VOLUME      0x10u

#define SF_REMOVE_FILE      0x1u
#define SF_REMOVE_DIR       0x2u
#define SF_RENAME_FILE      0x1u
#define SF_RENAME_DIR       0x2u
#define SF_RENAME_REPLACE   0x4u

#define SF_LIST_NONE        0u

#pragma pack(push, 1)
typedef struct {
    uint16_t size;      /* bytes available for the string */
    uint16_t length;    /* bytes used, without terminator */
    char     utf8[2];
} sf_string_t;

typedef struct {
    uint32_t uid, gid, hardlinks, inode_id_device;
    uint64_t inode_id;
    uint32_t flags, generation_id, device;
} sf_unix_attr_t;

typedef struct {
    int64_t  size;
    int64_t  allocated;
    int64_t  atime_ns, mtime_ns, ctime_ns, btime_ns;  /* ns since 1970 */
    uint32_t mode;
    uint32_t additional;
    union { sf_unix_attr_t unix_attr; int64_t easize; } u;
} sf_objinfo_t;

typedef struct {
    uint64_t     handle;
    uint32_t     result;
    uint32_t     create_flags;
    sf_objinfo_t info;
} sf_createparms_t;

typedef struct {
    sf_objinfo_t info;
    uint16_t     short_name_len;
    uint16_t     short_name[14];
    sf_string_t  name;
} sf_dirinfo_t;

typedef struct {
    int64_t  total_bytes;
    int64_t  avail_bytes;
    uint32_t bytes_per_unit;
    uint32_t bytes_per_sector;
    uint32_t serial;
    uint32_t max_component_len;
    uint8_t  remote, case_sensitive, read_only, supports_unicode, compressed, file_compression;
} sf_volinfo_t;

typedef struct {
    uint32_t status;
    uint32_t root;
} sf_mapping_t;
#pragma pack(pop)

_Static_assert(sizeof(sf_objinfo_t) == 92, "objinfo");
_Static_assert(sizeof(sf_createparms_t) == 108, "createparms");
#define SF_DIRINFO_NAME_OFF  (offsetof(sf_dirinfo_t, name.utf8))

/* per-thread scratch buffer (physically contiguous) */
#define SF_CTX_PATH1   0u
#define SF_CTX_PATH2   8192u
#define SF_CTX_PARMS   16384u
#define SF_CTX_DATA    32768u
#define SF_CTX_DATALEN (512u * 1024u)

typedef struct {
    hg_dev_t *dev;
    uint32_t  client;
    hg_dma_t  buf;
    unsigned  lost_mark;   /* hg_tl_lost when the context was taken (see ctx_put in houseguestd.c) */
} sf_ctx_t;

int  sf_ctx_init(sf_ctx_t *c, hg_dev_t *dev, uint32_t client);
void sf_ctx_fini(sf_ctx_t *c);
static inline uint8_t *sf_data(sf_ctx_t *c) { return (uint8_t *)c->buf.va + SF_CTX_DATA; }

/* All functions return a VirtualBox status (0 / >0 ok, <0 error). */
int sf_connect(hg_dev_t *dev, uint32_t *client);
int sf_set_utf8(sf_ctx_t *c);
int sf_query_mappings(sf_ctx_t *c, sf_mapping_t *out, uint32_t *count);
int sf_query_map_name(sf_ctx_t *c, uint32_t root, char *name, size_t len);
int sf_map_folder(sf_ctx_t *c, const char *name, uint32_t *root);
int sf_unmap_folder(sf_ctx_t *c, uint32_t root);
/* path: '/'-separated, relative to the share root, starting with '/' */
int sf_create(sf_ctx_t *c, uint32_t root, const char *path, uint32_t flags,
              sf_createparms_t *out);
int sf_close(sf_ctx_t *c, uint32_t root, uint64_t handle);
int sf_read(sf_ctx_t *c, uint32_t root, uint64_t handle, uint64_t off,
            uint32_t *len);                       /* data in sf_data(c) */
int sf_write(sf_ctx_t *c, uint32_t root, uint64_t handle, uint64_t off,
             uint32_t *len);                      /* data from sf_data(c) */
int sf_list(sf_ctx_t *c, uint32_t root, uint64_t handle, uint32_t *len,
            uint32_t *resume, uint32_t *count);   /* entries in sf_data(c) */
int sf_info(sf_ctx_t *c, uint32_t root, uint64_t handle, uint32_t flags,
            void *info, uint32_t *len);
int sf_remove(sf_ctx_t *c, uint32_t root, const char *path, uint32_t flags);
int sf_rename(sf_ctx_t *c, uint32_t root, const char *src, const char *dst, uint32_t flags);
int sf_flush(sf_ctx_t *c, uint32_t root, uint64_t handle);

/* VirtualBox status -> errno */
int sf_errno(int vrc);

#endif
