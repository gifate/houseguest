/*
 * hgtest - file system tests for Houseguest's /host (runs on QNX)
 * SPDX-License-Identifier: MIT
 *
 *   hgtest sweep DIR            write+read back every size 0..4097 bytes
 *   hgtest ops DIR              append / truncate / pread / pwrite / rename / remove
 *   hgtest errno DIR RO_DIR     error numbers (RO_DIR = a read-only share)
 *   hgtest names DIR            spaces, Japanese, 1,000 files
 *   hgtest parallel DIR N MB    N threads, each writes and reads back MB megabytes
 *   hgtest off64 FILE           offsets past 4 GB (FILE: sparse 5 GB, "MARK4G+123" at 4 GB + 123)
 *   hgtest read4g FILE          one read() asking for exactly 4 GB from a small FILE
 *   hgtest sigint FILE          SIGINT 20 ms into one big read()
 *   hgtest clockshift MS        move the QNX clock by MS milliseconds
 *
 * Prints "PASS ..." / "FAIL ..." lines; exit status = number of failures.
 */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <time.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static int fails;

#define CHECK(cond, ...) do { if (cond) { printf("PASS "); } else { printf("FAIL "); fails++; } \
                              printf(__VA_ARGS__); printf("\n"); fflush(stdout); } while (0)

static void pattern(uint8_t *b, size_t n, uint32_t seed)
{
    uint32_t x = seed * 2654435761u + 12345u;
    size_t i;
    for (i = 0; i < n; i++) {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        b[i] = (uint8_t)x;
    }
}

static int write_file(const char *p, const uint8_t *b, size_t n, int flags)
{
    int fd = open(p, O_WRONLY | O_CREAT | flags, 0644);
    size_t done = 0;
    if (fd < 0)
        return -1;
    while (done < n) {
        ssize_t w = write(fd, b + done, n - done);
        if (w <= 0) {
            close(fd);
            return -1;
        }
        done += (size_t)w;
    }
    return close(fd);
}

static ssize_t read_file(const char *p, uint8_t *b, size_t cap)
{
    int fd = open(p, O_RDONLY);
    size_t done = 0;
    if (fd < 0)
        return -1;
    for (;;) {
        ssize_t r = read(fd, b + done, cap - done);
        if (r < 0) {
            close(fd);
            return -1;
        }
        if (r == 0 || done + (size_t)r == cap) {
            done += (size_t)r;
            break;
        }
        done += (size_t)r;
    }
    close(fd);
    return (ssize_t)done;
}

static int cmd_sweep(const char *dir)
{
    uint8_t src[4098], got[4200];
    char p[1024];
    unsigned n, bad = 0, first_bad = 0;

    snprintf(p, sizeof(p), "%s/sweep", dir);
    mkdir(p, 0777);
    for (n = 0; n <= 4097; n++) {
        struct stat st;
        ssize_t r;
        snprintf(p, sizeof(p), "%s/sweep/f%u", dir, n);
        pattern(src, n, n);
        if (write_file(p, src, n, O_TRUNC) != 0 ||
            stat(p, &st) != 0 || st.st_size != (off_t)n ||
            (r = read_file(p, got, sizeof(got))) != (ssize_t)n ||
            memcmp(src, got, n) != 0) {
            if (bad++ == 0)
                first_bad = n;
        }
        unlink(p);
    }
    snprintf(p, sizeof(p), "%s/sweep", dir);
    rmdir(p);
    CHECK(bad == 0, "sweep 0..4097 bytes: %u bad (first %u)", bad, first_bad);
    return 0;
}

