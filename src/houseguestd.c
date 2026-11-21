/*
 * houseguestd - VirtualBox guest services for QNX 8.0
 * SPDX-License-Identifier: MIT
 *
 * Owns the VMMDev (PCI 80EE:CAFE), takes its interrupt as a pulse, and
 * serves the host's shared folders as a resource manager under /host:
 *
 *     /host/<share>/<path>      read / write / create / mkdir / rm / rename
 *
 *     /dev/houseguest              status text (cat /dev/houseguest)
 *
 * It also keeps the QNX clock on the host's time and publishes the VM's
 * IPv4 address, both through the VMMDev: guest properties /Houseguest/Status
 * (ready / stopped), /Houseguest/Version, /Houseguest/IP and /Houseguest/Stats.
 *
 * usage: houseguestd [-d] [-v] [-t sec] [-n ms] [-s ms] [-m /host]
 *     -d   stay in the foreground (default: print the ready line, then
 *          become a daemon with stdin/stdout/stderr on /dev/null)
 *     -v   log each request to stderr (implies -d)
 *     -t   seconds between clock and address checks (default 10;
 *          0 = leave the clock alone)
 *     -n   clock differences below this many ms are left alone (default 100)
 *     -s   from this many ms on the clock is set at once (default 2000)
 *     -R   do not run commands for the host (houseguest run falls back to ssh)
 *     -S   no supervisor (a killed daemon is not started again)
 *     -m   mount point (default /host)
 *
 * Clock: a difference of -s ms or more (-n ms at start) is set at once;
 * from -n ms on it is slewed with ClockAdjust() at 10 % of the tick.
 * SIGHUP publishes counters in /Houseguest/Stats (and on stderr); SIGTERM or
 * SIGINT detach /host and set /Houseguest/Status to stopped.
 */
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <dirent.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <devctl.h>
#include <sys/dcmd_blk.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/utsname.h>
#include <sys/neutrino.h>
#include <sys/procmgr.h>
#include <sys/wait.h>
#include <spawn.h>
#include <poll.h>

struct hg_ocb;
#define THREAD_POOL_PARAM_T dispatch_context_t
#define RESMGR_OCB_T  struct hg_ocb
#define IOFUNC_OCB_T  struct hg_ocb
#include <sys/iofunc.h>
#include <sys/dispatch.h>

#include "vmmdev.h"
#include "guestprop.h"
#include "shfl.h"

#define HG_VERSION   "0.1.0"
#define MAX_CTX      16
#define MAX_SHARES   64

/* ------------------------------------------------------------------ */

enum { K_TOP, K_DIR, K_FILE };

typedef struct {
    char    *name;
    ino_t    ino;
    mode_t   mode;
} hg_dent_t;

/* one per open path; shared by the OCBs made from it (dup, mmap) and
 * freed when the last of them closes */
typedef struct hg_attr {
    iofunc_attr_t a;          /* must be first */
    int           kind;
    uint32_t      root;
    char         *hpath;      /* path inside the share ("/a/b") */
    int           ro;         /* share is read-only */
} hg_attr_t;

typedef struct hg_ocb {
    iofunc_ocb_t  o;          /* must be first */
    uint64_t      handle;     /* host handle, SF_HANDLE_NIL if none */
    int           append;
    hg_dent_t    *dents;      /* directory snapshot (taken on the read at offset 0) */
    unsigned      ndents;
    int           dents_ok;
    int           lazy;       /* no lasting host handle: open per read (mmap OCBs) */
} hg_ocb_t;

#define GA(ocb) ((hg_attr_t *)(ocb)->o.attr)

static hg_ocb_t *hg_ocb_calloc(resmgr_context_t *ctp, iofunc_attr_t *attr);
static void hg_ocb_free(hg_ocb_t *o);
static iofunc_funcs_t hg_ocb_funcs = { 2, hg_ocb_calloc, hg_ocb_free, NULL, NULL, NULL };
static iofunc_mount_t hg_mount = { .funcs = &hg_ocb_funcs, .blocksize = 65536 };

static hg_dev_t       dev;
static uint32_t       sf_client;
static volatile unsigned unblocked_ops;   /* reads/writes cut short by a signal */
static const char    *mountpoint = "/host";
static int            verbose;
static unsigned       sync_sec = 10;        /* -t */
static unsigned       slew_min_ms = 100;    /* -n: smaller differences are left alone */
static unsigned       step_ms = 2000;       /* -s: from here on the clock is set, not slewed */
static volatile int   clock_diff_ms;        /* host - guest at the last check */
static volatile unsigned clock_steps, clock_slews;
static char           cur_ip[64];
static int            ip_checked;
static const char    *cur_status = "starting";
static int            no_supervisor;        /* -S */
static int            run_disabled;         /* -R */
static unsigned       runs_done;            /* commands run for the host */
static volatile unsigned share_changes;     /* answers to "wait for mapping changes" */
static int            ready_fd = -1;        /* supervised worker: write one byte when ready */
static unsigned       restarts;             /* times the supervisor started a new worker (worker's copy: 0..) */
static unsigned       old_clients;          /* HGCM clients of a killed run that we disconnected */
static iofunc_attr_t  top_attr;
static resmgr_connect_funcs_t cfuncs;
static resmgr_io_funcs_t      ifuncs;

static struct { char name[256]; uint32_t root; int ro; } shares[MAX_SHARES];
static unsigned nshares;
static pthread_mutex_t share_lock = PTHREAD_MUTEX_INITIALIZER;

static void logv(const char *fmt, ...)
{
    va_list ap;
    if (!verbose)
        return;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
}

/* ------------------------------------------------------------------ */
/* per-request scratch (physically contiguous, one per active thread)  */

static sf_ctx_t       *ctx_free[MAX_CTX];
static unsigned        ctx_nfree, ctx_total;
static pthread_mutex_t ctx_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  ctx_cond = PTHREAD_COND_INITIALIZER;

static sf_ctx_t *ctx_get(void)
{
    sf_ctx_t *c = NULL;

    pthread_mutex_lock(&ctx_lock);
    for (;;) {
        if (ctx_nfree > 0) {
            c = ctx_free[--ctx_nfree];
            break;
        }
        if (ctx_total < MAX_CTX) {
            ctx_total++;
            pthread_mutex_unlock(&ctx_lock);
            c = malloc(sizeof(*c));
            if (c && sf_ctx_init(c, &dev, sf_client) != 0) {
                free(c);
                c = NULL;
            }
            if (c == NULL) {
                pthread_mutex_lock(&ctx_lock);
                ctx_total--;
                pthread_mutex_unlock(&ctx_lock);
            }
            return c;
        }
        pthread_cond_wait(&ctx_cond, &ctx_lock);
    }
    pthread_mutex_unlock(&ctx_lock);
    return c;
}

static void ctx_put(sf_ctx_t *c)
{
    pthread_mutex_lock(&ctx_lock);
    ctx_free[ctx_nfree++] = c;
    pthread_cond_signal(&ctx_cond);
    pthread_mutex_unlock(&ctx_lock);
}

/* ------------------------------------------------------------------ */
/* helpers                                                             */

/* "share/a/./b/../c" -> share="share", rest="/a/c"; returns -1 if bad */
static int split_path(const char *in, char *share, size_t slen, char *rest, size_t rlen)
{
    char tmp[PATH_MAX];
    char *comp[PATH_MAX / 2];
    unsigned n = 0, i;
    char *s, *save = NULL;
    size_t used;

    if (strlen(in) >= sizeof(tmp))
        return -1;
    strcpy(tmp, in);
    for (s = strtok_r(tmp, "/", &save); s; s = strtok_r(NULL, "/", &save)) {
        if (strcmp(s, ".") == 0)
            continue;
        if (strcmp(s, "..") == 0) {
            if (n > 1)
                n--;
            continue;
        }
        comp[n++] = s;
    }
    share[0] = '\0';
    strcpy(rest, "/");
    if (n == 0)
        return 0;
    if (strlen(comp[0]) >= slen)
        return -1;
    strcpy(share, comp[0]);
    used = 0;
    rest[0] = '\0';
    for (i = 1; i < n; i++) {
        size_t l = strlen(comp[i]);
        if (used + l + 2 > rlen)
            return -1;
        rest[used++] = '/';
        memcpy(rest + used, comp[i], l);
        used += l;
    }
    if (used == 0)
        rest[used++] = '/';
    rest[used] = '\0';
    return 0;
}

/* Is the share writable? The host checks writability whenever a create
 * could make something new; opening the (always existing) root directory
 * with "create if new" asks that question without changing anything. */
static int probe_readonly(sf_ctx_t *c, uint32_t root)
{
    sf_createparms_t cp;
    int rc;

    memset(&cp, 0, sizeof(cp));
    rc = sf_create(c, root, "/", SF_CF_DIRECTORY | SF_CF_ACT_OPEN_IF_EXISTS |
                   SF_CF_ACT_CREATE_IF_NEW | SF_CF_ACCESS_READ, &cp);
    if (rc >= 0 && cp.handle != SF_HANDLE_NIL)
        sf_close(c, root, cp.handle);
    return rc == -113;             /* VERR_WRITE_PROTECT */
}

static int share_root2(sf_ctx_t *c, const char *name, uint32_t *root, int *ro)
{
    unsigned i;
    int rc, r = 0;

    pthread_mutex_lock(&share_lock);
    for (i = 0; i < nshares; i++) {
        if (strcasecmp(shares[i].name, name) == 0) {
            *root = shares[i].root;
            if (ro)
                *ro = shares[i].ro;
            pthread_mutex_unlock(&share_lock);
            return 0;
        }
    }
    rc = sf_map_folder(c, name, root);
    if (rc >= 0) {
        r = probe_readonly(c, *root);
        if (nshares < MAX_SHARES) {
            snprintf(shares[nshares].name, sizeof(shares[nshares].name), "%s", name);
            shares[nshares].root = *root;
            shares[nshares].ro = r;
            nshares++;
        }
        if (ro)
            *ro = r;
    }
    pthread_mutex_unlock(&share_lock);
    logv("map %s -> %s root=%u%s\n", name, hg_rc_str(rc), *root, r ? " (read-only)" : "");
    return rc < 0 ? sf_errno(rc) : 0;
}

static int share_root(sf_ctx_t *c, const char *name, uint32_t *root)
{
    return share_root2(c, name, root, NULL);
}

/* A share removed on the host stays behind as a dead root while we keep it
 * mapped (the host answers VERR_NOT_FOUND). Unmap it and map the name again:
 * that finds the share if it was added back (it gets a new root). */
