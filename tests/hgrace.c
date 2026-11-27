/*
 * hgrace - directory listings while other threads use /host (runs on QNX)
 * SPDX-License-Identifier: MIT
 *
 *   hgrace DIR_A DIR_B FILE SECONDS COUNT
 *
 * DIR_A holds only names "a_NNNN.dat", DIR_B only "b_NNNN.dat" (COUNT each),
 * FILE is all 0xFF. 4 threads list DIR_A, 4 list DIR_B, 4 read FILE. Any name
 * that does not belong to the directory being listed, any wrong count and any
 * byte other than 0xFF is counted. Exit status 0 = nothing wrong.
 * (First written for the 2026-11-21 review: it caught replies that pointed
 * into a scratch buffer another thread was already reusing.)
 */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static volatile int stop;
static volatile unsigned long lists, reads, bad_name, bad_count, bad_byte, io_err;
static pthread_mutex_t plock = PTHREAD_MUTEX_INITIALIZER;
static unsigned shown;

struct lister { const char *dir; char prefix; unsigned want; };

static void show(const char *what, const char *dir, const char *name, size_t len)
{
    size_t i;
    pthread_mutex_lock(&plock);
    if (shown++ < 12) {
        printf("INFO %s in %s: \"", what, dir);
        for (i = 0; i < len && i < 40; i++) {
            unsigned char ch = (unsigned char)name[i];
            if (ch >= 32 && ch < 127) putchar(ch); else printf("\\x%02x", ch);
        }
        printf("\"\n");
        fflush(stdout);
    }
    pthread_mutex_unlock(&plock);
}

static void *list_thread(void *arg)
{
    struct lister *l = arg;
    while (!stop) {
        DIR *d = opendir(l->dir);
        struct dirent *e;
        unsigned n = 0;
        if (!d) { __sync_fetch_and_add(&io_err, 1); continue; }
        while ((e = readdir(d)) != NULL) {
            if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0)
                continue;
            if (e->d_name[0] != l->prefix || e->d_name[1] != '_' || strlen(e->d_name) != 10) {
                __sync_fetch_and_add(&bad_name, 1);
                show("foreign name", l->dir, e->d_name, strnlen(e->d_name, 40));
            }
            n++;
        }
        closedir(d);
        if (n != l->want) {
            __sync_fetch_and_add(&bad_count, 1);
            pthread_mutex_lock(&plock);
            if (shown++ < 12) printf("INFO count %u (want %u) in %s\n", n, l->want, l->dir);
            pthread_mutex_unlock(&plock);
        }
        __sync_fetch_and_add(&lists, 1);
    }
    return NULL;
}

static void *read_thread(void *arg)
{
    const char *file = arg;
    size_t cap = 512 * 1024, i;
    uint8_t *buf = malloc(cap);
    int fd = open(file, O_RDONLY);
    off_t off = 0;

    if (fd < 0 || !buf) { __sync_fetch_and_add(&io_err, 1); return NULL; }
    while (!stop) {
        ssize_t r = pread(fd, buf, cap, off);
        if (r <= 0) { off = 0; if (r < 0) __sync_fetch_and_add(&io_err, 1); continue; }
        for (i = 0; i < (size_t)r; i++)
            if (buf[i] != 0xFF) { __sync_fetch_and_add(&bad_byte, 1); show("foreign bytes", file, (char *)buf + i, 40); break; }
        off += r;
        __sync_fetch_and_add(&reads, 1);
    }
    close(fd);
    free(buf);
    return NULL;
}

int main(int argc, char **argv)
{
    pthread_t th[12];
    struct lister a, b;
    int i, secs;

    if (argc < 6) {
        fprintf(stderr, "usage: hgrace DIR_A DIR_B FILE SECONDS COUNT\n");
        return 2;
    }
    secs = atoi(argv[4]);
    a.dir = argv[1]; a.prefix = 'a'; a.want = (unsigned)atoi(argv[5]);
    b.dir = argv[2]; b.prefix = 'b'; b.want = (unsigned)atoi(argv[5]);
    for (i = 0; i < 4; i++) pthread_create(&th[i], NULL, list_thread, &a);
    for (i = 4; i < 8; i++) pthread_create(&th[i], NULL, list_thread, &b);
    for (i = 8; i < 12; i++) pthread_create(&th[i], NULL, read_thread, argv[3]);
    sleep((unsigned)secs);
    stop = 1;
    for (i = 0; i < 12; i++) pthread_join(th[i], NULL);
    /* a run that hardly listed anything proves nothing */
    if (lists < 100 || reads < 100)
        io_err++;
    /* counts per time are a rate: they go on an INFO line, the result line has only the errors */
    printf("%s listings under load: foreign_names=%lu wrong_counts=%lu foreign_bytes=%lu io_errors=%lu\n",
           (bad_name | bad_count | bad_byte | io_err) ? "FAIL" : "PASS", bad_name, bad_count, bad_byte, io_err);
    printf("INFO listings under load: %d s, lists=%lu reads=%lu\n", secs, lists, reads);
    fflush(stdout);
    return (bad_name | bad_count | bad_byte | io_err) ? 1 : 0;
}