static int cmd_ops(const char *dir)
{
    char a[1024], b[1024], d1[1024], d2[1024];
    uint8_t buf[20000], got[20000];
    struct stat st;
    int fd;
    ssize_t r;

    snprintf(a, sizeof(a), "%s/ops_a", dir);
    snprintf(b, sizeof(b), "%s/ops_b", dir);

    /* append */
    write_file(a, (const uint8_t *)"head", 4, O_TRUNC);
    fd = open(a, O_WRONLY | O_APPEND);
    lseek(fd, 0, SEEK_SET);
    r = write(fd, "+tail", 5);
    close(fd);
    r = read_file(a, got, sizeof(got));
    CHECK(r == 9 && memcmp(got, "head+tail", 9) == 0, "append: O_APPEND writes at the end (%zd bytes)", r);

    /* truncate shorter / longer / O_TRUNC */
    pattern(buf, 10000, 7);
    write_file(a, buf, 10000, O_TRUNC);
    fd = open(a, O_RDWR);
    CHECK(ftruncate(fd, 1234) == 0 && fstat(fd, &st) == 0 && st.st_size == 1234,
          "ftruncate shorter: size %lld", (long long)st.st_size);
    CHECK(ftruncate(fd, 5000) == 0 && fstat(fd, &st) == 0 && st.st_size == 5000,
          "ftruncate longer: size %lld", (long long)st.st_size);
    close(fd);
    r = read_file(a, got, sizeof(got));
    {
        int zeros = 1, i;
        for (i = 1234; i < 5000; i++)
            if (got[i]) zeros = 0;
        CHECK(r == 5000 && memcmp(got, buf, 1234) == 0 && zeros,
              "truncate keeps data and extends with zeros");
    }
    fd = open(a, O_WRONLY | O_TRUNC);
    close(fd);
    CHECK(stat(a, &st) == 0 && st.st_size == 0, "O_TRUNC empties the file");
    CHECK(truncate(a, 300) == 0 && stat(a, &st) == 0 && st.st_size == 300, "truncate(path)");

    /* pwrite / pread / lseek SEEK_END */
    pattern(buf, 8192, 9);
    write_file(a, buf, 8192, O_TRUNC);
    fd = open(a, O_RDWR);
    r = pwrite(fd, "XYZ", 3, 4095);
    memcpy(buf + 4095, "XYZ", 3);
    r = pread(fd, got, 8192, 0);
    CHECK(r == 8192 && memcmp(got, buf, 8192) == 0 && lseek(fd, 0, SEEK_CUR) == 0,
          "pwrite/pread do not move the offset");
    CHECK(lseek(fd, 0, SEEK_END) == 8192, "lseek SEEK_END");
    close(fd);

    /* rename file, replace existing, rename directory */
    write_file(b, (const uint8_t *)"bbb", 3, O_TRUNC);
    CHECK(rename(a, b) == 0 && stat(a, &st) != 0 && stat(b, &st) == 0 && st.st_size == 8192,
          "rename replaces an existing file");
    snprintf(d1, sizeof(d1), "%s/ops_dir1", dir);
    snprintf(d2, sizeof(d2), "%s/ops_dir2", dir);
    mkdir(d1, 0777);
    CHECK(rename(d1, d2) == 0 && stat(d2, &st) == 0 && S_ISDIR(st.st_mode), "rename directory");
    CHECK(rmdir(d2) == 0 && stat(d2, &st) != 0, "rmdir");
    CHECK(unlink(b) == 0 && stat(b, &st) != 0 && errno == ENOENT, "unlink");

    /* utime: modification time follows */
    write_file(a, (const uint8_t *)"t", 1, O_TRUNC);
    {
        struct timespec ts[2] = { { 1600000000, 0 }, { 1600000000, 0 } };
        CHECK(utimensat(AT_FDCWD, a, ts, 0) == 0 && stat(a, &st) == 0 && st.st_mtime == 1600000000,
              "utimensat sets mtime (%lld)", (long long)st.st_mtime);
    }
    unlink(a);
    return 0;
}

static void expect_errno(int rv, int want, const char *what)
{
    int e = errno;
    CHECK(rv == -1 && e == want, "%s -> %s (want %s)", what, rv == -1 ? strerror(e) : "success",
          strerror(want));
}