static int share_remap(sf_ctx_t *c, const char *name, uint32_t *root, int *ro)
{
    unsigned i;

    pthread_mutex_lock(&share_lock);
    for (i = 0; i < nshares; i++) {
        if (shares[i].root == *root) {
            shares[i] = shares[--nshares];
            sf_unmap_folder(c, *root);
            break;
        }
    }
    pthread_mutex_unlock(&share_lock);
    logv("share %s: root %u is gone, mapping again\n", name, *root);
    return share_root2(c, name, root, ro);
}

static ino_t path_ino(uint32_t root, const char *p)
{
    uint64_t h = 1469598103934665603ull ^ root;
    for (; *p; p++)
        h = (h ^ (unsigned char)*p) * 1099511628211ull;
    return (ino_t)(h & 0x7fffffffffffffffull) | 1;
}

static mode_t host_mode(uint32_t m)
{
    mode_t perm = m & 07777;
    switch (m & SF_TYPE_MASK) {
    case SF_TYPE_DIRECTORY: return S_IFDIR | (perm ? perm : 0777);
    case SF_TYPE_SYMLINK:   return S_IFLNK | 0777;
    default:                return S_IFREG | (perm ? perm : 0666);
    }
}

static void fill_attr(iofunc_attr_t *a, uint32_t root, const char *hp, const sf_objinfo_t *in)
{
    a->mode = host_mode(in->mode);
    a->nbytes = S_ISDIR(a->mode) ? 0 : in->size;
    a->mtime = (time_t)(in->mtime_ns / 1000000000ll);
    a->atime = (time_t)(in->atime_ns / 1000000000ll);
    a->ctime = (time_t)((in->ctime_ns ? in->ctime_ns : in->mtime_ns) / 1000000000ll);
    a->uid = 0;
    a->gid = 0;
    a->nlink = S_ISDIR(a->mode) ? 2 : 1;
    a->inode = path_ino(root, hp);
}

/* refresh size/times from the host for an open file */
static int refresh(sf_ctx_t *c, hg_ocb_t *o)
{
    sf_objinfo_t info;
    uint32_t len = sizeof(info);
    int rc;

    if (o->handle == SF_HANDLE_NIL || GA(o)->kind != K_FILE)
        return 0;
    memset(&info, 0, sizeof(info));
    rc = sf_info(c, GA(o)->root, o->handle, SF_INFO_GET | SF_INFO_FILE, &info, &len);
    if (rc < 0)
        return sf_errno(rc);
    fill_attr(&GA(o)->a, GA(o)->root, GA(o)->hpath, &info);
    if (GA(o)->ro)
        GA(o)->a.mode &= ~(mode_t)0222;
    return 0;
}

static int unblock_requested(resmgr_context_t *ctp)
{
    struct _msg_info info;
    if (MsgInfo(ctp->rcvid, &info) == -1)
        return 1;
    return (info.flags & _NTO_MI_UNBLOCK_REQ) != 0;
}

static void free_dents(hg_ocb_t *o)
{
    unsigned i;
    for (i = 0; i < o->ndents; i++)
        free(o->dents[i].name);
    free(o->dents);
    o->dents = NULL;
    o->ndents = 0;
    o->dents_ok = 0;
}

static int add_dent(hg_ocb_t *o, unsigned *cap, const char *name, size_t nl, ino_t ino, mode_t mode)
{
    if (o->ndents == *cap) {
        unsigned nc = *cap ? *cap * 2 : 64;
        hg_dent_t *d = realloc(o->dents, nc * sizeof(*d));
        if (d == NULL)
            return ENOMEM;
        o->dents = d;
        *cap = nc;
    }
    o->dents[o->ndents].name = strndup(name, nl);
    if (o->dents[o->ndents].name == NULL)
        return ENOMEM;
    o->dents[o->ndents].ino = ino;
    o->dents[o->ndents].mode = mode;
    o->ndents++;
    return 0;
}

/* take a snapshot of the whole directory (the host keeps the enumeration state per handle) */
static int load_dents(sf_ctx_t *c, hg_ocb_t *o)
{
    unsigned cap = 0;
    uint64_t h;
    int rc, err;

    free_dents(o);
    if (GA(o)->kind == K_TOP) {
        sf_mapping_t m[MAX_SHARES];
        uint32_t n = MAX_SHARES, i;
        if ((err = add_dent(o, &cap, ".", 1, GA(o)->a.inode, S_IFDIR)) ||
            (err = add_dent(o, &cap, "..", 2, 1, S_IFDIR)))
            return err;
        rc = sf_query_mappings(c, m, &n);
        if (rc < 0)
            return sf_errno(rc);
        for (i = 0; i < n; i++) {
            char name[256];
            unsigned k, dup = 0;
            if (sf_query_map_name(c, m[i].root, name, sizeof(name)) < 0)
                continue;
            /* a share removed and added back is listed twice until the dead root is unmapped */
            for (k = 2; k < o->ndents && !dup; k++)
                dup = strcasecmp(o->dents[k].name, name) == 0;
            if (!dup && (err = add_dent(o, &cap, name, strlen(name), path_ino(m[i].root, "/"), S_IFDIR)))
                return err;
        }
        o->dents_ok = 1;
        return 0;
    }
    /* The host directory is open only while it is listed: Windows cannot
     * remove a directory someone holds open (rm -r keeps it open while it
     * removes it). A new handle also gives a fresh enumeration (rewinddir). */
    {
        sf_createparms_t cp;
        memset(&cp, 0, sizeof(cp));
        rc = sf_create(c, GA(o)->root, GA(o)->hpath, SF_CF_DIRECTORY | SF_CF_ACT_OPEN_IF_EXISTS |
                       SF_CF_ACT_FAIL_IF_NEW | SF_CF_ACCESS_READ, &cp);
        if (rc < 0 || cp.handle == SF_HANDLE_NIL)
            return rc < 0 ? sf_errno(rc) : ENOENT;
        h = cp.handle;
    }
    err = 0;
    for (;;) {
        uint32_t len = 128 * 1024, resume = 0, count = 0, k;
        uint8_t *p;
        rc = sf_list(c, GA(o)->root, h, &len, &resume, &count);
        if (rc == -201)           /* VERR_NO_MORE_FILES */
            break;
        if (rc < 0) {
            err = sf_errno(rc);
            break;
        }
        p = sf_data(c);
        for (k = 0; k < count; k++) {
            sf_dirinfo_t *d = (sf_dirinfo_t *)p;
            char full[PATH_MAX];
            snprintf(full, sizeof(full), "%s/%.*s", strcmp(GA(o)->hpath, "/") ? GA(o)->hpath : "",
                     d->name.length, d->name.utf8);
            err = add_dent(o, &cap, d->name.utf8, d->name.length,
                           path_ino(GA(o)->root, full), host_mode(d->info.mode));
            if (err)
                break;
            p += SF_DIRINFO_NAME_OFF + d->name.size;
        }
        if (err || count == 0)
            break;
    }
    sf_close(c, GA(o)->root, h);
    if (err)
        return err;
    o->dents_ok = 1;
    return 0;
}

/* ------------------------------------------------------------------ */
/* connect handlers                                                    */

static int lookup1(sf_ctx_t *c, uint32_t root, const char *hp, sf_createparms_t *cp)
{
    int rc;
    memset(cp, 0, sizeof(*cp));
    rc = sf_create(c, root, hp, SF_CF_LOOKUP | SF_CF_ACT_OPEN_IF_EXISTS | SF_CF_ACT_FAIL_IF_NEW, cp);
    if (rc < 0) {
        logv("lookup root=%u %s -> %s\n", root, hp, hg_rc_str(rc));
        return rc == -78 ? ESTALE : sf_errno(rc);   /* VERR_NOT_FOUND: the root is gone */
    }
    return cp->result == SF_FILE_EXISTS ? 0 : ENOENT;
}

/* 0 = exists. ENOENT, or ENOTDIR when a parent component is a file
 * (Windows reports both as "path not found"). cp->result is kept. */
static int lookup(sf_ctx_t *c, uint32_t root, const char *hp, sf_createparms_t *cp)
{
    char parent[PATH_MAX];
    sf_createparms_t pp;
    char *s;
    int err = lookup1(c, root, hp, cp);

    if (err != ENOENT || cp->result != SF_PATH_NOT_FOUND)
        return err;
    snprintf(parent, sizeof(parent), "%s", hp);
    while ((s = strrchr(parent, '/')) != NULL && s != parent) {
        *s = '\0';
        if (lookup1(c, root, parent, &pp) == 0)
            return ((pp.info.mode & SF_TYPE_MASK) == SF_TYPE_DIRECTORY) ? ENOENT : ENOTDIR;
    }
    return ENOENT;
}

