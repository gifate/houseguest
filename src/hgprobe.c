/*
 * hgprobe - talk to the VirtualBox VMMDev directly (bring-up / diagnostics)
 * SPDX-License-Identifier: MIT
 *
 *   hgprobe info                  PCI resources and host version
 *   hgprobe time                  host clock vs. guest clock
 *   hgprobe prop-set NAME VALUE   write a guest property
 *   hgprobe prop-get NAME         read a guest property
 *   hgprobe prop-del NAME         delete a guest property
 *   hgprobe shares                list shared folders offered by the host
 *   hgprobe ls SHARE [PATH]       list a directory in a shared folder
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "vmmdev.h"
#include "guestprop.h"
#include "shfl.h"

static hg_dev_t dev;

static int report(void)
{
    int rc = hg_report_guest_info(&dev);
    if (rc < 0)
        fprintf(stderr, "report guest info: %s\n", hg_rc_str(rc));
    return rc;
}

static int cmd_info(void)
{
    printf("VMMDev bdf=%02x:%02x.%x io=0x%llx mmio=0x%llx/%zu irq=%d\n",
           (dev.bdf >> 8) & 0xff, (dev.bdf >> 3) & 0x1f, dev.bdf & 7,
           (unsigned long long)dev.io_port, (unsigned long long)dev.mmio_pa,
           dev.mmio_len, dev.irq);
    printf("host VirtualBox %u.%u.%u r%u features=0x%x%s\n", dev.host_major, dev.host_minor,
           dev.host_build, dev.host_rev, dev.host_features,
           (dev.host_features & HG_HOSTF_HGCM_PHYS_PAGE_LIST) ? " (page lists)" : "");
    if (dev.mmio)
        printf("vmmdev memory: size=%u version=%u\n", dev.mmio->size, dev.mmio->version);
    printf("request slots: %u x %u bytes at phys 0x%llx\n", HG_SLOT_COUNT, HG_SLOT_SIZE,
           (unsigned long long)dev.slots.pa);
    return 0;
}

static int cmd_time(void)
{
    uint64_t host_ms = 0;
    struct timespec ts;
    int rc;

    /* report only if needed: while houseguestd runs the guest has reported already */
    rc = hg_get_host_time(&dev, &host_ms);
    if (rc < 0) {
        if (report() < 0)
            return 1;
        rc = hg_get_host_time(&dev, &host_ms);
    }
    clock_gettime(CLOCK_REALTIME, &ts);
    if (rc < 0) {
        fprintf(stderr, "get host time: %s\n", hg_rc_str(rc));
        return 1;
    }
    {
        time_t hs = (time_t)(host_ms / 1000);
        struct tm tm;
        char s[64];
        long long guest_ms = (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
        gmtime_r(&hs, &tm);
        strftime(s, sizeof(s), "%Y-%m-%d %H:%M:%S", &tm);
        printf("host  UTC %s.%03u (%llu ms)\n", s, (unsigned)(host_ms % 1000),
               (unsigned long long)host_ms);
        printf("guest - host = %lld ms\n", guest_ms - (long long)host_ms);
    }
    return 0;
}

static int cmd_prop(const char *op, const char *name, const char *value)
{
    gp_ctx_t g;
    int rc;

    if (report() < 0)
        return 1;
    rc = gp_open(&g, &dev);
    if (rc < 0) {
        fprintf(stderr, "connect VBoxGuestPropSvc: %s\n", hg_rc_str(rc));
        return 1;
    }
    if (strcmp(op, "get") == 0) {
        char v[GP_MAX_VALUE + 1];
        uint64_t ts = 0;
        rc = gp_get(&g, name, v, sizeof(v), &ts);
        if (rc >= 0)
            printf("%s = %s (timestamp %llu)\n", name, v, (unsigned long long)ts);
    } else {
        rc = gp_set(&g, name, strcmp(op, "del") == 0 ? NULL : value);
        if (rc >= 0)
            printf("%s %s\n", op, name);
    }
    if (rc < 0)
        fprintf(stderr, "prop-%s %s: %s\n", op, name, hg_rc_str(rc));
    gp_close(&g);
    return rc < 0;
}