static int cmd_errno(const char *dir, const char *ro)
{
    char p[1024], q[1024];
    int fd;

    snprintf(p, sizeof(p), "%s/no/such/file", dir);
    expect_errno(open(p, O_RDONLY), ENOENT, "open missing");
    snprintf(p, sizeof(p), "%s/err_f", dir);
    write_file(p, (const uint8_t *)"x", 1, O_TRUNC);
    expect_errno(open(p, O_WRONLY | O_CREAT | O_EXCL, 0644), EEXIST, "O_CREAT|O_EXCL existing");
    snprintf(q, sizeof(q), "%s/err_f/x", dir);
    expect_errno(open(q, O_RDONLY), ENOTDIR, "file used as directory");
    snprintf(q, sizeof(q), "%s/err_d", dir);
    mkdir(q, 0777);
    expect_errno(mkdir(q, 0777), EEXIST, "mkdir existing");
    expect_errno(open(q, O_WRONLY), EISDIR, "open directory for writing");
    expect_errno(unlink(q), EPERM, "unlink directory");
    expect_errno(rmdir(p), ENOTDIR, "rmdir file");
    snprintf(p, sizeof(p), "%s/err_d/inner", dir);
    write_file(p, (const uint8_t *)"x", 1, O_TRUNC);
    expect_errno(rmdir(q), ENOTEMPTY, "rmdir non-empty");
    unlink(p);
    rmdir(q);
    snprintf(p, sizeof(p), "%s/err_f", dir);
    unlink(p);

    if (ro) {
        snprintf(p, sizeof(p), "%s/new_file", ro);
        expect_errno(open(p, O_WRONLY | O_CREAT, 0644), EROFS, "read-only share: create");
        snprintf(p, sizeof(p), "%s/ro.txt", ro);
        fd = open(p, O_RDONLY);
        CHECK(fd >= 0, "read-only share: read open");
        if (fd >= 0)
            close(fd);
        expect_errno(open(p, O_WRONLY), EROFS, "read-only share: open for writing");
        expect_errno(unlink(p), EROFS, "read-only share: unlink");
        snprintf(p, sizeof(p), "%s/new_dir", ro);
        expect_errno(mkdir(p, 0777), EROFS, "read-only share: mkdir");
    }
    return 0;
}

static int cmd_names(const char *dir)
{
    /* "日本語 ファイル.txt" in UTF-8 */
    static const char jp[] = "\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e \xe3\x83\x95\xe3\x82\xa1\xe3\x82\xa4\xe3\x83\xab.txt";
    static const char *names[] = { "with space.txt", "  lead and trail  .txt", jp,
                                   "\xe6\x97\xa5\xe6\x9c\xac", "a+b=c,d;e'f.txt", "UPPER.TXT", NULL };
    char p[1100], d[1024];
    struct stat st;
    unsigned i, n, found;
    DIR *dp;
    struct dirent *de;

    for (i = 0; names[i]; i++) {
        uint8_t got[64];
        ssize_t r;
        snprintf(p, sizeof(p), "%s/%s", dir, names[i]);
        write_file(p, (const uint8_t *)names[i], strlen(names[i]), O_TRUNC);
        r = read_file(p, got, sizeof(got));
        CHECK(r == (ssize_t)strlen(names[i]) && memcmp(got, names[i], (size_t)r) == 0 &&
              stat(p, &st) == 0, "name '%s'", names[i]);
    }
    /* readdir sees them with the same bytes */
    found = 0;
    dp = opendir(dir);
    while (dp && (de = readdir(dp)) != NULL)
        for (i = 0; names[i]; i++)
            if (strcmp(de->d_name, names[i]) == 0)
                found++;
    if (dp)
        closedir(dp);
    CHECK(found == 6, "readdir returns the names unchanged (%u/6)", found);
    for (i = 0; names[i]; i++) {
        snprintf(p, sizeof(p), "%s/%s", dir, names[i]);
        unlink(p);
    }

    /* 1,000 files */
    snprintf(d, sizeof(d), "%s/many", dir);
    mkdir(d, 0777);
    for (i = 0; i < 1000; i++) {
        snprintf(p, sizeof(p), "%s/file_%04u.dat", d, i);
        write_file(p, (const uint8_t *)p, strlen(p), O_TRUNC);
    }
    n = 0;
    dp = opendir(d);
    while (dp && (de = readdir(dp)) != NULL)
        if (strncmp(de->d_name, "file_", 5) == 0)
            n++;
    if (dp) {
        rewinddir(dp);
        found = 0;
        while ((de = readdir(dp)) != NULL)
            found++;
        closedir(dp);
    }
    CHECK(n == 1000 && found == 1002, "1,000 files listed (%u, after rewind %u incl . ..)", n, found);
    for (i = 0; i < 1000; i++) {
        snprintf(p, sizeof(p), "%s/file_%04u.dat", d, i);
        unlink(p);
    }
    CHECK(rmdir(d) == 0, "1,000 files removed and directory deleted");
    return 0;
}