static int do_open(resmgr_context_t *ctp, io_open_t *msg, sf_ctx_t *c)
{
    char share[256], rest[PATH_MAX];
    unsigned ioflag = msg->connect.ioflag;
    /* exec (the program loader) reads the file: treat it as read access */
    unsigned acc = (ioflag & (_IO_FLAG_RD | _IO_FLAG_WR)) | ((ioflag & _IO_FLAG_EX) ? _IO_FLAG_RD : 0);
    sf_createparms_t cp;
    hg_ocb_t *o;
    hg_attr_t *at;
    uint32_t root = 0;
    int err, rc, ro = 0;

    if (split_path(msg->connect.path, share, sizeof(share), rest, sizeof(rest)) != 0)
        return ENAMETOOLONG;

    o = calloc(1, sizeof(*o));
    at = calloc(1, sizeof(*at));
    if (o == NULL || at == NULL) {
        free(o);
        free(at);
        return ENOMEM;
    }
    o->handle = SF_HANDLE_NIL;
    o->o.attr = &at->a;            /* GA(o) is valid from here on */

    if (share[0] == '\0') {
        /* the mount point itself: a directory of shares */
        if (acc & _IO_FLAG_WR) {
            err = EISDIR;
            goto fail;
        }
        iofunc_attr_init(&GA(o)->a, S_IFDIR | 0555, &top_attr, NULL);
        GA(o)->a.mount = &hg_mount;
        GA(o)->a.inode = 1;
        GA(o)->a.nlink = 2;
        GA(o)->a.mtime = GA(o)->a.atime = GA(o)->a.ctime = top_attr.mtime;
        GA(o)->kind = K_TOP;
        GA(o)->hpath = strdup("/");
        goto bind;
    }

    if ((err = share_root2(c, share, &root, &ro)) != 0)
        goto fail;
    GA(o)->root = root;
    GA(o)->ro = ro;
    GA(o)->hpath = strdup(rest);
    iofunc_attr_init(&GA(o)->a, S_IFREG | 0666, &top_attr, NULL);
    GA(o)->a.mount = &hg_mount;

    err = lookup(c, root, rest, &cp);
    if (err == ESTALE) {
        if ((err = share_remap(c, share, &root, &ro)) != 0)
            goto fail;
        GA(o)->root = root;
        GA(o)->ro = ro;
        if ((err = lookup(c, root, rest, &cp)) == ESTALE)
            err = ENOENT;
    }
    if (ro && ((acc & _IO_FLAG_WR) || (err == ENOENT && (ioflag & O_CREAT)))) {
        err = (err == 0 || err == ENOENT) ? EROFS : err;
        goto fail;
    }
    if (err == ENOENT && cp.result != SF_PATH_NOT_FOUND && (ioflag & O_CREAT)) {
        /* create a new file. Without O_EXCL another process may create it
         * between our lookup and this call: then open (or truncate) it. */
        uint32_t fl = SF_CF_ACT_CREATE_IF_NEW | SF_CF_ACCESS_ATTR_READWRITE;
        fl |= (ioflag & O_EXCL) ? SF_CF_ACT_FAIL_IF_EXISTS
            : ((ioflag & O_TRUNC) && (acc & _IO_FLAG_WR)) ? SF_CF_ACT_OVERWRITE_IF_EXISTS
            : SF_CF_ACT_OPEN_IF_EXISTS;
        fl |= (acc & _IO_FLAG_WR) ? ((acc & _IO_FLAG_RD) ? SF_CF_ACCESS_READWRITE : SF_CF_ACCESS_WRITE)
                                  : SF_CF_ACCESS_READ;
        if (ioflag & O_APPEND)
            fl |= SF_CF_ACCESS_APPEND;
        memset(&cp, 0, sizeof(cp));
        cp.info.mode = SF_TYPE_FILE | (msg->connect.mode & 0777);
        rc = sf_create(c, root, rest, fl, &cp);
        logv("create %s -> %s result=%u\n", rest, hg_rc_str(rc), cp.result);
        if (rc < 0) {
            err = sf_errno(rc);
            goto fail;
        }
        if (cp.handle == SF_HANDLE_NIL) {
            err = (cp.result == SF_FILE_EXISTS) ? EEXIST : ENOENT;
            goto fail;
        }
        o->handle = cp.handle;
        GA(o)->kind = K_FILE;
        fill_attr(&GA(o)->a, root, rest, &cp.info);
        goto bind;
    }
    if (err)
        goto fail;
    if ((ioflag & O_CREAT) && (ioflag & O_EXCL)) {
        err = EEXIST;
        goto fail;
    }
    fill_attr(&GA(o)->a, root, rest, &cp.info);

    if (S_ISDIR(GA(o)->a.mode)) {
        /* no lasting host handle: the listing opens and closes one (load_dents) */
        GA(o)->kind = K_DIR;
        if (acc & _IO_FLAG_WR) {
            err = EISDIR;
            goto fail;
        }
    } else {
        GA(o)->kind = K_FILE;
        if (acc) {
            uint32_t fl = SF_CF_ACT_FAIL_IF_NEW | SF_CF_ACCESS_ATTR_READWRITE;
            fl |= ((ioflag & O_TRUNC) && (acc & _IO_FLAG_WR)) ? SF_CF_ACT_OVERWRITE_IF_EXISTS
                                                              : SF_CF_ACT_OPEN_IF_EXISTS;
            fl |= (acc & _IO_FLAG_WR) ? ((acc & _IO_FLAG_RD) ? SF_CF_ACCESS_READWRITE : SF_CF_ACCESS_WRITE)
                                      : SF_CF_ACCESS_READ;
            if (ioflag & O_APPEND)
                fl |= SF_CF_ACCESS_APPEND;
            if (!(acc & _IO_FLAG_WR))
                fl = (fl & ~SF_CF_ACCESS_ATTR_READWRITE) | SF_CF_ACCESS_ATTR_READ;
            memset(&cp, 0, sizeof(cp));
            rc = sf_create(c, root, rest, fl, &cp);
            logv("open %s fl=0x%x -> %s result=%u\n", rest, fl, hg_rc_str(rc), cp.result);
            if (rc < 0 || cp.handle == SF_HANDLE_NIL) {
                err = rc < 0 ? sf_errno(rc) : ENOENT;
                goto fail;
            }
            o->handle = cp.handle;
            fill_attr(&GA(o)->a, root, rest, &cp.info);
        }
    }

bind:
    if (GA(o)->ro)
        GA(o)->a.mode &= ~(mode_t)0222;
    o->append = (ioflag & O_APPEND) != 0;
    err = iofunc_ocb_attach(ctp, msg, (iofunc_ocb_t *)o, &GA(o)->a, &ifuncs);
    if (err == EOK) {
        /* the loader reads and maps a program opened for exec */
        if ((ioflag & _IO_FLAG_EX) && o->handle != SF_HANDLE_NIL)
            o->o.ioflag |= _IO_FLAG_RD;
        return EOK;
    }
fail:
    if (o->handle != SF_HANDLE_NIL)
        sf_close(c, GA(o)->root, o->handle);
    free(at->hpath);
    free(at);
    free(o);
    return err;
}

static int hg_open(resmgr_context_t *ctp, io_open_t *msg, RESMGR_HANDLE_T *handle, void *extra)
{
    sf_ctx_t *c = ctx_get();
    int err;

    if (c == NULL)
        return ENOMEM;
    err = do_open(ctp, msg, c);
    ctx_put(c);
    logv("open '%s' ioflag=0x%x -> %d\n", msg->connect.path, msg->connect.ioflag, err);
    return err;
}

/* resolve a connect path to (root, host path); top-level share names cannot be changed.
 * share gets the share name (256 bytes) for re_lookup(). */
static int resolve(sf_ctx_t *c, const char *path, char *share, uint32_t *root, char *rest, size_t rlen)
{
    int err;

    if (split_path(path, share, 256, rest, rlen) != 0)
        return ENAMETOOLONG;
    if (share[0] == '\0' || strcmp(rest, "/") == 0)
        return EPERM;
    if ((err = share_root(c, share, root)) != 0)
        return err;
    return 0;
}

/* lookup; if the share's root is gone, map the share again and look up once more */
static int lookup_share(sf_ctx_t *c, const char *share, uint32_t *root, const char *hp, sf_createparms_t *cp)
{
    int err = lookup(c, *root, hp, cp);

    if (err != ESTALE)
        return err;
    if ((err = share_remap(c, share, root, NULL)) != 0)
        return err;
    err = lookup(c, *root, hp, cp);
    return err == ESTALE ? ENOENT : err;
}

static int hg_mknod(resmgr_context_t *ctp, io_mknod_t *msg, RESMGR_HANDLE_T *handle, void *reserved)
{
    sf_ctx_t *c;
    char share[256], rest[PATH_MAX];
    uint32_t root;
    sf_createparms_t cp;
    int err, rc, tries = 0;

    if (!S_ISDIR(msg->connect.mode))
        return ENOTSUP;
    if ((c = ctx_get()) == NULL)
        return ENOMEM;
    err = resolve(c, msg->connect.path, share, &root, rest, sizeof(rest));
    if (err == EPERM)
        err = EEXIST;
    if (err == 0) {
again:
        memset(&cp, 0, sizeof(cp));
        cp.info.mode = SF_TYPE_DIRECTORY | (msg->connect.mode & 0777);
        rc = sf_create(c, root, rest, SF_CF_DIRECTORY | SF_CF_ACT_CREATE_IF_NEW |
                       SF_CF_ACT_FAIL_IF_EXISTS | SF_CF_ACCESS_READ, &cp);
        if (rc == -78 && tries++ == 0 && share_remap(c, share, &root, NULL) == 0)
            goto again;            /* the share's root was gone */
        if (rc < 0)
            err = sf_errno(rc);
        else if (cp.handle == SF_HANDLE_NIL)
            err = (cp.result == SF_FILE_EXISTS) ? EEXIST : ENOENT;
        else
            sf_close(c, root, cp.handle);
    }
    ctx_put(c);
    logv("mkdir '%s' -> %d\n", msg->connect.path, err);
    return err;
}

static int hg_unlink(resmgr_context_t *ctp, io_unlink_t *msg, RESMGR_HANDLE_T *handle, void *reserved)
{
    sf_ctx_t *c;
    char share[256], rest[PATH_MAX];
    uint32_t root;
    sf_createparms_t cp;
    int err, rc;

    if ((c = ctx_get()) == NULL)
        return ENOMEM;
    err = resolve(c, msg->connect.path, share, &root, rest, sizeof(rest));
    if (err == 0)
        err = lookup_share(c, share, &root, rest, &cp);
    if (err == 0) {
        int isdir = (cp.info.mode & SF_TYPE_MASK) == SF_TYPE_DIRECTORY;
        if (isdir && !S_ISDIR(msg->connect.mode))
            err = EPERM;           /* unlink() on a directory */
        else if (!isdir && S_ISDIR(msg->connect.mode))
            err = ENOTDIR;         /* rmdir() on a file */
        else {
            rc = sf_remove(c, root, rest, isdir ? SF_REMOVE_DIR : SF_REMOVE_FILE);
            if (rc < 0)
                err = sf_errno(rc);
        }
    }
    ctx_put(c);
    logv("unlink '%s' mode=0%o -> %d\n", msg->connect.path, msg->connect.mode, err);
    return err;
}

static int hg_rename(resmgr_context_t *ctp, io_rename_t *msg, RESMGR_HANDLE_T *handle,
                     io_rename_extra_t *extra)
{
    sf_ctx_t *c;
    char sshare[256], dshare[256], src[PATH_MAX], dst[PATH_MAX];
    const char *sp = extra->path;
    size_t ml = strlen(mountpoint);
    uint32_t sroot, droot;
    sf_createparms_t cp;
    int err, rc;

    /* the source arrives as an absolute path; strip our mount point */
    if (strncmp(sp, mountpoint, ml) == 0 && (sp[ml] == '/' || sp[ml] == '\0'))
        sp += ml;
    while (*sp == '/')
        sp++;
    if ((c = ctx_get()) == NULL)
        return ENOMEM;
    err = resolve(c, sp, sshare, &sroot, src, sizeof(src));
    if (err == 0)
        err = lookup_share(c, sshare, &sroot, src, &cp);
    if (err == 0)
        err = resolve(c, msg->connect.path, dshare, &droot, dst, sizeof(dst));
    if (err == 0 && sroot != droot)
        err = EXDEV;
    if (err == 0) {
        int isdir = (cp.info.mode & SF_TYPE_MASK) == SF_TYPE_DIRECTORY;
        rc = sf_rename(c, sroot, src, dst, (isdir ? SF_RENAME_DIR : SF_RENAME_FILE) | SF_RENAME_REPLACE);
        if (rc < 0)
            err = sf_errno(rc);
    }
    ctx_put(c);
    logv("rename '%s' -> '%s' -> %d\n", extra->path, msg->connect.path, err);
    return err;
}