/* One HGCM request the host keeps waiting (a notification for a property that never
 * changes), given up after MS: the cancel must free the request and leave the
 * connection usable. Prints PASS/FAIL. */
static int cmd_hgcm_timeout(unsigned ms)
{
    gp_ctx_t g;
    hg_parm_t p[4];
    char v[GP_MAX_VALUE + 1];
    struct timespec a, b;
    int32_t result = 0;
    long long el;
    int rc, rc2;

    rc = gp_open(&g, &dev);
    if (rc < 0 && report() >= 0)
        rc = gp_open(&g, &dev);
    if (rc < 0) {
        printf("FAIL hgcm-timeout: connect VBoxGuestPropSvc: %s\n", hg_rc_str(rc));
        return 1;
    }
    strcpy((char *)g.buf.va, "/Houseguest/NeverSet/*");
    memset(p, 0, sizeof(p));
    p[0].type = HG_HGCM_PARM_PAGELIST; p[0].buf = &g.buf; p[0].off = 0;
    p[0].size = (uint32_t)strlen((char *)g.buf.va) + 1; p[0].dir = HG_HGCM_DIR_TO_HOST;
    p[1].type = HG_HGCM_PARM_64BIT;                       /* timestamp 0: next change */
    p[2].type = HG_HGCM_PARM_PAGELIST; p[2].buf = &g.buf; p[2].off = 1024;
    p[2].size = 1024; p[2].dir = HG_HGCM_DIR_FROM_HOST;
    p[3].type = HG_HGCM_PARM_32BIT;
    dev.timeout_ms = ms;
    clock_gettime(CLOCK_MONOTONIC, &a);
    rc = hg_hgcm_call(&dev, g.client, GP_FN_GET_NOTIFICATION, p, 4, &result);
    clock_gettime(CLOCK_MONOTONIC, &b);
    dev.timeout_ms = 30000;
    el = (b.tv_sec - a.tv_sec) * 1000LL + (b.tv_nsec - a.tv_nsec) / 1000000;
    rc2 = gp_get(&g, "/Houseguest/Version", v, sizeof(v), NULL);
    printf("%s HGCM request given up at its time limit (%s), cancel %s, slots kept %u, next request %s\n",
           (rc == HG_VERR_TIMEOUT && el >= ms && el < ms + 2000 && dev.last_cancel_rc >= 0 &&
            dev.lost_slots == 0 && rc2 >= 0) ? "PASS" : "FAIL",
           hg_rc_str(rc), hg_rc_str(dev.last_cancel_rc), dev.lost_slots, hg_rc_str(rc2));
    printf("INFO hgcm-timeout: limit %u ms, given up after %lld ms\n", ms, el);
    gp_close(&g);
    return 0;
}

static int sf_open(sf_ctx_t *c)
{
    uint32_t client;
    int rc;

    if (report() < 0)
        return -1;
    rc = sf_connect(&dev, &client);
    if (rc < 0) {
        fprintf(stderr, "connect VBoxSharedFolders: %s\n", hg_rc_str(rc));
        return -1;
    }
    if (sf_ctx_init(c, &dev, client) != 0) {
        perror("dma");
        return -1;
    }
    rc = sf_set_utf8(c);
    if (rc < 0) {
        fprintf(stderr, "set utf8: %s\n", hg_rc_str(rc));
        return -1;
    }
    return 0;
}