struct par { const char *dir; unsigned id; size_t bytes; int ok; };

static void *par_thread(void *arg)
{
    struct par *t = arg;
    char p[1024];
    uint8_t *src = malloc(t->bytes), *got = malloc(t->bytes);

    t->ok = 0;
    if (!src || !got)
        return NULL;
    snprintf(p, sizeof(p), "%s/par_%u.bin", t->dir, t->id);
    pattern(src, t->bytes, 1000 + t->id);
    if (write_file(p, src, t->bytes, O_TRUNC) == 0 &&
        read_file(p, got, t->bytes) == (ssize_t)t->bytes && memcmp(src, got, t->bytes) == 0)
        t->ok = 1;
    unlink(p);
    free(src);
    free(got);
    return NULL;
}

static int cmd_parallel(const char *dir, unsigned n, unsigned mb)
{
    pthread_t th[64];
    struct par t[64];
    unsigned i, ok = 0;

    if (n > 64)
        n = 64;
    for (i = 0; i < n; i++) {
        t[i].dir = dir;
        t[i].id = i;
        t[i].bytes = (size_t)mb << 20;
        pthread_create(&th[i], NULL, par_thread, &t[i]);
    }
    for (i = 0; i < n; i++) {
        pthread_join(th[i], NULL);
        ok += t[i].ok;
    }
    CHECK(ok == n, "%u parallel writers/readers x %u MB (%u ok)", n, mb, ok);
    return 0;
}

/* positions past 4 GB; the host checks the bytes written at 4097 MB */
static int cmd_off64(const char *file)
{
    const off_t at = 4294967296LL + 123, wat = 4097LL << 20;
    char got[16];
    struct stat st;
    ssize_t r;
    int fd = open(file, O_RDWR);

    CHECK(fd >= 0 && fstat(fd, &st) == 0 && st.st_size == (5LL << 30),
          "a 5 GB file shows its size (%lld)", fd >= 0 ? (long long)st.st_size : -1LL);
    if (fd < 0)
        return 0;
    memset(got, 0, sizeof(got));
    r = pread(fd, got, 10, at);
    CHECK(r == 10 && memcmp(got, "MARK4G+123", 10) == 0, "pread at 4 GB + 123 (%zd bytes '%.10s')", r, got);
    memset(got, 0, sizeof(got));
    r = pwrite(fd, "QNX@4097MB", 10, wat);
    CHECK(r == 10 && pread(fd, got, 10, wat) == 10 && memcmp(got, "QNX@4097MB", 10) == 0,
          "pwrite at 4097 MB reads back");
    memset(got, 0, sizeof(got));
    CHECK(lseek(fd, at, SEEK_SET) == at && read(fd, got, 10) == 10 && memcmp(got, "MARK4G+123", 10) == 0 &&
          lseek(fd, 0, SEEK_CUR) == at + 10, "lseek past 4 GB, then read() moves the offset");
    close(fd);
    return 0;
}

/* read() of exactly 4 GB: the size must not be cut to its low 32 bits (= 0) */
static int cmd_read4g(const char *file)
{
    struct stat st;
    char *buf = malloc(4096);
    int fd = open(file, O_RDONLY);
    ssize_t r = -1;
    int e = 0;

    if (fd >= 0 && buf && fstat(fd, &st) == 0 && st.st_size > 0 && st.st_size <= 4096) {
        r = read(fd, buf, (size_t)1 << 32);
        e = errno;
    }
    CHECK(r == (ssize_t)st.st_size, "read() asking for 4 GB returns the whole %lld-byte file (%zd%s%s)",
          (long long)st.st_size, r, r < 0 ? ", " : "", r < 0 ? strerror(e) : "");
    if (fd >= 0)
        close(fd);
    free(buf);
    return 0;
}

static void on_sigint(int s) { (void)s; }