/* ------------------------------------------------------------------ */
/* I/O handlers                                                        */

static int read_dir(resmgr_context_t *ctp, io_read_t *msg, hg_ocb_t *o, sf_ctx_t *c, size_t nbytes)
{
    uint8_t *buf = sf_data(c);
    size_t cap = nbytes < SF_CTX_DATALEN ? nbytes : SF_CTX_DATALEN, used = 0;
    off_t idx = o->o.offset;
    int err;

    if (idx == 0 || !o->dents_ok) {
        if ((err = load_dents(c, o)) != 0)
            return err;
    }
    while ((size_t)idx < o->ndents) {
        hg_dent_t *e = &o->dents[idx];
        size_t nl = strlen(e->name);
        size_t rec = (offsetof(struct dirent, d_name) + nl + 1 + 7) & ~(size_t)7;
        struct dirent *d = (struct dirent *)(buf + used);
        if (used + rec > cap)
            break;
        memset(d, 0, rec);
        d->d_ino = e->ino;
        d->d_offset = idx;
        d->d_reclen = (int16_t)rec;
        d->d_namelen = (int16_t)nl;
        memcpy(d->d_name, e->name, nl + 1);
        used += rec;
        idx++;
    }
    logv("readdir %s from %lld: %u entries, %zu bytes\n", GA(o)->hpath, (long long)o->o.offset,
         (unsigned)(idx - o->o.offset), used);
    if (used == 0 && (size_t)idx < o->ndents)
        return EMSGSIZE;          /* buffer too small for one entry */
    /* copy now: the reply is sent after we return, and by then another
     * thread may already be using this scratch buffer */
    if (used > 0 && resmgr_msgwrite(ctp, buf, used, 0) == -1)
        return errno;
    o->o.offset = idx;
    _IO_SET_READ_NBYTES(ctp, used);
    return _RESMGR_NPARTS(0);
}

static int hg_read(resmgr_context_t *ctp, io_read_t *msg, RESMGR_OCB_T *o)
{
    sf_ctx_t *c;
    size_t nbytes = (size_t)_IO_READ_GET_NBYTES(msg), done = 0;   /* read64 carries the high bits */
    uint32_t xtype = msg->i.xtype & _IO_XTYPE_MASK;
    uint64_t h;
    off64_t off;
    int err, nonblock = 0;

    logv("read %s kind=%d n=%zu xtype=0x%x off=%lld\n", GA(o)->hpath, GA(o)->kind, nbytes,
         msg->i.xtype, (long long)o->o.offset);
    if ((err = iofunc_read_verify(ctp, msg, (iofunc_ocb_t *)o, &nonblock)) != EOK)
        return err;
    if (xtype == _IO_XTYPE_READDIR) {     /* QNX 8 readdir() */
        if (GA(o)->kind == K_FILE)
            return ENOTDIR;
        xtype = _IO_XTYPE_NONE;
    }
    if (xtype == _IO_XTYPE_OFFSET)
        off = ((struct _xtype_offset *)(&msg->i + 1))->offset;
    else if (xtype == _IO_XTYPE_NONE)
        off = o->o.offset;
    else
        return ENOSYS;
    if ((c = ctx_get()) == NULL)
        return ENOMEM;

    if (GA(o)->kind != K_FILE) {
        err = read_dir(ctp, msg, o, c, nbytes);
        ctx_put(c);
        return err;
    }

    h = o->handle;
    if (h == SF_HANDLE_NIL && o->lazy) {
        sf_createparms_t cp;
        int rc;
        memset(&cp, 0, sizeof(cp));
        rc = sf_create(c, GA(o)->root, GA(o)->hpath, SF_CF_ACT_OPEN_IF_EXISTS | SF_CF_ACT_FAIL_IF_NEW |
                       SF_CF_ACCESS_READ | SF_CF_ACCESS_ATTR_READ, &cp);
        if (rc < 0 || cp.handle == SF_HANDLE_NIL) {
            ctx_put(c);
            return rc < 0 ? sf_errno(rc) : ENOENT;
        }
        h = cp.handle;
    }
    err = EOK;
    while (done < nbytes) {
        uint32_t want = (uint32_t)((nbytes - done) < SF_CTX_DATALEN ? (nbytes - done) : SF_CTX_DATALEN);
        uint32_t got = want;
        int rc = sf_read(c, GA(o)->root, h, (uint64_t)off + done, &got);
        if (rc < 0) {
            if (done == 0)
                err = sf_errno(rc);
            break;
        }
        if (got == 0)
            break;
        if (resmgr_msgwrite(ctp, sf_data(c), got, done) == -1) {
            err = errno;
            break;
        }
        done += got;
        if (got < want)
            break;                 /* end of file */
        if (done < nbytes && unblock_requested(ctp)) {
            unblocked_ops++;
            break;                 /* Ctrl+C: return what we have */
        }
    }
    if (h != o->handle)
        sf_close(c, GA(o)->root, h);
    ctx_put(c);
    if (err != EOK)
        return err;
    if (xtype == _IO_XTYPE_NONE)
        o->o.offset = off + (off64_t)done;
    if (done > 0)
        GA(o)->a.flags |= IOFUNC_ATTR_ATIME;
    _IO_SET_READ_NBYTES(ctp, done);
    return _RESMGR_NPARTS(0);
}

static int hg_write(resmgr_context_t *ctp, io_write_t *msg, RESMGR_OCB_T *o)
{
    sf_ctx_t *c;
    size_t nbytes = (size_t)_IO_WRITE_GET_NBYTES(msg), done = 0, hdr = sizeof(msg->i);
    uint32_t xtype = msg->i.xtype & _IO_XTYPE_MASK;
    off64_t off;
    int err, nonblock = 0;

    if ((err = iofunc_write_verify(ctp, msg, (iofunc_ocb_t *)o, &nonblock)) != EOK)
        return err;
    if (GA(o)->kind != K_FILE)
        return EISDIR;
    if (xtype == _IO_XTYPE_OFFSET) {
        off = ((struct _xtype_offset *)(&msg->i + 1))->offset;
        hdr += sizeof(struct _xtype_offset);
    } else if (xtype == _IO_XTYPE_NONE) {
        off = o->o.offset;
    } else
        return ENOSYS;
    if ((c = ctx_get()) == NULL)
        return ENOMEM;
    if (o->append && xtype == _IO_XTYPE_NONE) {
        if ((err = refresh(c, o)) != 0) {
            ctx_put(c);
            return err;
        }
        off = GA(o)->a.nbytes;
    }

    while (done < nbytes) {
        uint32_t want = (uint32_t)((nbytes - done) < SF_CTX_DATALEN ? (nbytes - done) : SF_CTX_DATALEN);
        uint32_t put = want;
        int rc;
        if (resmgr_msgget(ctp, sf_data(c), want, hdr + done) != (ssize_t)want) {
            if (done == 0) {
                ctx_put(c);
                return EFAULT;
            }
            break;                 /* report the bytes already written */
        }
        rc = sf_write(c, GA(o)->root, o->handle, (uint64_t)off + done, &put);
        if (rc < 0) {
            if (done == 0) {
                ctx_put(c);
                return sf_errno(rc);
            }
            break;
        }
        done += put;
        if (put < want)
            break;
        if (done < nbytes && unblock_requested(ctp)) {
            unblocked_ops++;
            break;
        }
    }
    ctx_put(c);
    if (xtype == _IO_XTYPE_NONE)
        o->o.offset = off + (off64_t)done;
    if ((off64_t)(off + done) > GA(o)->a.nbytes)
        GA(o)->a.nbytes = off + (off64_t)done;
    if (done > 0)
        GA(o)->a.flags |= IOFUNC_ATTR_MTIME | IOFUNC_ATTR_CTIME | IOFUNC_ATTR_DIRTY_TIME;
    _IO_SET_WRITE_NBYTES(ctp, done);
    return EOK;
}

static int hg_stat(resmgr_context_t *ctp, io_stat_t *msg, RESMGR_OCB_T *o)
{
    if (GA(o)->kind == K_FILE && o->handle != SF_HANDLE_NIL) {
        sf_ctx_t *c = ctx_get();
        if (c) {
            refresh(c, o);
            ctx_put(c);
        }
    }
    GA(o)->a.flags &= ~(IOFUNC_ATTR_ATIME | IOFUNC_ATTR_MTIME | IOFUNC_ATTR_CTIME | IOFUNC_ATTR_DIRTY_TIME);
    iofunc_stat(ctp, &GA(o)->a, &msg->o);
    msg->o.st_blksize = 65536;
    return _RESMGR_PTR(ctp, &msg->o, sizeof(msg->o));
}

static int hg_lseek(resmgr_context_t *ctp, io_lseek_t *msg, RESMGR_OCB_T *o)
{
    if (msg->i.whence == SEEK_END && GA(o)->kind == K_FILE) {
        sf_ctx_t *c = ctx_get();
        if (c) {
            refresh(c, o);
            ctx_put(c);
        }
    }
    if (GA(o)->kind != K_FILE && msg->i.whence == SEEK_SET && msg->i.offset == 0)
        o->dents_ok = 0;           /* rewinddir: take a new snapshot */
    return iofunc_lseek_default(ctp, msg, (iofunc_ocb_t *)o);
}

static int hg_space(resmgr_context_t *ctp, io_space_t *msg, RESMGR_OCB_T *o)
{
    sf_ctx_t *c;
    sf_objinfo_t info;
    uint32_t len = sizeof(info);
    int64_t start, size;
    int err, nonblock = 0, rc;

    if ((err = iofunc_space_verify(ctp, msg, (iofunc_ocb_t *)o, &nonblock)) != EOK)
        return err;
    if (GA(o)->kind != K_FILE || o->handle == SF_HANDLE_NIL)
        return EINVAL;
    if ((c = ctx_get()) == NULL)
        return ENOMEM;
    refresh(c, o);
    switch (msg->i.whence) {
    case SEEK_SET: start = (int64_t)msg->i.start; break;
    case SEEK_CUR: start = o->o.offset + (int64_t)msg->i.start; break;
    case SEEK_END: start = GA(o)->a.nbytes + (int64_t)msg->i.start; break;
    default: ctx_put(c); return EINVAL;
    }
    switch (msg->i.subtype & 0xff) {
    case F_FREESP:
        if (msg->i.len != 0 && start + (int64_t)msg->i.len < GA(o)->a.nbytes) {
            ctx_put(c);
            return ENOTSUP;        /* punching holes is not supported */
        }
        size = start;
        break;
    case F_ALLOCSP:
    case F_GROWSP:
        size = start + (int64_t)msg->i.len;
        if (size < GA(o)->a.nbytes)
            size = GA(o)->a.nbytes;
        break;
    default:
        ctx_put(c);
        return EINVAL;
    }
    memset(&info, 0, sizeof(info));
    info.size = size;
    rc = sf_info(c, GA(o)->root, o->handle, SF_INFO_SET | SF_INFO_SIZE, &info, &len);
    ctx_put(c);
    if (rc < 0)
        return sf_errno(rc);
    GA(o)->a.nbytes = size;
    msg->o = (uint64_t)size;
    return _RESMGR_PTR(ctp, &msg->o, sizeof(msg->o));
}