static int cmd_shares(void)
{
    sf_ctx_t c;
    sf_mapping_t m[64];
    uint32_t n = 64, i;
    int rc;

    if (sf_open(&c) < 0)
        return 1;
    rc = sf_query_mappings(&c, m, &n);
    if (rc < 0) {
        fprintf(stderr, "query mappings: %s\n", hg_rc_str(rc));
        return 1;
    }
    printf("%u shared folder(s)\n", n);
    for (i = 0; i < n; i++) {
        char name[512];
        rc = sf_query_map_name(&c, m[i].root, name, sizeof(name));
        printf("  root=%u status=%u name=%s\n", m[i].root, m[i].status,
               rc >= 0 ? name : hg_rc_str(rc));
    }
    hg_hgcm_disconnect(&dev, c.client);
    return 0;
}

static int cmd_ls(const char *share, const char *path)
{
    sf_ctx_t c;
    sf_createparms_t cp;
    uint32_t root, resume = 0;
    int rc;

    if (sf_open(&c) < 0)
        return 1;
    rc = sf_map_folder(&c, share, &root);
    if (rc < 0) {
        fprintf(stderr, "map %s: %s\n", share, hg_rc_str(rc));
        hg_hgcm_disconnect(&dev, c.client);
        return 1;
    }
    memset(&cp, 0, sizeof(cp));
    rc = sf_create(&c, root, path, SF_CF_DIRECTORY | SF_CF_ACT_OPEN_IF_EXISTS |
                   SF_CF_ACT_FAIL_IF_NEW | SF_CF_ACCESS_READ, &cp);
    if (rc < 0 || cp.handle == SF_HANDLE_NIL) {
        fprintf(stderr, "open dir %s: %s result=%u\n", path, hg_rc_str(rc), cp.result);
        sf_unmap_folder(&c, root);
        hg_hgcm_disconnect(&dev, c.client);
        return 1;
    }
    for (;;) {
        uint32_t len = 64 * 1024, count = 0, k;
        uint8_t *p;
        rc = sf_list(&c, root, cp.handle, &len, &resume, &count);
        if (rc < 0)
            break;
        p = sf_data(&c);
        for (k = 0; k < count; k++) {
            sf_dirinfo_t *d = (sf_dirinfo_t *)p;
            printf("%c %10lld  %.*s\n",
                   (d->info.mode & SF_TYPE_MASK) == SF_TYPE_DIRECTORY ? 'd' : '-',
                   (long long)d->info.size, d->name.length, d->name.utf8);
            p += SF_DIRINFO_NAME_OFF + d->name.size;
        }
    }
    if (rc != -201)
        fprintf(stderr, "list: %s\n", hg_rc_str(rc));
    sf_close(&c, root, cp.handle);
    sf_unmap_folder(&c, root);
    hg_hgcm_disconnect(&dev, c.client);
    return rc != -201;
}

int main(int argc, char **argv)
{
    int r;

    if (argc < 2) {
        fprintf(stderr, "usage: hgprobe info|time|prop-set N V|prop-get N|prop-del N|shares|ls SHARE [PATH]|hgcm-timeout MS\n");
        return 2;
    }
    if (hg_dev_open(&dev, 0) != 0)
        return 1;
    if (strcmp(argv[1], "info") == 0)
        r = cmd_info();
    else if (strcmp(argv[1], "time") == 0)
        r = cmd_time();
    else if (strcmp(argv[1], "prop-set") == 0 && argc == 4)
        r = cmd_prop("set", argv[2], argv[3]);
    else if (strcmp(argv[1], "prop-get") == 0 && argc == 3)
        r = cmd_prop("get", argv[2], NULL);
    else if (strcmp(argv[1], "prop-del") == 0 && argc == 3)
        r = cmd_prop("del", argv[2], NULL);
    else if (strcmp(argv[1], "shares") == 0)
        r = cmd_shares();
    else if (strcmp(argv[1], "ls") == 0 && argc >= 3)
        r = cmd_ls(argv[2], argc > 3 ? argv[3] : "/");
    else if (strcmp(argv[1], "hgcm-timeout") == 0 && argc == 3)
        r = cmd_hgcm_timeout((unsigned)strtoul(argv[2], NULL, 10));
    else {
        fprintf(stderr, "bad command\n");
        r = 2;
    }
    hg_dev_close(&dev);
    return r;
}