/* one big read(), SIGINT 20 ms after it starts: it must come back short */
static int cmd_sigint(const char *file)
{
    struct stat st;
    int go[2], res[2], status;
    pid_t pid;
    long long r = -2;
    char c;

    if (stat(file, &st) != 0 || pipe(go) != 0 || pipe(res) != 0) {
        CHECK(0, "sigint setup: %s", strerror(errno));
        return 0;
    }
    pid = fork();
    if (pid == 0) {
        struct sigaction sa;
        size_t n = (size_t)st.st_size;
        char *buf = malloc(n);
        int fd = open(file, O_RDONLY);
        long long got;
        memset(&sa, 0, sizeof(sa));
        sa.sa_handler = on_sigint;         /* no SA_RESTART: read returns */
        sigaction(SIGINT, &sa, NULL);
        if (buf)
            memset(buf, 1, n);             /* commit the buffer before timing starts */
        if (write(go[1], "x", 1) != 1)
            _exit(1);
        got = (buf && fd >= 0) ? (long long)read(fd, buf, n) : -3;
        if (write(res[1], &got, sizeof(got)) != sizeof(got))
            _exit(1);
        _exit(0);
    }
    if (read(go[0], &c, 1) == 1) {
        struct timespec ts = { 0, 20 * 1000000L };
        nanosleep(&ts, NULL);
        kill(pid, SIGINT);
    }
    waitpid(pid, &status, 0);
    if (read(res[0], &r, sizeof(r)) != sizeof(r))
        r = -4;
    /* the byte count says how far the copy got: an INFO line, not part of the result */
    CHECK(r > 0 && r < (long long)st.st_size, "SIGINT during one big read() returns early with part of the file");
    printf("INFO sigint: %lld of %lld bytes read\n", r, (long long)st.st_size);
    return 0;
}

int main(int argc, char **argv)
{
    if (argc >= 3 && strcmp(argv[1], "sweep") == 0)
        cmd_sweep(argv[2]);
    else if (argc >= 3 && strcmp(argv[1], "ops") == 0)
        cmd_ops(argv[2]);
    else if (argc >= 3 && strcmp(argv[1], "errno") == 0)
        cmd_errno(argv[2], argc > 3 ? argv[3] : NULL);
    else if (argc >= 3 && strcmp(argv[1], "names") == 0)
        cmd_names(argv[2]);
    else if (argc >= 3 && strcmp(argv[1], "names-keep") == 0) {
        /* leave "日本語 ファイル.txt" for the host to check */
        char p[1024];
        snprintf(p, sizeof(p), "%s/%s", argv[2],
                 "\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e \xe3\x83\x95\xe3\x82\xa1\xe3\x82\xa4\xe3\x83\xab.txt");
        write_file(p, (const uint8_t *)"jp", 2, O_TRUNC);
    }
    else if (argc >= 3 && strcmp(argv[1], "sigint") == 0)
        cmd_sigint(argv[2]);
    else if (argc >= 3 && strcmp(argv[1], "off64") == 0)
        cmd_off64(argv[2]);
    else if (argc >= 3 && strcmp(argv[1], "read4g") == 0)
        cmd_read4g(argv[2]);
    else if (argc >= 3 && strcmp(argv[1], "clockshift") == 0) {
        /* move the QNX clock by MS milliseconds (for the clock test) */
        struct timespec ts;
        long long ns;
        clock_gettime(CLOCK_REALTIME, &ts);
        ns = (long long)ts.tv_sec * 1000000000LL + ts.tv_nsec + atoll(argv[2]) * 1000000LL;
        ts.tv_sec = (time_t)(ns / 1000000000LL);
        ts.tv_nsec = (long)(ns % 1000000000LL);
        CHECK(clock_settime(CLOCK_REALTIME, &ts) == 0, "QNX clock moved by %s ms", argv[2]);
    }
    else if (argc >= 5 && strcmp(argv[1], "parallel") == 0)
        cmd_parallel(argv[2], (unsigned)atoi(argv[3]), (unsigned)atoi(argv[4]));
    else {
        fprintf(stderr, "usage: hgtest sweep|ops|errno|names|parallel DIR ... | off64|read4g|sigint FILE\n");
        return 2;
    }
    return fails;
}