static int hg_utime(resmgr_context_t *ctp, io_utime_t *msg, RESMGR_OCB_T *o)
{
    sf_ctx_t *c;
    sf_objinfo_t info;
    uint32_t len = sizeof(info);
    int64_t a, m;
    uint64_t h;
    int rc;

    if (GA(o)->kind == K_TOP)
        return EOK;
    if (GA(o)->ro)
        return EROFS;
    if (msg->i.type == _IO_UTIME64) {
        struct timespec now;
        clock_gettime(CLOCK_REALTIME, &now);
        a = msg->i64.atime_s * 1000000000ll + msg->i64.atime_ns;
        m = msg->i64.mtime_s * 1000000000ll + msg->i64.mtime_ns;
#ifdef UTIME_NOW
        if (msg->i64.atime_ns == UTIME_NOW) a = now.tv_sec * 1000000000ll + now.tv_nsec;
        if (msg->i64.mtime_ns == UTIME_NOW) m = now.tv_sec * 1000000000ll + now.tv_nsec;
#endif
#ifdef UTIME_OMIT
        if (msg->i64.atime_ns == UTIME_OMIT) a = 0;   /* 0 = leave unchanged */
        if (msg->i64.mtime_ns == UTIME_OMIT) m = 0;
#endif
    } else if (msg->i.cur_flag) {
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        a = m = ts.tv_sec * 1000000000ll + ts.tv_nsec;
    } else {
        a = (int64_t)msg->i.times._actime * 1000000000ll;
        m = (int64_t)msg->i.times._modtime * 1000000000ll;
    }
    if ((c = ctx_get()) == NULL)
        return ENOMEM;
    h = o->handle;
    if (h == SF_HANDLE_NIL || GA(o)->kind == K_DIR) {
        /* utime(path) arrives on an open without access: use a short-lived handle */
        sf_createparms_t cp;
        memset(&cp, 0, sizeof(cp));
        rc = sf_create(c, GA(o)->root, GA(o)->hpath, (GA(o)->kind == K_DIR ? SF_CF_DIRECTORY : 0) |
                       SF_CF_ACT_OPEN_IF_EXISTS | SF_CF_ACT_FAIL_IF_NEW |
                       SF_CF_ACCESS_READ | SF_CF_ACCESS_ATTR_READWRITE, &cp);
        if (rc < 0 || cp.handle == SF_HANDLE_NIL) {
            ctx_put(c);
            return rc < 0 ? sf_errno(rc) : ENOENT;
        }
        h = cp.handle;
    }
    memset(&info, 0, sizeof(info));
    info.atime_ns = a;
    info.mtime_ns = m;
    rc = sf_info(c, GA(o)->root, h, SF_INFO_SET | SF_INFO_FILE, &info, &len);
    if (rc >= 0) {
        GA(o)->a.mtime = (time_t)(m / 1000000000ll);
        GA(o)->a.atime = (time_t)(a / 1000000000ll);
    }
    if (h != o->handle)
        sf_close(c, GA(o)->root, h);
    else if (rc >= 0)
        refresh(c, o);
    ctx_put(c);
    return rc < 0 ? sf_errno(rc) : EOK;
}

static int hg_sync(resmgr_context_t *ctp, io_sync_t *msg, RESMGR_OCB_T *o)
{
    sf_ctx_t *c;
    int rc;

    if (GA(o)->kind != K_FILE || o->handle == SF_HANDLE_NIL)
        return EOK;
    if ((c = ctx_get()) == NULL)
        return ENOMEM;
    rc = sf_flush(c, GA(o)->root, o->handle);
    ctx_put(c);
    return rc < 0 ? sf_errno(rc) : EOK;
}

static int hg_chmod(resmgr_context_t *ctp, io_chmod_t *msg, RESMGR_OCB_T *o)
{
    return EOK;                    /* Windows hosts keep no Unix permissions */
}

static int hg_chown(resmgr_context_t *ctp, io_chown_t *msg, RESMGR_OCB_T *o)
{
    return EOK;
}

static int hg_openfd(resmgr_context_t *ctp, io_openfd_t *msg, RESMGR_OCB_T *o)
{
    return ENOTSUP;
}

/* statvfs() / df: the host volume that holds the share */
static int hg_devctl(resmgr_context_t *ctp, io_devctl_t *msg, RESMGR_OCB_T *o)
{
    struct __msg_statvfs *st;
    int status;

    logv("devctl %s dcmd=0x%x nbytes=%u\n", GA(o)->hpath, (unsigned)msg->i.dcmd, (unsigned)msg->i.nbytes);
    if ((status = iofunc_devctl_default(ctp, msg, (iofunc_ocb_t *)o)) != _RESMGR_DEFAULT)
        return status;
    if (msg->i.dcmd != DCMD_FSYS_STATVFS)
        return ENOSYS;
    if (msg->i.nbytes < sizeof(*st))
        return EINVAL;
    st = _DEVCTL_DATA(msg->i);
    memset(st, 0, sizeof(*st));
    snprintf(st->f_basetype, sizeof(st->f_basetype), "houseguest");
    st->f_bsize = st->f_frsize = 4096;
    st->f_namemax = 255;
    st->f_flag = ST_NOSUID;
    if (GA(o)->kind == K_TOP) {
        st->f_flag |= ST_RDONLY;
    } else {
        sf_ctx_t *c = ctx_get();
        sf_createparms_t cp;
        sf_volinfo_t vi;
        uint8_t vb[64];                /* the host wants room for its padded structure (40 bytes) */
        uint32_t len = sizeof(vb), unit;
        int rc;
        if (c == NULL)
            return ENOMEM;
        memset(&cp, 0, sizeof(cp));
        memset(vb, 0, sizeof(vb));
        rc = sf_create(c, GA(o)->root, "/", SF_CF_DIRECTORY | SF_CF_ACT_OPEN_IF_EXISTS |
                       SF_CF_ACT_FAIL_IF_NEW | SF_CF_ACCESS_READ, &cp);
        if (rc >= 0 && cp.handle != SF_HANDLE_NIL) {
            rc = sf_info(c, GA(o)->root, cp.handle, SF_INFO_GET | SF_INFO_VOLUME, vb, &len);
            sf_close(c, GA(o)->root, cp.handle);
        } else if (rc >= 0) {
            rc = -102;
        }
        ctx_put(c);
        memcpy(&vi, vb, sizeof(vi));
        logv("statvfs %s -> %s total=%lld avail=%lld unit=%u\n", GA(o)->hpath, hg_rc_str(rc),
             (long long)vi.total_bytes, (long long)vi.avail_bytes, vi.bytes_per_unit);
        if (rc < 0)
            return sf_errno(rc);
        unit = vi.bytes_per_unit ? vi.bytes_per_unit : 4096;
        st->f_bsize = st->f_frsize = unit;
        st->f_blocks = (uint64_t)vi.total_bytes / unit;
        st->f_bfree = st->f_bavail = (uint64_t)vi.avail_bytes / unit;
        if (vi.max_component_len)
            st->f_namemax = vi.max_component_len;
        if (GA(o)->ro || vi.read_only)
            st->f_flag |= ST_RDONLY;
    }
    memset(&msg->o, 0, sizeof(msg->o));
    msg->o.nbytes = sizeof(*st);
    return _RESMGR_PTR(ctp, &msg->o, sizeof(msg->o) + sizeof(*st));
}

/* OCBs the iofunc library makes on its own (mmap: the process manager keeps
 * the file open while it is mapped, and caches programs after they exit).
 * They hold no host handle, so Windows can still replace or delete the
 * file; each read opens the file for just that read. */
static hg_ocb_t *hg_ocb_calloc(resmgr_context_t *ctp, iofunc_attr_t *attr)
{
    hg_attr_t *at = (hg_attr_t *)attr;
    hg_ocb_t *o = calloc(1, sizeof(*o));

    if (o == NULL)
        return NULL;
    o->handle = SF_HANDLE_NIL;
    o->lazy = (at->kind == K_FILE);
    logv("ocb_calloc %s\n", at->hpath);
    return o;
}

/* close the host handle; uses the attribute, so call it while this OCB still holds it */
static void hg_ocb_release(hg_ocb_t *o)
{
    if (o->handle != SF_HANDLE_NIL) {
        sf_ctx_t *c = ctx_get();
        if (c) {
            sf_close(c, GA(o)->root, o->handle);
            ctx_put(c);
        }
        o->handle = SF_HANDLE_NIL;
    }
    free_dents(o);
}

static void hg_ocb_free(hg_ocb_t *o)
{
    hg_ocb_release(o);
    free(o);
}

static int hg_close(resmgr_context_t *ctp, void *reserved, RESMGR_OCB_T *o)
{
    hg_attr_t *at = GA(o);
    int last;

    /* Two OCBs can share one attribute (a program's own open and the
     * process manager's mmap open) and close at the same time: finish with
     * the attribute before detaching, since the other close may free it. */
    hg_ocb_release(o);
    iofunc_attr_lock(&at->a);
    iofunc_ocb_detach(ctp, (iofunc_ocb_t *)o);
    last = (at->a.count == 0);
    iofunc_attr_unlock(&at->a);
    free(o);
    if (last) {
        free(at->hpath);
        free(at);
    }
    return EOK;
}

/* ------------------------------------------------------------------ */

static gp_ctx_t gp;
static int gp_ok;
static pthread_mutex_t gp_lock = PTHREAD_MUTEX_INITIALIZER;
static unsigned stats_seq;

/* Everything we publish is state of this boot: TRANSRESET makes the host
 * delete it when the VM resets or powers off (without a flag a guest-set
 * property is saved with the VM and an old "ready" would greet the next boot).
 * v NULL deletes the property. */
static void prop_set(const char *name, const char *v)
{
    pthread_mutex_lock(&gp_lock);
    if (gp_ok) {
        if (v == NULL || gp_set_flags(&gp, name, v, "TRANSRESET") < 0)
            gp_set(&gp, name, v);
    }
    pthread_mutex_unlock(&gp_lock);
}

static void set_status(const char *v)
{
    cur_status = v;
    prop_set("/Houseguest/Status", v);
    prop_set("/Houseguest/Ready", strcmp(v, "ready") == 0 ? "1" : NULL);
}

static void stats_text(char *st, size_t len)
{
    snprintf(st, len, "seq=%u irq=%u waits=%u slow=%u missed=%u use_irq=%d filter_rc=%d ctx=%u "
             "unblocked=%u clock_diff_ms=%d clock_steps=%u clock_slews=%u",
             stats_seq, dev.irq_count, dev.waits, dev.slow_waits, dev.missed_wakeups, dev.use_irq,
             dev.filter_rc, ctx_total, unblocked_ops, clock_diff_ms, clock_steps, clock_slews);
}

/* ------------------------------------------------------------------ */
/* clock and address                                                   */

static int64_t realtime_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void clock_sync(int first)
{
    uint64_t host_ms;
    int64_t diff, ad;

    if (hg_get_host_time(&dev, &host_ms) < 0)
        return;
    diff = (int64_t)host_ms - realtime_ms();      /* > 0: QNX is behind */
    ad = diff < 0 ? -diff : diff;
    clock_diff_ms = (int)diff;
    if (ad >= (first ? (int64_t)slew_min_ms : (int64_t)step_ms)) {
        struct timespec ts = { (time_t)(host_ms / 1000), (long)(host_ms % 1000) * 1000000L };
        if (clock_settime(CLOCK_REALTIME, &ts) == 0) {
            clock_steps++;
            clock_diff_ms = 0;         /* report what is left, not what was fixed */
        }
        logv("clock: set to host time (was %lld ms off)\n", (long long)diff);
    } else if (ad >= (int64_t)slew_min_ms) {
        struct _clockperiod per;
        struct _clockadjust adj;
        long inc;
        if (ClockPeriod(CLOCK_REALTIME, NULL, &per, 0) == -1 || per.nsec < 10)
            return;
        inc = (long)(per.nsec / 10);
        adj.tick_nsec_inc = diff > 0 ? inc : -inc;
        adj.tick_count = (uint32_t)((ad * 1000000LL) / inc);
        if (ClockAdjust(CLOCK_REALTIME, &adj, NULL) == 0)
            clock_slews++;
        logv("clock: slewing %lld ms over %u ticks\n", (long long)diff, (unsigned)adj.tick_count);
    }
}

/* the first IPv4 address of an interface that is up (not loopback) */
static void publish_ip(void)
{
    struct ifaddrs *ifa, *p;
    char ip[64] = "";

    if (getifaddrs(&ifa) != 0)
        return;
    for (p = ifa; p; p = p->ifa_next) {
        if (p->ifa_addr == NULL || p->ifa_addr->sa_family != AF_INET ||
            !(p->ifa_flags & IFF_UP) || (p->ifa_flags & IFF_LOOPBACK))
            continue;
        inet_ntop(AF_INET, &((struct sockaddr_in *)p->ifa_addr)->sin_addr, ip, sizeof(ip));
        break;
    }
    freeifaddrs(ifa);
    if (!ip[0] && !ip_checked) {
        /* no address yet (no network, or DHCP still asking): an address left from an
         * earlier boot must not stay readable as if it were ours */
        prop_set("/Houseguest/IP", NULL);
        prop_set("/VirtualBox/GuestInfo/Net/0/V4/IP", NULL);
    }
    ip_checked = 1;
    if (ip[0] && strcmp(ip, cur_ip) != 0) {
        snprintf(cur_ip, sizeof(cur_ip), "%s", ip);
        prop_set("/Houseguest/IP", ip);
        prop_set("/VirtualBox/GuestInfo/Net/0/V4/IP", ip);   /* the name the VirtualBox manual lists */
        logv("address %s\n", ip);
    }
}

/* main() made the first check */
static void *sync_thread(void *arg)
{
    for (;;) {
        /* until DHCP has answered, look for the address every 2 s */
        sleep(!cur_ip[0] || strncmp(cur_ip, "169.254.", 8) == 0 ? 2 : (sync_sec ? sync_sec : 10));
        if (sync_sec)
            clock_sync(0);
        publish_ip();                  /* DHCP may answer after we start */
    }
    return NULL;
}

/* ------------------------------------------------------------------ */
/* /dev/houseguest: status text                                           */

static iofunc_attr_t           status_attr;
static resmgr_connect_funcs_t  s_cfuncs;
static resmgr_io_funcs_t       s_ifuncs;

static int status_read(resmgr_context_t *ctp, io_read_t *msg, RESMGR_OCB_T *ocb)
{
    iofunc_ocb_t *o = (iofunc_ocb_t *)ocb;    /* a plain OCB: only the iofunc part is ours */
    char buf[1024], st[256], sh[400] = "";
    size_t len, n, nbytes = (size_t)_IO_READ_GET_NBYTES(msg);
    unsigned i;
    int err, nonblock = 0;

    if ((err = iofunc_read_verify(ctp, msg, o, &nonblock)) != EOK)
        return err;
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE)
        return ENOSYS;
    pthread_mutex_lock(&share_lock);
    for (i = 0; i < nshares; i++) {
        size_t l = strlen(sh);
        if (l + 70 < sizeof(sh))
            snprintf(sh + l, sizeof(sh) - l, "%s%.60s%s", l ? " " : "", shares[i].name, shares[i].ro ? "(ro)" : "");
    }
    pthread_mutex_unlock(&share_lock);
    stats_text(st, sizeof(st));
    len = (size_t)snprintf(buf, sizeof(buf),
                           "houseguestd %s\nstatus %s\nmount %s\nhost VirtualBox %u.%u.%u\n"
                           "completions %s (irq %d)\nshares in use %s\naddress %s\n"
                           "clock host-qnx %d ms (%s)\nworker pid %d, restarts %u, clients of a killed run disconnected %u\nrun %s, %u commands run\nshare changes from the host %u\nstats %s\n",
                           HG_VERSION, cur_status, mountpoint, dev.host_major, dev.host_minor,
                           dev.host_build, dev.use_irq ? "by interrupt" : "by polling", dev.irq,
                           sh[0] ? sh : "-", cur_ip[0] ? cur_ip : "-", clock_diff_ms,
                           sync_sec ? "kept on host time" : "not synced", (int)getpid(), restarts, old_clients, run_disabled ? "off (-R)" : "on", runs_done, share_changes, st);
    if (len >= sizeof(buf))
        len = sizeof(buf) - 1;
    n = 0;
    if ((size_t)o->offset < len) {
        n = len - (size_t)o->offset;
        if (n > nbytes)
            n = nbytes;
        if (resmgr_msgwrite(ctp, buf + o->offset, n, 0) == -1)
            return errno;
        o->offset += (off_t)n;
    }
    _IO_SET_READ_NBYTES(ctp, n);
    return _RESMGR_NPARTS(0);
}

/* ------------------------------------------------------------------ */
/* share changes: the host tells us when shares are added or removed   */


/* drop cached shares whose root is gone (a share removed on the host stays a
 * dead placeholder while we keep it mapped): the next use maps the name again */
static void shares_refresh(void)
{
    sf_ctx_t *c = ctx_get();
    sf_createparms_t cp;
    unsigned i;

    if (c == NULL)
        return;
    pthread_mutex_lock(&share_lock);
    for (i = 0; i < nshares; ) {
        if (lookup1(c, shares[i].root, "/", &cp) == ESTALE) {
            logv("share %s: root %u removed on the host\n", shares[i].name, shares[i].root);
            sf_unmap_folder(c, shares[i].root);
            shares[i] = shares[--nshares];
        } else {
            i++;
        }
    }
    pthread_mutex_unlock(&share_lock);
    ctx_put(c);
}

/* SHFL function 22 (VirtualBox 6.0 and later) returns when the host's list of
 * shares changes; the call waits on the host, so it has no time limit */
static void *share_watch(void *arg)
{
    uint32_t version = 0, client = 0;

    /* its own client, so this long wait never shares a client with ordinary calls */
    if (sf_connect(&dev, &client) < 0)
        return NULL;
    for (;;) {
        hg_parm_t p[1];
        int32_t result = 0;
        int rc;
        memset(p, 0, sizeof(p));
        p[0].type = HG_HGCM_PARM_32BIT;
        p[0].v32 = version;
        rc = hg_hgcm_call_to(&dev, client, SF_FN_WAIT_FOR_MAPPINGS_CHANGES, p, 1, &result, 0);
        logv("share changes: %s / %s version %u -> %u\n", hg_rc_str(rc), hg_rc_str(result), version, p[0].v32);
        if (p[0].v32 != version) {
            /* the host answers a change with the new version (VirtualBox 7.2.22 sets the
             * status -70 then, not VINF_SUCCESS: the version is what counts) */
            if (version != 0) {
                share_changes++;
                shares_refresh();
            }
            version = p[0].v32;
            continue;
        }
        if (rc < 0 || result < 0) {
            if (rc == HG_VERR_NOT_SUPPORTED || result == HG_VERR_NOT_SUPPORTED)
                return NULL;       /* older host: shares are checked when used (ESTALE) */
            sleep(5);
        }
    }
    return NULL;
}

/* ------------------------------------------------------------------ */
/* run: commands from the host without a network (houseguest run)      */
/*
 * The host writes jobs/<id>.job into the share "hg-run" (line 1: the
 * directory, the rest: a shell command) and sets /Houseguest/Run to <id>.
 * A thread waits for that property with an HGCM notification (no polling),
 * runs the command with /bin/sh in its own process group and writes its
 * stdout and stderr to out/<id>.out and out/<id>.err in the same share,
 * straight through HGCM (never through our own /host). The exit status goes
 * to /Houseguest/RunDone as "<id> <status>". /Houseguest/Cancel <id> stops
 * the job (SIGINT, then SIGKILL after 2 s). -R turns this off.
 */
#define RUN_SHARE "hg-run"

static volatile int   run_busy;
static volatile pid_t run_pgid;       /* process group of the running job, 0 if none */
static char           run_id[32];

static int run_read_job(sf_ctx_t *c, uint32_t root, const char *id, char *dir, size_t dlen,
                        char *cmd, size_t clen)
{
    char path[96], *d, *nl;
    sf_createparms_t cp;
    uint32_t got = 8000;
    int rc;

    snprintf(path, sizeof(path), "/jobs/%s.job", id);
    memset(&cp, 0, sizeof(cp));
    rc = sf_create(c, root, path, SF_CF_ACT_OPEN_IF_EXISTS | SF_CF_ACT_FAIL_IF_NEW |
                   SF_CF_ACCESS_READ | SF_CF_ACCESS_ATTR_READ, &cp);
    if (rc < 0 || cp.handle == SF_HANDLE_NIL)
        return -1;
    rc = sf_read(c, root, cp.handle, 0, &got);
    sf_close(c, root, cp.handle);
    if (rc < 0)
        return -1;
    d = (char *)sf_data(c);
    d[got] = '\0';
    if ((nl = strchr(d, '\n')) == NULL)
        return -1;
    *nl = '\0';
    snprintf(dir, dlen, "%s", d);
    snprintf(cmd, clen, "%s", nl + 1);
    while (cmd[0] && (cmd[strlen(cmd) - 1] == '\n' || cmd[strlen(cmd) - 1] == '\r'))
        cmd[strlen(cmd) - 1] = '\0';
    return cmd[0] ? 0 : -1;
}

static uint64_t run_open_out(sf_ctx_t *c, uint32_t root, const char *id, const char *ext)
{
    char path[96];
    sf_createparms_t cp;
    int rc;

    snprintf(path, sizeof(path), "/out/%s.%s", id, ext);
    memset(&cp, 0, sizeof(cp));
    cp.info.mode = SF_TYPE_FILE | 0644;
    rc = sf_create(c, root, path, SF_CF_ACT_CREATE_IF_NEW | SF_CF_ACT_OVERWRITE_IF_EXISTS |
                   SF_CF_ACCESS_WRITE | SF_CF_ACCESS_ATTR_READWRITE, &cp);
    return (rc < 0) ? SF_HANDLE_NIL : cp.handle;
}

static void *run_job(void *arg)
{
    static char line[8200];
    char id[32], dir[1024], qdir[2100], cmd[7000], done[64];
    sf_ctx_t *c = ctx_get();
    uint32_t root = 0;
    uint64_t hout = SF_HANDLE_NIL, herr = SF_HANDLE_NIL, off[2] = { 0, 0 };
    int po[2] = { -1, -1 }, pe[2] = { -1, -1 }, status = 126, st, k, open_n;
    size_t i, j;
    pid_t pid = -1;
    struct pollfd pf[2];
    posix_spawn_file_actions_t fa;
    posix_spawnattr_t at;
    sigset_t none, dflt;
    char *argv[] = { "sh", "-c", line, NULL };

    snprintf(id, sizeof(id), "%s", run_id);
    if (c == NULL || share_root(c, RUN_SHARE, &root) != 0 ||
        run_read_job(c, root, id, dir, sizeof(dir), cmd, sizeof(cmd)) != 0) {
        logv("run %s: no job\n", id);
        goto out;
    }
    hout = run_open_out(c, root, id, "out");
    herr = run_open_out(c, root, id, "err");
    if (pipe(po) == -1 || pipe(pe) == -1)
        goto out;
    for (i = j = 0; dir[i] && j + 5 < sizeof(qdir); i++) {   /* quote the directory for sh */
        if (dir[i] == '\'') { memcpy(qdir + j, "'\\''", 4); j += 4; }
        else qdir[j++] = dir[i];
    }
    qdir[j] = '\0';
    snprintf(line, sizeof(line), "cd '%s' && %s", qdir[0] ? qdir : "/", cmd);
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&fa, po[1], 1);
    posix_spawn_file_actions_adddup2(&fa, pe[1], 2);
    posix_spawn_file_actions_addclose(&fa, po[0]);
    posix_spawn_file_actions_addclose(&fa, pe[0]);
    posix_spawnattr_init(&at);
    sigemptyset(&none);
    sigemptyset(&dflt);
    sigaddset(&dflt, SIGINT);
    sigaddset(&dflt, SIGTERM);
    sigaddset(&dflt, SIGHUP);
    sigaddset(&dflt, SIGPIPE);
    posix_spawnattr_setpgroup(&at, 0);              /* own group: Cancel stops the whole job */
    posix_spawnattr_setsigmask(&at, &none);
    posix_spawnattr_setsigdefault(&at, &dflt);
    posix_spawnattr_setflags(&at, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);
    k = posix_spawn(&pid, "/bin/sh", &fa, &at, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&at);
    close(po[1]);
    close(pe[1]);
    po[1] = pe[1] = -1;
    if (k != 0) {
        uint32_t n = (uint32_t)snprintf((char *)sf_data(c), 256, "houseguestd: cannot start /bin/sh: %s\n", strerror(k));
        if (herr != SF_HANDLE_NIL)
            sf_write(c, root, herr, 0, &n);
        status = 127;
        goto out;
    }
    run_pgid = pid;
    logv("run %s: pid %d: %s\n", id, (int)pid, line);
    pf[0].fd = po[0];
    pf[1].fd = pe[0];
    pf[0].events = pf[1].events = POLLIN;
    open_n = 2;
    while (open_n > 0) {
        if (poll(pf, 2, -1) < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        for (k = 0; k < 2; k++) {
            ssize_t r;
            uint32_t n;
            uint64_t h = k ? herr : hout;
            if (pf[k].fd < 0 || !(pf[k].revents & (POLLIN | POLLHUP | POLLERR)))
                continue;
            r = read(pf[k].fd, sf_data(c), 65536);
            if (r <= 0) {
                close(pf[k].fd);
                pf[k].fd = -1;
                open_n--;
                continue;
            }
            n = (uint32_t)r;
            if (h != SF_HANDLE_NIL && sf_write(c, root, h, off[k], &n) >= 0)
                off[k] += n;
        }
    }
    if (waitpid(pid, &st, 0) == pid)
        status = WIFEXITED(st) ? WEXITSTATUS(st) : 128 + WTERMSIG(st);
out:
    run_pgid = 0;
    for (k = 0; k < 2; k++) {
        if (po[k] >= 0) close(po[k]);
        if (pe[k] >= 0) close(pe[k]);
    }
    if (c) {
        if (hout != SF_HANDLE_NIL) sf_close(c, root, hout);
        if (herr != SF_HANDLE_NIL) sf_close(c, root, herr);
        ctx_put(c);
    }
    snprintf(done, sizeof(done), "%s %d", id, status);
    runs_done++;
    prop_set("/Houseguest/RunDone", done);
    run_busy = 0;
    return NULL;
}

static void *run_killer(void *arg)
{
    pid_t g = (pid_t)(intptr_t)arg;
    sleep(2);
    if (run_pgid == g)
        kill(-g, SIGKILL);
    return NULL;
}

/* waits for /Houseguest/Run and /Houseguest/Cancel; its own HGCM client and buffer */
static void *run_watch(void *arg)
{
    gp_ctx_t w;
    uint64_t ts = 0;
    char v[64], last[64] = "";
    pthread_attr_t pa;

    if (gp_open(&w, &dev) < 0)
        return NULL;
    if (gp_get(&w, "/Houseguest/Run", v, sizeof(v), NULL) >= 0)
        snprintf(last, sizeof(last), "%s", v);     /* left from before: not a new job */
    pthread_attr_init(&pa);
    pthread_attr_setdetachstate(&pa, PTHREAD_CREATE_DETACHED);
    prop_set("/Houseguest/RunReady", "1");
    for (;;) {
        int rc = gp_wait(&w, "/Houseguest/Run|/Houseguest/Cancel", &ts);
        if (rc < 0) {
            sleep(1);
            continue;
        }
        if (run_pgid && gp_get(&w, "/Houseguest/Cancel", v, sizeof(v), NULL) >= 0 && strcmp(v, run_id) == 0) {
            pthread_t t;
            pid_t g = run_pgid;
            kill(-g, SIGINT);
            pthread_create(&t, &pa, run_killer, (void *)(intptr_t)g);
            logv("run %s: cancelled\n", run_id);
        }
        if (gp_get(&w, "/Houseguest/Run", v, sizeof(v), NULL) >= 0 && v[0] && strcmp(v, last) != 0 &&
            strlen(v) < sizeof(run_id) && !run_busy) {
            pthread_t t;
            snprintf(last, sizeof(last), "%s", v);
            snprintf(run_id, sizeof(run_id), "%s", v);
            run_busy = 1;
            if (pthread_create(&t, &pa, run_job, NULL) != 0)
                run_busy = 0;
        }
    }
    return NULL;
}

/* ------------------------------------------------------------------ */
/* supervisor                                                          */

static void devnull_stdio(void)
{
    int nul = open("/dev/null", O_RDWR);
    if (nul >= 0) {
        dup2(nul, STDIN_FILENO);
        dup2(nul, STDOUT_FILENO);
        dup2(nul, STDERR_FILENO);
        if (nul > STDERR_FILENO)
            close(nul);
    }
}

/* Default (daemon) mode: this process stays as a small supervisor and does
 * the real work in a child. On QNX a driver is an ordinary process: if the
 * worker is killed (kill -9, a crash) the OS keeps running and the supervisor
 * starts a new worker, which takes the device over and brings /host back.
 * A worker that exits (SIGTERM, a start-up error) ends the supervisor too.
 * Runs before any thread exists; returns only in the worker. */
static void supervise(void)
{
    sigset_t all, old;
    time_t window = 0;
    unsigned quick = 0;

    sigemptyset(&all);
    sigaddset(&all, SIGTERM);
    sigaddset(&all, SIGINT);
    sigaddset(&all, SIGHUP);
    sigprocmask(SIG_BLOCK, &all, &old);
    for (;;) {
        int pfd[2], st = 0;
        pid_t pid;

        if (pipe(pfd) == -1) {
            perror("houseguestd: pipe");
            exit(1);
        }
        pid = fork();
        if (pid == -1) {
            perror("houseguestd: fork");
            exit(1);
        }
        if (pid == 0) {
            close(pfd[0]);
            ready_fd = pfd[1];
            sigprocmask(SIG_SETMASK, &old, NULL);
            setsid();                  /* out of the starting shell's session */
            return;
        }
        close(pfd[1]);
        if (restarts == 0) {
            /* first worker: wait for its "ready" (or its end), then hand the shell back */
            char c;
            if (read(pfd[0], &c, 1) != 1) {
                waitpid(pid, &st, 0);
                exit(WIFEXITED(st) ? WEXITSTATUS(st) : 1);
            }
            procmgr_daemon(EXIT_SUCCESS, PROCMGR_DAEMON_NOCLOSE | PROCMGR_DAEMON_NODEVNULL);
            devnull_stdio();
        }
        close(pfd[0]);
        for (;;) {
            struct timespec ts = { 0, 200000000L };
            int sig;
            if (waitpid(pid, &st, WNOHANG) == pid)
                break;
            sig = sigtimedwait(&all, NULL, &ts);
            if (sig == SIGTERM || sig == SIGINT) {
                kill(pid, SIGTERM);
                waitpid(pid, &st, 0);
                exit(0);
            }                          /* SIGHUP is the worker's (stats) */
        }
        if (WIFEXITED(st))
            exit(WEXITSTATUS(st));
        if (time(NULL) - window > 60) {
            window = time(NULL);
            quick = 0;
        }
        if (++quick > 5)
            exit(1);                   /* keeps dying: give up */
        restarts++;
        sleep(1);
    }
}

int main(int argc, char **argv)
{
    dispatch_t *dpp;
    resmgr_attr_t rattr;
    thread_pool_attr_t tpa;
    thread_pool_t *tpp;
    sigset_t ss;
    int foreground = 0, opt, rc, id, sid, sig;

    while ((opt = getopt(argc, argv, "dvSRt:n:s:m:")) != -1) {
        switch (opt) {
        case 'S': no_supervisor = 1; break;
        case 'R': run_disabled = 1; break;
        case 'd': foreground = 1; break;
        case 'v': verbose = 1; foreground = 1; break;
        case 't': sync_sec = (unsigned)strtoul(optarg, NULL, 10); break;
        case 'n': slew_min_ms = (unsigned)strtoul(optarg, NULL, 10); break;
        case 's': step_ms = (unsigned)strtoul(optarg, NULL, 10); break;
        case 'm': mountpoint = optarg; break;
        default:
            fprintf(stderr, "usage: houseguestd [-d] [-v] [-S] [-R] [-t sec] [-n ms] [-s ms] [-m /host]\n");
            return 2;
        }
    }
    if (!foreground && !no_supervisor)
        supervise();                   /* returns in the worker child */

    /* Before any thread exists, so that every thread inherits the mask and
     * these signals reach only the sigwait() below. A daemon's stderr may be
     * a closed pipe: writes must fail, not kill us. */
    sigemptyset(&ss);
    sigaddset(&ss, SIGTERM);
    sigaddset(&ss, SIGINT);
    sigaddset(&ss, SIGHUP);
    pthread_sigmask(SIG_BLOCK, &ss, NULL);
    signal(SIGPIPE, SIG_IGN);

    if (hg_dev_open(&dev, 1) != 0)
        return 1;
    if (!(dev.host_features & HG_HOSTF_HGCM_PHYS_PAGE_LIST)) {
        /* every buffer goes to the host as a list of physical pages */
        fprintf(stderr, "houseguestd: this VirtualBox (%u.%u.%u) does not take page lists\n",
                dev.host_major, dev.host_minor, dev.host_build);
        return 1;
    }
    rc = hg_report_guest_info(&dev);
    if (rc < 0) {
        fprintf(stderr, "houseguestd: host refused guest info (%s)\n", hg_rc_str(rc));
        return 1;
    }
    if (hg_irq_start(&dev) < 0)
        fprintf(stderr, "houseguestd: no interrupt, completions by polling\n");

    /* A run that was killed (kill -9) left its HGCM clients connected, and the
     * host keeps their files open (Windows then refuses to rename or delete
     * them). Their ids are in a property that dies with the VM's reset. */
    gp_ok = gp_open(&gp, &dev) >= 0;
    if (gp_ok) {
        char v[128];
        if (gp_get(&gp, "/Houseguest/Clients", v, sizeof(v), NULL) >= 0) {
            char *s = v, *e;
            for (;;) {
                unsigned long cid = strtoul(s, &e, 10);
                if (e == s)
                    break;
                if (cid != 0 && cid != gp.client) {
                    rc = hg_hgcm_disconnect(&dev, (uint32_t)cid);
                    logv("disconnected client %lu left by an earlier run: %s\n", cid, hg_rc_str(rc));
                    if (rc >= 0)
                        old_clients++;
                }
                s = e;
            }
        }
    }

    rc = sf_connect(&dev, &sf_client);
    if (rc < 0) {
        fprintf(stderr, "houseguestd: shared folders service: %s\n", hg_rc_str(rc));
        return 1;
    }
    {
        sf_ctx_t *c = ctx_get();
        if (c == NULL || (rc = sf_set_utf8(c)) < 0) {
            fprintf(stderr, "houseguestd: shared folders UTF-8: %s\n", hg_rc_str(rc));
            return 1;
        }
        ctx_put(c);
    }

    dpp = dispatch_create_channel(-1, DISPATCH_FLAG_NOLOCK);
    if (dpp == NULL) {
        perror("dispatch_create_channel");
        return 1;
    }
    memset(&rattr, 0, sizeof(rattr));
    rattr.nparts_max = 1;
    rattr.msg_max_size = 8192;
    iofunc_func_init(_RESMGR_CONNECT_NFUNCS, &cfuncs, _RESMGR_IO_NFUNCS, &ifuncs);
    cfuncs.open = hg_open;
    cfuncs.mknod = hg_mknod;
    cfuncs.unlink = hg_unlink;
    cfuncs.rename = hg_rename;
    ifuncs.read = hg_read;
    ifuncs.read64 = hg_read;
    ifuncs.write = hg_write;
    ifuncs.write64 = hg_write;
    ifuncs.stat = hg_stat;
    ifuncs.lseek = hg_lseek;
    ifuncs.space = hg_space;
    ifuncs.utime = hg_utime;
    ifuncs.utime64 = hg_utime;
    ifuncs.sync = hg_sync;
    ifuncs.chmod = hg_chmod;
    ifuncs.chown = hg_chown;
    ifuncs.openfd = hg_openfd;
    ifuncs.devctl = hg_devctl;
    ifuncs.close_ocb = hg_close;

    iofunc_attr_init(&top_attr, S_IFDIR | 0555, NULL, NULL);
    top_attr.mount = &hg_mount;
    top_attr.inode = 1;
    top_attr.mtime = top_attr.atime = top_attr.ctime = time(NULL);
    id = resmgr_attach(dpp, &rattr, mountpoint, _FTYPE_ANY, _RESMGR_FLAG_DIR,
                       &cfuncs, &ifuncs, &top_attr);
    if (id == -1) {
        fprintf(stderr, "houseguestd: resmgr_attach %s: %s\n", mountpoint, strerror(errno));
        return 1;
    }
    /* /dev/houseguest: default handlers, own read (plain OCBs, see status_read) */
    iofunc_func_init(_RESMGR_CONNECT_NFUNCS, &s_cfuncs, _RESMGR_IO_NFUNCS, &s_ifuncs);
    s_ifuncs.read = status_read;
    iofunc_attr_init(&status_attr, S_IFREG | 0444, NULL, NULL);
    sid = resmgr_attach(dpp, &rattr, "/dev/houseguest", _FTYPE_ANY, 0, &s_cfuncs, &s_ifuncs, &status_attr);
    if (sid == -1)
        fprintf(stderr, "houseguestd: /dev/houseguest: %s\n", strerror(errno));

    memset(&tpa, 0, sizeof(tpa));
    tpa.handle = dpp;
    tpa.context_alloc = dispatch_context_alloc;
    tpa.block_func = dispatch_block;
    tpa.unblock_func = dispatch_unblock;
    tpa.handler_func = dispatch_handler;
    tpa.context_free = dispatch_context_free;
    tpa.lo_water = 2;
    tpa.increment = 1;
    tpa.hi_water = 8;
    tpa.maximum = MAX_CTX;
    tpp = thread_pool_create(&tpa, 0);
    if (tpp == NULL) {
        perror("thread_pool_create");
        return 1;
    }
    if (thread_pool_start(tpp) != EOK) {
        perror("thread_pool_start");
        return 1;
    }

    {
        char v[64];
        snprintf(v, sizeof(v), "%u %u", sf_client, gp_ok ? gp.client : 0);
        prop_set("/Houseguest/Clients", v);   /* for the next run, if this one is killed */
        snprintf(v, sizeof(v), "%d", (int)getpid());
        prop_set("/Houseguest/Pid", v);
    }
    prop_set("/Houseguest/Version", HG_VERSION);
    {
        struct utsname u;
        if (uname(&u) == 0) {              /* names from the VirtualBox manual's guest property list */
            prop_set("/VirtualBox/GuestInfo/OS/Product", u.sysname);
            prop_set("/VirtualBox/GuestInfo/OS/Release", u.release);
        }
    }
    {
        pthread_t t;
        if (sync_sec)
            clock_sync(1);             /* before "ready": programs started after us see host time */
        publish_ip();
        if (pthread_create(&t, NULL, sync_thread, NULL) == 0)
            pthread_setname_np(t, "houseguest-sync");
    }
    {
        pthread_t t;
        if (pthread_create(&t, NULL, share_watch, NULL) == 0)
            pthread_setname_np(t, "houseguest-shares");
    }
    if (!run_disabled) {
        pthread_t t;
        const char *p = getenv("PATH");
        if (p == NULL || strstr(p, "/system/bin") == NULL)   /* for the commands of houseguest run */
            setenv("PATH", "/proc/boot:/system/xbin:/system/bin:/usr/bin:/bin", 1);
        if (pthread_create(&t, NULL, run_watch, NULL) == 0)
            pthread_setname_np(t, "houseguest-run");
    }
    set_status("ready");
    {
        char st[256];
        stats_text(st, sizeof(st));    /* seq=0: replaces counters left by an earlier run */
        prop_set("/Houseguest/Stats", st);
    }
    fprintf(stderr, "houseguestd %s: %s ready (VirtualBox %u.%u.%u, irq %d%s)\n", HG_VERSION,
            mountpoint, dev.host_major, dev.host_minor, dev.host_build, dev.irq,
            dev.use_irq ? "" : ", polling");

    if (ready_fd >= 0) {
        /* supervised worker: tell the supervisor, which hands the shell back */
        if (write(ready_fd, "r", 1) != 1)
            perror("ready pipe");
        close(ready_fd);
        devnull_stdio();
    } else if (!foreground) {
        /* -S: hand the shell back ourselves. procmgr_daemon() does not fork, so
         * the threads started above keep running; our other descriptors (PCI,
         * VMMDev) are kept, only 0-2 move to /dev/null. */
        if (procmgr_daemon(EXIT_SUCCESS, PROCMGR_DAEMON_NOCLOSE | PROCMGR_DAEMON_NODEVNULL) == -1) {
            perror("procmgr_daemon");
            set_status("stopped");
            return 1;
        }
        devnull_stdio();
    }
    for (;;) {
        char st[256];
        if (sigwait(&ss, &sig) != 0)
            continue;
        if (sig != SIGHUP)
            break;
        stats_seq++;
        stats_text(st, sizeof(st));
        prop_set("/Houseguest/Stats", st);
        fprintf(stderr, "stats: %s\n", st);
    }
    resmgr_detach(dpp, id, _RESMGR_DETACH_ALL);
    if (sid != -1)
        resmgr_detach(dpp, sid, _RESMGR_DETACH_ALL);
    set_status("stopped");
    prop_set("/Houseguest/Clients", NULL);
    prop_set("/Houseguest/Pid", NULL);
    pthread_mutex_lock(&gp_lock);
    if (gp_ok)
        gp_close(&gp);
    gp_ok = 0;
    pthread_mutex_unlock(&gp_lock);
    hg_hgcm_disconnect(&dev, sf_client);
    return 0;
}
