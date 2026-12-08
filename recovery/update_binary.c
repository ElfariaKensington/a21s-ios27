/*
 * TWRP / OrangeFox update-binary for Samsung Galaxy A21s (SM-A217F) iOS dual-boot.
 * Supports both iOS 27 (IOS_GENERATION=27) and iOS 16.5 (IOS_GENERATION=16).
 *
 * Static aarch64-linux-musl binary: parses ZIP32/ZIP64 directly (no BusyBox unzip
 * 4 GiB limit), backs up stock Android boot, embeds Stage 1 dual-boot menu,
 * allocates pinned F2FS files, streams kernel payload + Zstandard-compressed
 * (or raw) system image in a single flashable package, formats /data/ios/var16.hfs
 * on iOS 16.5 when needed, and writes/verifies the A21SIOS1 extent map.
 */
#define _GNU_SOURCE
#define _FILE_OFFSET_BITS 64

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <strings.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef HOST_TEST
#include <linux/fiemap.h>
#include <linux/fs.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#endif

#ifndef IOS_GENERATION
#define IOS_GENERATION 27
#endif

#if !defined(UNINSTALL_ONLY) || defined(HOST_TEST)
typedef struct ZSTD_DCtx_s ZSTD_DCtx;
typedef struct { const void *src; size_t size; size_t pos; } ZSTD_inBuffer;
typedef struct { void *dst; size_t size; size_t pos; } ZSTD_outBuffer;
extern ZSTD_DCtx *ZSTD_createDCtx(void);
extern size_t ZSTD_freeDCtx(ZSTD_DCtx *dctx);
extern size_t ZSTD_DCtx_setParameter(ZSTD_DCtx *dctx, int param, int value);
extern size_t ZSTD_decompressStream(ZSTD_DCtx *dctx, ZSTD_outBuffer *output, ZSTD_inBuffer *input);
extern unsigned long long ZSTD_getFrameContentSize(const void *src, size_t srcSize);
extern unsigned ZSTD_isError(size_t code);
extern const char *ZSTD_getErrorName(size_t code);
#define ZSTD_d_windowLogMax     100
#define ZSTD_CONTENTSIZE_UNKNOWN (0ULL - 1)
#define ZSTD_CONTENTSIZE_ERROR   (0ULL - 2)
#include "xz.h"
#define Z_PREFIX 1
#include "zlib/zlib.h"
#endif

#define BOOT_BYTES      37748736u
#define MAP_BYTES       65536u
#define STAGE1_MAX_BODY (BOOT_BYTES - MAP_BYTES)
#define VAR16_MIN_BYTES (1024ULL * 1024ULL * 1024ULL)
#define VAR16_BYTES     (4096ULL * 1024ULL * 1024ULL)
#define F2FS_IOCTL_MAGIC 0xf5
#define F2FS_IOC_SET_PIN_FILE _IOW(F2FS_IOCTL_MAGIC, 13, uint32_t)

#ifndef FS_COMPR_FL
#define FS_COMPR_FL     0x00000004
#endif
#ifndef FS_NOCOMP_FL
#define FS_NOCOMP_FL    0x00000400
#endif
#define VBMETA_BACKUP_BYTES 65536u
#define FLAG_SECTOR_IDX     73599ULL

static int g_out_fd = -1;
static const char *g_boot_dev = NULL;
static const char *g_ios_dir = "/data/ios";
static char g_boot_dev_buf[256];
static char g_userdata_dev_buf[256];
static char g_vbmeta_dev_buf[256];

static int scan_byname_dir(const char *dir_path, const char *part_name, char *out, size_t cap) {
    DIR *d = opendir(dir_path);
    if (!d) return -1;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (strcasecmp(de->d_name, part_name) == 0) {
            snprintf(out, cap, "%s/%s", dir_path, de->d_name);
            closedir(d);
            return 0;
        }
    }
    closedir(d);
    return -1;
}

static int resolve_part_dev(const char *part_name, char *out, size_t cap) {
    char cand[256];
    snprintf(cand, sizeof(cand), "/dev/block/by-name/%s", part_name);
    if (access(cand, F_OK) == 0) { snprintf(out, cap, "%s", cand); return 0; }
    if (scan_byname_dir("/dev/block/by-name", part_name, out, cap) == 0) return 0;

    DIR *pd = opendir("/dev/block/platform");
    if (pd) {
        struct dirent *pde;
        while ((pde = readdir(pd)) != NULL) {
            if (pde->d_name[0] == '.') continue;
            char sub[256];
            snprintf(sub, sizeof(sub), "/dev/block/platform/%s/by-name", pde->d_name);
            if (scan_byname_dir(sub, part_name, out, cap) == 0) {
                closedir(pd);
                return 0;
            }
            DIR *sd = opendir(sub);
            if (!sd) {
                char psub[256];
                snprintf(psub, sizeof(psub), "/dev/block/platform/%s", pde->d_name);
                sd = opendir(psub);
                if (sd) {
                    struct dirent *sde;
                    while ((sde = readdir(sd)) != NULL) {
                        if (sde->d_name[0] == '.') continue;
                        char sub2[320];
                        snprintf(sub2, sizeof(sub2), "/dev/block/platform/%s/%s/by-name", pde->d_name, sde->d_name);
                        if (scan_byname_dir(sub2, part_name, out, cap) == 0) {
                            closedir(sd);
                            closedir(pd);
                            return 0;
                        }
                    }
                    closedir(sd);
                }
            } else {
                closedir(sd);
            }
        }
        closedir(pd);
    }
    return -1;
}

static void ensure_boot_dev_resolved(void) {
    if (g_boot_dev && g_boot_dev[0]) return;
    if (resolve_part_dev("boot", g_boot_dev_buf, sizeof(g_boot_dev_buf)) == 0) {
        g_boot_dev = g_boot_dev_buf;
    } else {
        g_boot_dev = "/dev/block/by-name/boot";
    }
}

static void ui_print(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n < 0) return;
    if (g_out_fd >= 0) {
        char line[1100];
        int m = snprintf(line, sizeof(line), "ui_print %s\nui_print\n", buf);
        if (m > 0) (void)write(g_out_fd, line, (size_t)m);
    } else {
        fprintf(stderr, "%s\n", buf);
    }
}

static void set_progress(double p) {
    if (g_out_fd >= 0) {
        char line[64];
        int m = snprintf(line, sizeof(line), "set_progress %.4f\n", p);
        if (m > 0) (void)write(g_out_fd, line, (size_t)m);
    }
}

static void die(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    ui_print("ERROR: %s", buf);
    exit(1);
}

#if !defined(UNINSTALL_ONLY) || defined(HOST_TEST)
static inline uint16_t rd16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static inline uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static inline uint64_t rd64(const uint8_t *p) {
    return (uint64_t)rd32(p) | ((uint64_t)rd32(p + 4) << 32);
}

static inline void wr32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24);
}

static inline void wr64(uint8_t *p, uint64_t v) {
    wr32(p, (uint32_t)v);
    wr32(p + 4, (uint32_t)(v >> 32));
}

static uint64_t align_up(uint64_t v, uint64_t a) {
    return (v + a - 1) / a * a;
}
#endif

static int pread_full(int fd, void *buf, size_t n, off_t off) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    while (got < n) {
        ssize_t r = pread(fd, p + got, n - got, off + (off_t)got);
        if (r < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (r == 0) return -1;
        got += (size_t)r;
    }
    return 0;
}

static int pwrite_full(int fd, const void *buf, size_t n, off_t off) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t put = 0;
    while (put < n) {
        ssize_t r = pwrite(fd, p + put, n - put, off + (off_t)put);
        if (r < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        put += (size_t)r;
    }
    return 0;
}

#if !defined(UNINSTALL_ONLY) || defined(HOST_TEST)
/* ---- SHA-1 for Android boot image header v2 ---- */
struct sha1_ctx {
    uint32_t h[5];
    uint64_t total;
    uint8_t buf[64];
    size_t used;
};

static inline uint32_t rol32(uint32_t v, int bits) {
    return (v << bits) | (v >> (32 - bits));
}

static void sha1_block(uint32_t h[5], const uint8_t b[64]) {
    uint32_t w[80];
    for (int i = 0; i < 16; i++) {
        w[i] = ((uint32_t)b[i * 4] << 24) | ((uint32_t)b[i * 4 + 1] << 16) |
               ((uint32_t)b[i * 4 + 2] << 8) | (uint32_t)b[i * 4 + 3];
    }
    for (int i = 16; i < 80; i++) {
        w[i] = rol32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }
    uint32_t a = h[0], bb = h[1], c = h[2], d = h[3], e = h[4];
    for (int i = 0; i < 80; i++) {
        uint32_t f, k;
        if (i < 20)      { f = (bb & c) | ((~bb) & d); k = 0x5a827999u; }
        else if (i < 40) { f = bb ^ c ^ d;             k = 0x6ed9eba1u; }
        else if (i < 60) { f = (bb & c) | (bb & d) | (c & d); k = 0x8f1bbcdcu; }
        else             { f = bb ^ c ^ d;             k = 0xca62c1d6u; }
        uint32_t tmp = rol32(a, 5) + f + e + k + w[i];
        e = d; d = c; c = rol32(bb, 30); bb = a; a = tmp;
    }
    h[0] += a; h[1] += bb; h[2] += c; h[3] += d; h[4] += e;
}

static void sha1_init(struct sha1_ctx *s) {
    s->h[0] = 0x67452301u; s->h[1] = 0xefcdab89u; s->h[2] = 0x98badcfeu;
    s->h[3] = 0x10325476u; s->h[4] = 0xc3d2e1f0u;
    s->total = 0; s->used = 0;
}

static void sha1_update(struct sha1_ctx *s, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    s->total += len;
    while (len > 0) {
        size_t take = 64 - s->used;
        if (take > len) take = len;
        memcpy(s->buf + s->used, p, take);
        s->used += take; p += take; len -= take;
        if (s->used == 64) {
            sha1_block(s->h, s->buf);
            s->used = 0;
        }
    }
}

static void sha1_final(struct sha1_ctx *s, uint8_t out[20]) {
    uint64_t bits = s->total * 8u;
    uint8_t pad = 0x80;
    sha1_update(s, &pad, 1);
    pad = 0;
    while (s->used != 56) sha1_update(s, &pad, 1);
    uint8_t lenbe[8];
    for (int i = 0; i < 8; i++) lenbe[i] = (uint8_t)(bits >> (56 - 8 * i));
    sha1_update(s, lenbe, 8);
    for (int i = 0; i < 5; i++) {
        out[i * 4]     = (uint8_t)(s->h[i] >> 24);
        out[i * 4 + 1] = (uint8_t)(s->h[i] >> 16);
        out[i * 4 + 2] = (uint8_t)(s->h[i] >> 8);
        out[i * 4 + 3] = (uint8_t)s->h[i];
    }
}

static uint32_t crc32_buf(const uint8_t *p, size_t n) {
    uint32_t c = 0xffffffffu;
    while (n--) {
        c ^= *p++;
        for (int k = 0; k < 8; k++) c = (c >> 1) ^ (0xedb88320u & -(c & 1u));
    }
    return ~c;
}

/* ---- Minimal ZIP32 + ZIP64 reader (ZIP_STORED) ---- */
struct zip_entry {
    char name[256];
    uint16_t method;
    uint64_t data_off;
    uint64_t size;
};

struct zip_archive {
    int fd;
    struct zip_entry *entries;
    size_t count;
};

static void zip_open_archive(struct zip_archive *z, const char *path) {
    memset(z, 0, sizeof(*z));
    z->fd = open(path, O_RDONLY);
    if (z->fd < 0) die("Cannot open zip %s: %s", path, strerror(errno));

    struct stat st;
    if (fstat(z->fd, &st) < 0) die("fstat zip failed: %s", strerror(errno));
    uint64_t fsz = (uint64_t)st.st_size;
    size_t tail_len = fsz < 65558u ? (size_t)fsz : 65558u;
    uint8_t *tail = malloc(tail_len);
    if (!tail) die("Out of memory reading zip tail");
    if (pread_full(z->fd, tail, tail_len, (off_t)(fsz - tail_len)) < 0) die("Failed reading zip tail");

    ssize_t eocd = -1;
    for (ssize_t i = (ssize_t)tail_len - 22; i >= 0; i--) {
        if (tail[i] == 0x50 && tail[i + 1] == 0x4b && tail[i + 2] == 0x05 && tail[i + 3] == 0x06) {
            eocd = i;
            break;
        }
    }
    if (eocd < 0) die("Invalid ZIP: EOCD not found");

    uint64_t total_entries = rd16(tail + eocd + 10);
    uint64_t cd_size = rd32(tail + eocd + 12);
    uint64_t cd_off = rd32(tail + eocd + 16);

    if (total_entries == 0xffffu || cd_size == 0xffffffffu || cd_off == 0xffffffffu) {
        ssize_t loc = -1;
        for (ssize_t i = eocd - 20; i >= 0; i--) {
            if (tail[i] == 0x50 && tail[i + 1] == 0x4b && tail[i + 2] == 0x06 && tail[i + 3] == 0x07) {
                loc = i;
                break;
            }
        }
        if (loc < 0) die("ZIP64 EOCD locator missing");
        uint64_t z64_off = rd64(tail + loc + 8);
        uint8_t z64[56];
        if (pread_full(z->fd, z64, sizeof(z64), (off_t)z64_off) < 0) die("Failed reading ZIP64 EOCD");
        if (memcmp(z64, "PK\x06\x06", 4) != 0) die("Invalid ZIP64 EOCD signature");
        total_entries = rd64(z64 + 32);
        cd_size = rd64(z64 + 40);
        cd_off = rd64(z64 + 48);
    }
    free(tail);

    if (cd_size > 32u * 1024u * 1024u) die("Central directory too large");
    uint8_t *cd = malloc((size_t)cd_size);
    if (!cd) die("Out of memory reading central directory");
    if (pread_full(z->fd, cd, (size_t)cd_size, (off_t)cd_off) < 0) die("Failed reading central directory");

    z->entries = calloc((size_t)total_entries, sizeof(struct zip_entry));
    if (!z->entries) die("Out of memory allocating zip entries");

    size_t pos = 0;
    for (uint64_t idx = 0; idx < total_entries && pos + 46 <= cd_size; idx++) {
        if (memcmp(cd + pos, "PK\x01\x02", 4) != 0) die("Corrupt ZIP central directory entry");
        uint16_t method = rd16(cd + pos + 10);
        uint64_t csize = rd32(cd + pos + 20);
        uint64_t usize = rd32(cd + pos + 24);
        uint16_t fn_len = rd16(cd + pos + 28);
        uint16_t ex_len = rd16(cd + pos + 30);
        uint16_t cm_len = rd16(cd + pos + 32);
        uint64_t lhoff = rd32(cd + pos + 42);
        if (pos + 46 + fn_len + ex_len + cm_len > cd_size) die("Truncated central directory entry");

        const uint8_t *extra = cd + pos + 46 + fn_len;
        size_t ep = 0;
        while (ep + 4 <= ex_len) {
            uint16_t eid = rd16(extra + ep);
            uint16_t elen = rd16(extra + ep + 2);
            if (ep + 4 + elen > ex_len) break;
            if (eid == 0x0001) {
                size_t zp = ep + 4;
                if (usize == 0xffffffffu && zp + 8 <= ep + 4 + elen) { usize = rd64(extra + zp); zp += 8; }
                if (csize == 0xffffffffu && zp + 8 <= ep + 4 + elen) { csize = rd64(extra + zp); zp += 8; }
                if (lhoff == 0xffffffffu && zp + 8 <= ep + 4 + elen) { lhoff = rd64(extra + zp); zp += 8; }
            }
            ep += 4 + elen;
        }

        uint8_t lh[30];
        if (pread_full(z->fd, lh, sizeof(lh), (off_t)lhoff) < 0 || memcmp(lh, "PK\x03\x04", 4) != 0) {
            die("Invalid ZIP local header");
        }
        uint16_t l_fn = rd16(lh + 26);
        uint16_t l_ex = rd16(lh + 28);

        struct zip_entry *e = &z->entries[z->count++];
        size_t ncopy = fn_len < sizeof(e->name) - 1 ? fn_len : sizeof(e->name) - 1;
        memcpy(e->name, cd + pos + 46, ncopy);
        e->name[ncopy] = '\0';
        e->method = method;
        e->size = usize;
        e->data_off = lhoff + 30u + l_fn + l_ex;

        pos += 46 + fn_len + ex_len + cm_len;
    }
    free(cd);
}

static const struct zip_entry *zip_find(const struct zip_archive *z, const char *name) {
    for (size_t i = 0; i < z->count; i++) {
        if (strcmp(z->entries[i].name, name) == 0) return &z->entries[i];
    }
    return NULL;
}

static uint8_t *zip_read_mem(const struct zip_archive *z, const struct zip_entry *e) {
    if (e->method != 0) die("Unsupported compression method %u for %s (must be stored)", e->method, e->name);
    if (e->size > 64u * 1024u * 1024u) die("Entry %s too large for memory", e->name);
    uint8_t *buf = malloc((size_t)e->size);
    if (!buf) die("Out of memory reading %s", e->name);
    if (pread_full(z->fd, buf, (size_t)e->size, (off_t)e->data_off) < 0) die("Failed reading %s", e->name);
    return buf;
}

/* ---- F2FS pinned allocation & FIEMAP ---- */
struct ext_rec {
    uint64_t logical, phys, len;
};

static int alloc_pinned_file(const char *path, uint64_t size_aligned) {
    (void)unlink(path);
    int fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (fd < 0) die("Cannot create %s: %s", path, strerror(errno));
#ifndef HOST_TEST
    {
        int fl = 0;
        if (ioctl(fd, FS_IOC_GETFLAGS, &fl) == 0) {
            fl = (fl & ~FS_COMPR_FL) | FS_NOCOMP_FL;
            (void)ioctl(fd, FS_IOC_SETFLAGS, &fl);
        }
    }
    uint32_t pin = 1;
    if (ioctl(fd, F2FS_IOC_SET_PIN_FILE, &pin) < 0) {
        die("F2FS_IOC_SET_PIN_FILE failed on %s: %s", path, strerror(errno));
    }
    if (fallocate(fd, 0, 0, (off_t)size_aligned) < 0) {
        die("fallocate(%llu) failed on %s: %s", (unsigned long long)size_aligned, path, strerror(errno));
    }
#else
    if (ftruncate(fd, (off_t)size_aligned) < 0) die("ftruncate failed");
#endif
    (void)fsync(fd);
    return fd;
}

static void stream_zip_to_pinned(const struct zip_archive *z, const struct zip_entry *e,
                                 const char *dst_path, uint64_t *out_size,
                                 double prog_start, double prog_end) {
    if (e->method != 0) die("Entry %s must be ZIP_STORED (uncompressed)", e->name);
    uint64_t size_aligned = align_up(e->size, 4096u);
    int dst = alloc_pinned_file(dst_path, size_aligned);

    const size_t CHUNK = 4u * 1024u * 1024u;
    uint8_t *buf = malloc(CHUNK);
    if (!buf) die("Out of memory allocating stream buffer");

    uint64_t off = 0;
    while (off < e->size) {
        size_t take = CHUNK;
        if (e->size - off < take) take = (size_t)(e->size - off);
        if (pread_full(z->fd, buf, take, (off_t)(e->data_off + off)) < 0) {
            die("Read failed from zip for %s", e->name);
        }
        size_t wlen = (size_t)align_up(take, 4096u);
        if (wlen > take) memset(buf + take, 0, wlen - take);
        if (pwrite_full(dst, buf, wlen, (off_t)off) < 0) {
            die("Write failed to %s: %s", dst_path, strerror(errno));
        }
        off += take;
        if (e->size > 0) {
            set_progress(prog_start + (prog_end - prog_start) * ((double)off / (double)e->size));
        }
    }
    free(buf);
    if (fsync(dst) < 0) die("fsync failed on %s: %s", dst_path, strerror(errno));
    close(dst);
    *out_size = size_aligned;
}

static void stream_zstd_zip_to_pinned(const struct zip_archive *z, const struct zip_entry *e,
                                      const char *dst_path, uint64_t *out_size,
                                      double prog_start, double prog_end) {
    if (e->method != 0) die("Entry %s must be ZIP_STORED", e->name);
    if (e->size < 18) die("Truncated zstd stream %s", e->name);

    uint8_t hdr[32];
    size_t hdr_len = e->size < sizeof(hdr) ? (size_t)e->size : sizeof(hdr);
    if (pread_full(z->fd, hdr, hdr_len, (off_t)e->data_off) < 0) {
        die("Failed reading zstd frame header from %s", e->name);
    }
    unsigned long long raw_ull = ZSTD_getFrameContentSize(hdr, hdr_len);
    if (raw_ull == ZSTD_CONTENTSIZE_UNKNOWN || raw_ull == ZSTD_CONTENTSIZE_ERROR || raw_ull == 0) {
        die("Invalid or unknown zstd frame content size in %s", e->name);
    }
    uint64_t raw_size = (uint64_t)raw_ull;
    uint64_t size_aligned = align_up(raw_size, 4096u);
    int dst = alloc_pinned_file(dst_path, size_aligned);

    ZSTD_DCtx *dctx = ZSTD_createDCtx();
    if (!dctx) die("Out of memory creating ZSTD_DCtx");
    /* Allow up to 256 MiB window (1 << 28) — safe on 3 GB / 4 GB Galaxy A21s in TWRP. */
    size_t pr = ZSTD_DCtx_setParameter(dctx, ZSTD_d_windowLogMax, 30);
    if (ZSTD_isError(pr)) die("ZSTD_DCtx_setParameter failed: %s", ZSTD_getErrorName(pr));

    const size_t IN_CAP = 2u * 1024u * 1024u;
    const size_t OUT_CAP = 4u * 1024u * 1024u;
    uint8_t *in_buf = malloc(IN_CAP);
    uint8_t *out_buf = malloc(OUT_CAP + 4096u);
    if (!in_buf || !out_buf) die("Out of memory allocating zstd I/O buffers");

    uint64_t comp_off = 0;
    uint64_t raw_written = 0;
    size_t out_fill = 0;
    size_t last_ret = 1;

    while (comp_off < e->size) {
        size_t take = IN_CAP;
        if (e->size - comp_off < take) take = (size_t)(e->size - comp_off);
        if (pread_full(z->fd, in_buf, take, (off_t)(e->data_off + comp_off)) < 0) {
            die("Read failed from zip for %s", e->name);
        }
        comp_off += take;

        ZSTD_inBuffer zin = { in_buf, take, 0 };
        while (zin.pos < zin.size) {
            ZSTD_outBuffer zout = { out_buf + out_fill, OUT_CAP - out_fill, 0 };
            size_t ret = ZSTD_decompressStream(dctx, &zout, &zin);
            if (ZSTD_isError(ret)) {
                die("Zstd decompression error in %s: %s", e->name, ZSTD_getErrorName(ret));
            }
            last_ret = ret;
            out_fill += zout.pos;

            if (out_fill == OUT_CAP) {
                if (raw_written + out_fill > raw_size) die("Zstd stream exceeded declared size");
                if (pwrite_full(dst, out_buf, out_fill, (off_t)raw_written) < 0) {
                    die("Write failed to %s: %s", dst_path, strerror(errno));
                }
                raw_written += out_fill;
                out_fill = 0;
            }
        }
        if (e->size > 0) {
            set_progress(prog_start + (prog_end - prog_start) * ((double)comp_off / (double)e->size));
        }
    }

    if (last_ret != 0) die("Incomplete zstd frame in %s (trailing state=%zu)", e->name, last_ret);
    if (out_fill > 0) {
        if (raw_written + out_fill > raw_size) die("Zstd tail exceeded declared size");
        size_t wlen = (size_t)align_up(out_fill, 4096u);
        if (wlen > out_fill) memset(out_buf + out_fill, 0, wlen - out_fill);
        if (pwrite_full(dst, out_buf, wlen, (off_t)raw_written) < 0) {
            die("Write failed to %s: %s", dst_path, strerror(errno));
        }
        raw_written += out_fill;
    }
    if (raw_written != raw_size) {
        die("Zstd size mismatch on %s (%llu != %llu)", e->name,
            (unsigned long long)raw_written, (unsigned long long)raw_size);
    }

    free(out_buf);
    free(in_buf);
    ZSTD_freeDCtx(dctx);
    if (fsync(dst) < 0) die("fsync failed on %s: %s", dst_path, strerror(errno));
    close(dst);
    *out_size = size_aligned;
}

static int xz_decode_vli(const uint8_t *buf, size_t len, size_t *pos, uint64_t *val) {
    if (*pos >= len) return -1;
    uint64_t out = 0;
    unsigned shift = 0;
    while (*pos < len) {
        uint8_t b = buf[(*pos)++];
        out |= (uint64_t)(b & 0x7Fu) << shift;
        if ((b & 0x80u) == 0) {
            *val = out;
            return 0;
        }
        shift += 7;
        if (shift >= 63) return -1;
    }
    return -1;
}

static uint64_t xz_zip_uncompressed_size(const struct zip_archive *z, const struct zip_entry *e) {
    if (e->size < 32) die("Truncated xz stream %s", e->name);
    uint8_t hdr[6], ftr[12];
    if (pread_full(z->fd, hdr, sizeof(hdr), (off_t)e->data_off) < 0) {
        die("Failed reading xz header from %s", e->name);
    }
    static const uint8_t XZ_MAGIC[6] = { 0xFD, '7', 'z', 'X', 'Z', 0x00 };
    if (memcmp(hdr, XZ_MAGIC, 6) != 0) die("Invalid xz header magic in %s", e->name);

    uint64_t end_off = e->size;
    while (end_off >= 32) {
        if (pread_full(z->fd, ftr, sizeof(ftr), (off_t)(e->data_off + end_off - 12)) < 0) {
            die("Failed reading xz footer from %s", e->name);
        }
        if (ftr[10] == 'Y' && ftr[11] == 'Z') break;
        if (ftr[8] == 0 && ftr[9] == 0 && ftr[10] == 0 && ftr[11] == 0) {
            end_off -= 4;
            continue;
        }
        die("Invalid xz stream footer magic in %s", e->name);
    }
    if (end_off < 32) die("Missing xz stream footer in %s", e->name);

    uint32_t bw_words = (uint32_t)ftr[4] | ((uint32_t)ftr[5] << 8)
                      | ((uint32_t)ftr[6] << 16) | ((uint32_t)ftr[7] << 24);
    uint64_t idx_size = ((uint64_t)bw_words + 1ULL) * 4ULL;
    if (idx_size + 24ULL > end_off || idx_size > 16ULL * 1024ULL * 1024ULL) {
        die("Invalid xz backward index size (%llu) in %s", (unsigned long long)idx_size, e->name);
    }

    uint8_t *idx_buf = malloc((size_t)idx_size);
    if (!idx_buf) die("Out of memory reading xz index");
    if (pread_full(z->fd, idx_buf, (size_t)idx_size, (off_t)(e->data_off + end_off - 12ULL - idx_size)) < 0) {
        die("Failed reading xz index from %s", e->name);
    }
    if (idx_buf[0] != 0x00) die("Corrupt xz index indicator in %s", e->name);

    size_t pos = 1;
    uint64_t nrecs = 0;
    if (xz_decode_vli(idx_buf, (size_t)idx_size, &pos, &nrecs) < 0) {
        die("Corrupt xz index record count in %s", e->name);
    }
    uint64_t total_uncomp = 0;
    for (uint64_t i = 0; i < nrecs; i++) {
        uint64_t unpadded = 0, uncomp = 0;
        if (xz_decode_vli(idx_buf, (size_t)idx_size, &pos, &unpadded) < 0 ||
            xz_decode_vli(idx_buf, (size_t)idx_size, &pos, &uncomp) < 0) {
            die("Corrupt xz index record %llu in %s", (unsigned long long)i, e->name);
        }
        total_uncomp += uncomp;
    }
    free(idx_buf);
    if (total_uncomp == 0) die("Empty xz uncompressed size in %s", e->name);
    return total_uncomp;
}

static void stream_xz_zip_to_pinned(const struct zip_archive *z, const struct zip_entry *e,
                                    const char *dst_path, uint64_t *out_size,
                                    double prog_start, double prog_end) {
    if (e->method != 0) die("Entry %s must be ZIP_STORED", e->name);
    uint64_t raw_size = xz_zip_uncompressed_size(z, e);
    uint64_t size_aligned = align_up(raw_size, 4096u);
    int dst = alloc_pinned_file(dst_path, size_aligned);

    xz_crc32_init();
    xz_crc64_init();
    struct xz_dec *xdec = xz_dec_init(XZ_DYNALLOC, 1u << 27);
    if (!xdec) die("Out of memory creating xz_dec");

    const size_t IN_CAP = 2u * 1024u * 1024u;
    const size_t OUT_CAP = 4u * 1024u * 1024u;
    uint8_t *in_buf = malloc(IN_CAP);
    uint8_t *out_buf = malloc(OUT_CAP + 4096u);
    if (!in_buf || !out_buf) die("Out of memory allocating xz I/O buffers");

    uint64_t comp_off = 0;
    uint64_t raw_written = 0;
    size_t out_fill = 0;
    int stream_ended = 0;

    while (comp_off < e->size && !stream_ended) {
        size_t take = IN_CAP;
        if (e->size - comp_off < take) take = (size_t)(e->size - comp_off);
        if (pread_full(z->fd, in_buf, take, (off_t)(e->data_off + comp_off)) < 0) {
            die("Read failed from zip for %s", e->name);
        }
        comp_off += take;

        struct xz_buf xb;
        xb.in = in_buf;
        xb.in_pos = 0;
        xb.in_size = take;

        while (xb.in_pos < xb.in_size) {
            xb.out = out_buf + out_fill;
            xb.out_pos = 0;
            xb.out_size = OUT_CAP - out_fill;

            enum xz_ret ret = xz_dec_run(xdec, &xb);
            out_fill += xb.out_pos;

            if (out_fill == OUT_CAP) {
                if (raw_written + out_fill > raw_size) die("XZ stream exceeded declared size");
                if (pwrite_full(dst, out_buf, out_fill, (off_t)raw_written) < 0) {
                    die("Write failed to %s: %s", dst_path, strerror(errno));
                }
                raw_written += out_fill;
                out_fill = 0;
            }

            if (ret == XZ_STREAM_END) {
                for (size_t k = xb.in_pos; k < xb.in_size; k++) {
                    if (in_buf[k] != 0) die("Unexpected trailing data after XZ_STREAM_END in %s", e->name);
                }
                stream_ended = 1;
                break;
            }
            if (ret != XZ_OK) {
                die("XZ decompression error (%d) in %s", (int)ret, e->name);
            }
        }
        if (e->size > 0) {
            set_progress(prog_start + (prog_end - prog_start) * ((double)comp_off / (double)e->size));
        }
    }

    if (!stream_ended) die("Incomplete xz stream in %s", e->name);
    if (out_fill > 0) {
        if (raw_written + out_fill > raw_size) die("XZ tail exceeded declared size");
        size_t wlen = (size_t)align_up(out_fill, 4096u);
        if (wlen > out_fill) memset(out_buf + out_fill, 0, wlen - out_fill);
        if (pwrite_full(dst, out_buf, wlen, (off_t)raw_written) < 0) {
            die("Write failed to %s: %s", dst_path, strerror(errno));
        }
        raw_written += out_fill;
    }
    if (raw_written != raw_size) {
        die("XZ size mismatch on %s (%llu != %llu)", e->name,
            (unsigned long long)raw_written, (unsigned long long)raw_size);
    }

    free(out_buf);
    free(in_buf);
    xz_dec_end(xdec);
    if (fsync(dst) < 0) die("fsync failed on %s: %s", dst_path, strerror(errno));
    close(dst);
    *out_size = size_aligned;
}

#if IOS_GENERATION == 16
static void ensure_var16_hfs(const struct zip_archive *z, const struct zip_entry *e_tpl,
                             const char *var_path, uint64_t *out_size) {
    struct stat st;
    if (stat(var_path, &st) == 0 && (uint64_t)st.st_size >= VAR16_MIN_BYTES &&
        ((uint64_t)st.st_size % 4096ULL) == 0) {
        ui_print("Keeping existing /data/ios/var16.hfs (%llu MiB user data)...",
                 (unsigned long long)((uint64_t)st.st_size >> 20));
        *out_size = (uint64_t)st.st_size;
        return;
    }
    if (!e_tpl) die("Missing var16.template in zip to format /data/ios/var16.hfs");
    uint8_t *tpl = zip_read_mem(z, e_tpl);
    if (e_tpl->size < 12 || memcmp(tpl, "HFSJ4G\x00\x01", 8) != 0) {
        die("Invalid var16.template header");
    }
    uint32_t nruns = rd32(tpl + 8);
    ui_print("Creating persistent 4 GiB HFS+J /data/ios/var16.hfs...");
    int fd = alloc_pinned_file(var_path, VAR16_BYTES);

    /* Zero entire 4 GiB var16.hfs sequentially in 4 MiB chunks so zero unwritten F2FS extents remain. */
    size_t zchunk = 4u * 1024u * 1024u;
    uint8_t *zbuf = calloc(1, zchunk);
    if (!zbuf) die("Out of memory allocating zero buffer");
#ifdef HOST_TEST
    for (uint64_t off = 0; off < 16ULL * 1024ULL * 1024ULL; off += zchunk) {
        if (pwrite_full(fd, zbuf, zchunk, (off_t)off) < 0) die("Failed zeroing var16 header");
    }
    if (pwrite_full(fd, zbuf, zchunk, (off_t)(VAR16_BYTES - zchunk)) < 0) die("Failed zeroing var16 tail");
#else
    for (uint64_t off = 0; off < VAR16_BYTES; off += zchunk) {
        size_t take = (VAR16_BYTES - off < zchunk) ? (size_t)(VAR16_BYTES - off) : zchunk;
        if (pwrite_full(fd, zbuf, take, (off_t)off) < 0) die("Failed zeroing var16.hfs");
        set_progress(0.90 + 0.07 * ((double)(off + take) / (double)VAR16_BYTES));
    }
#endif
    free(zbuf);

    size_t pos = 12;
    for (uint32_t i = 0; i < nruns; i++) {
        if (pos + 8 > e_tpl->size) die("Truncated var16.template run header");
        uint32_t start_blk = rd32(tpl + pos);
        uint32_t blen = rd32(tpl + pos + 4);
        pos += 8;
        if (pos + blen > e_tpl->size) die("Truncated var16.template run payload");
        uint64_t woff = (uint64_t)start_blk * 4096ULL;
        if (woff + blen > VAR16_BYTES) die("var16.template run out of bounds");
        if (pwrite_full(fd, tpl + pos, blen, (off_t)woff) < 0) die("Failed writing HFS+J metadata run");
        pos += blen;
    }
    free(tpl);
    if (fsync(fd) < 0) die("fsync failed on %s: %s", var_path, strerror(errno));
    close(fd);
    *out_size = VAR16_BYTES;
}
#endif

static size_t collect_extents(const char *path, uint64_t size_aligned, uint64_t align_req,
                              struct ext_rec *out, size_t max_ext) {
#ifdef HOST_TEST
    (void)path;
    (void)align_req;
    if (max_ext < 1) die("Extent buffer full");
    out[0].logical = 0;
    out[0].phys = 4096u * 1024u;
    out[0].len = size_aligned;
    return 1;
#else
    int fd = open(path, O_RDONLY);
    if (fd < 0) die("Cannot reopen %s for FIEMAP: %s", path, strerror(errno));
    (void)fsync(fd);

    enum { BATCH = 512 };
    size_t fsz = sizeof(struct fiemap) + BATCH * sizeof(struct fiemap_extent);
    struct fiemap *fm = calloc(1, fsz);
    if (!fm) die("Out of memory for FIEMAP");

    size_t count = 0;
    uint64_t start = 0;
    uint64_t left = size_aligned;
    for (;;) {
        memset(fm, 0, fsz);
        fm->fm_start = start;
        fm->fm_length = ~0ULL;
        fm->fm_flags = FIEMAP_FLAG_SYNC;
        fm->fm_extent_count = BATCH;
        if (ioctl(fd, FS_IOC_FIEMAP, fm) < 0) die("FS_IOC_FIEMAP failed on %s: %s", path, strerror(errno));
        if (fm->fm_mapped_extents == 0) break;

        int last = 0;
        for (uint32_t i = 0; i < fm->fm_mapped_extents; i++) {
            struct fiemap_extent *fe = &fm->fm_extents[i];
            if (fe->fe_flags & (FIEMAP_EXTENT_DELALLOC | FIEMAP_EXTENT_NOT_ALIGNED |
                                FIEMAP_EXTENT_DATA_INLINE | FIEMAP_EXTENT_ENCODED)) {
                die("Unusable F2FS extent flags 0x%x on %s", fe->fe_flags, path);
            }
            if (left > 0) {
                uint64_t len = fe->fe_length < left ? fe->fe_length : left;
                if ((fe->fe_logical % align_req) != 0 || (fe->fe_physical % align_req) != 0 || (len % align_req) != 0) {
                    die("Unaligned extent on %s (requires %llu-byte alignment)", path, (unsigned long long)align_req);
                }
                if (count >= max_ext) die("Too many extents (>%zu) on %s", max_ext, path);
                out[count].logical = fe->fe_logical;
                out[count].phys = fe->fe_physical;
                out[count].len = len;
                count++;
                left -= len;
            }
            start = fe->fe_logical + fe->fe_length;
            if (fe->fe_flags & FIEMAP_EXTENT_LAST) last = 1;
        }
        if (last || left == 0) break;
    }
    free(fm);
    close(fd);
    if (left != 0) die("Extents did not cover full file %s (%llu bytes missing)", path, (unsigned long long)left);
    return count;
#endif
}

/* ---- Universal Android boot.img (v0/v1/v2 + second + recovery_dtbo + Image.gz + CONFIG_EFI 2-word) ---- */
static uint8_t *gunzip_kernel_if_needed(const uint8_t *kbuf, uint32_t ksize, uint32_t *out_ksize, int *was_gzip) {
    *was_gzip = 0;
    if (ksize >= 18 && kbuf[0] == 0x1f && kbuf[1] == 0x8b) {
        *was_gzip = 1;
        size_t cap = 64u * 1024u * 1024u;
        uint8_t *out = malloc(cap);
        if (!out) die("Out of memory decompressing Image.gz kernel");
        z_stream zs;
        memset(&zs, 0, sizeof(zs));
        zs.next_in = (Bytef *)(uintptr_t)kbuf;
        zs.avail_in = ksize;
        zs.next_out = out;
        zs.avail_out = (uInt)cap;
        if (inflateInit2(&zs, 16 + MAX_WBITS) != Z_OK) die("inflateInit2 failed on Image.gz");
        int zrc = inflate(&zs, Z_FINISH);
        size_t total = zs.total_out;
        inflateEnd(&zs);
        if (zrc != Z_STREAM_END || total < 0x40) die("Failed decompressing Image.gz kernel (rc=%d len=%zu)", zrc, total);
        /* Note: some stock kernels append concatenated DTB right after Image.gz inside the kernel slot; preserve if present! */
        size_t consumed = ksize - zs.avail_in;
        if (consumed < ksize) {
            size_t tail = ksize - consumed;
            if (total + tail <= cap && kbuf[consumed] == 0xd0 && kbuf[consumed + 1] == 0x0d &&
                kbuf[consumed + 2] == 0xfe && kbuf[consumed + 3] == 0xed) {
                memcpy(out + total, kbuf + consumed, tail);
                total += tail;
            }
        }
        *out_ksize = (uint32_t)total;
        return out;
    }
    uint8_t *copy = malloc(ksize);
    if (!copy) die("Out of memory copying kernel");
    memcpy(copy, kbuf, ksize);
    *out_ksize = ksize;
    return copy;
}

static void compute_boot_sha1(uint32_t hv,
                              const uint8_t *kern, uint32_t ksize,
                              const uint8_t *ramd, uint32_t rsize,
                              const uint8_t *sec,  uint32_t ssize,
                              const uint8_t *rdtbo, uint32_t rdtbo_size,
                              const uint8_t *dtb,  uint32_t dtb_size,
                              uint8_t digest[20]) {
    struct sha1_ctx s1;
    uint8_t len_le[4];
    sha1_init(&s1);
    if (ksize > 0) sha1_update(&s1, kern, ksize);
    wr32(len_le, ksize); sha1_update(&s1, len_le, 4);
    if (rsize > 0) sha1_update(&s1, ramd, rsize);
    wr32(len_le, rsize); sha1_update(&s1, len_le, 4);
    if (ssize > 0) sha1_update(&s1, sec, ssize);
    wr32(len_le, ssize); sha1_update(&s1, len_le, 4);
    if (hv >= 1) {
        if (rdtbo_size > 0) sha1_update(&s1, rdtbo, rdtbo_size);
        wr32(len_le, rdtbo_size); sha1_update(&s1, len_le, 4);
    }
    if (hv >= 2) {
        if (dtb_size > 0) sha1_update(&s1, dtb, dtb_size);
        wr32(len_le, dtb_size); sha1_update(&s1, len_le, 4);
    }
    sha1_final(&s1, digest);
}

static int is_stage1_embedded_boot(const uint8_t *cur_boot, size_t cur_len, uint64_t *out_prev_soff) {
    if (cur_len < 4096 || memcmp(cur_boot, "ANDROID!", 8) != 0) return 0;
    uint32_t ksize = rd32(cur_boot + 8);
    uint32_t ps    = rd32(cur_boot + 36);
    if (ps < 2048 || (ps & (ps - 1)) != 0 || (uint64_t)ps + ksize > cur_len || ksize < 0x40) return 0;
    const uint8_t *k = cur_boot + ps;
    uint32_t insn0 = rd32(k);
    if ((insn0 >> 26) != 5u) return 0;
    uint64_t maybe_entry = (uint64_t)(insn0 & 0x03ffffffu) << 2;
    if (maybe_entry < 0x40 || maybe_entry - 0x40 + 0x30 > ksize) return 0;
    uint64_t prev_soff = maybe_entry - 0x40;
    if (rd32(k + prev_soff + 0x24) != 0x44424d45u) return 0;
    if (out_prev_soff) *out_prev_soff = prev_soff;
    return 1;
}

static void recover_clean_stock_boot(const uint8_t *cur_boot, size_t cur_len, uint8_t *out_stock) {
    if (cur_len < BOOT_BYTES) die("Boot image smaller than 36 MiB");
    if (memcmp(cur_boot, "ANDROID!", 8) != 0) die("Boot image does not start with ANDROID!");

    uint64_t prev_soff = 0;
    if (!is_stage1_embedded_boot(cur_boot, cur_len, &prev_soff)) {
        /* Untouched stock boot image: preserve byte-for-byte (including Image.gz / AVB footer), clearing only our 64 KiB tail. */
        memcpy(out_stock, cur_boot, BOOT_BYTES);
        memset(out_stock + STAGE1_MAX_BODY, 0, MAP_BYTES);
        return;
    }

    uint32_t ksize = rd32(cur_boot + 8);
    uint32_t rsize = rd32(cur_boot + 16);
    uint32_t ssize = rd32(cur_boot + 24);
    uint32_t ps    = rd32(cur_boot + 36);
    uint32_t hv    = rd32(cur_boot + 40);
    if (hv > 2 || ps < 2048 || (ps & (ps - 1)) != 0) {
        memcpy(out_stock, cur_boot, BOOT_BYTES);
        memset(out_stock + STAGE1_MAX_BODY, 0, MAP_BYTES);
        return;
    }

    uint32_t rdtbo_size = (hv >= 1) ? rd32(cur_boot + 1632) : 0;
    uint32_t dtb_size   = (hv >= 2) ? rd32(cur_boot + 1648) : 0;
    uint64_t koff  = ps;
    uint64_t roff  = koff + align_up(ksize, ps);
    uint64_t soff  = roff + align_up(rsize, ps);
    uint64_t rdoff = soff + align_up(ssize, ps);
    uint64_t doff  = rdoff + ((hv >= 1) ? align_up(rdtbo_size, ps) : 0);
    if (doff + dtb_size > cur_len) {
        memcpy(out_stock, cur_boot, BOOT_BYTES);
        memset(out_stock + STAGE1_MAX_BODY, 0, MAP_BYTES);
        return;
    }

    const uint8_t *orig_kernel = cur_boot + koff;
    uint32_t real_insn0 = rd32(orig_kernel + prev_soff + 0x20);
    int has_word1       = (rd32(orig_kernel + prev_soff + 0x2c) == 0x32564245u);
    uint32_t real_insn1 = has_word1 ? rd32(orig_kernel + prev_soff + 0x28) : rd32(orig_kernel + 4);
    uint32_t real_ksize = (uint32_t)prev_soff;

    uint8_t *clean_kernel = malloc(real_ksize);
    if (!clean_kernel) die("Out of memory recovering clean kernel");
    memcpy(clean_kernel, orig_kernel, real_ksize);
    wr32(clean_kernel, real_insn0);
    if (has_word1 && real_ksize >= 8) wr32(clean_kernel + 4, real_insn1);

    const uint8_t *ramdisk = cur_boot + roff;
    const uint8_t *second  = cur_boot + soff;
    const uint8_t *rdtbo   = cur_boot + rdoff;
    const uint8_t *dtb     = cur_boot + doff;

    memset(out_stock, 0, BOOT_BYTES);
    memcpy(out_stock, cur_boot, ps);
    wr32(out_stock + 8, real_ksize);
    wr32(out_stock + 16, rsize);

    uint64_t pos = ps;
    memcpy(out_stock + pos, clean_kernel, real_ksize); pos += align_up(real_ksize, ps);
    if (rsize > 0) { memcpy(out_stock + pos, ramdisk, rsize); pos += align_up(rsize, ps); }
    if (ssize > 0) { memcpy(out_stock + pos, second, ssize);  pos += align_up(ssize, ps); }
    if (hv >= 1) {
        if (rdtbo_size > 0) {
            wr64(out_stock + 1636, pos);
            memcpy(out_stock + pos, rdtbo, rdtbo_size);
            pos += align_up(rdtbo_size, ps);
        } else {
            wr64(out_stock + 1636, 0);
        }
    }
    if (hv >= 2 && dtb_size > 0) {
        memcpy(out_stock + pos, dtb, dtb_size);
        pos += align_up(dtb_size, ps);
    }

    uint8_t digest[20];
    compute_boot_sha1(hv, clean_kernel, real_ksize, ramdisk, rsize, second, ssize, rdtbo, rdtbo_size, dtb, dtb_size, digest);
    memcpy(out_stock + 576, digest, 20);
    memset(out_stock + 596, 0, 12);
    if (pos + 16 <= STAGE1_MAX_BODY) memcpy(out_stock + pos, "SEANDROIDENFORCE", 16);
    free(clean_kernel);
}

static void build_stage1_boot(const uint8_t *stock, size_t stock_len,
                              const uint8_t *stage1, size_t stage1_len,
                              uint8_t *out_boot) {
    if (stock_len < BOOT_BYTES) die("Stock boot image smaller than 36 MiB");
    if (memcmp(stock, "ANDROID!", 8) != 0) die("Boot image does not start with ANDROID!");

    uint32_t raw_ksize = rd32(stock + 8);
    uint32_t rsize     = rd32(stock + 16);
    uint32_t ssize     = rd32(stock + 24);
    uint32_t ps        = rd32(stock + 36);
    uint32_t hv        = rd32(stock + 40);
    if (hv > 2 || ps < 2048 || (ps & (ps - 1)) != 0) {
        die("Unsupported Android boot header (hv=%u ps=%u)", hv, ps);
    }

    uint32_t rdtbo_size = (hv >= 1) ? rd32(stock + 1632) : 0;
    uint32_t dtb_size   = (hv >= 2) ? rd32(stock + 1648) : 0;
    uint64_t koff  = ps;
    uint64_t roff  = koff + align_up(raw_ksize, ps);
    uint64_t soff  = roff + align_up(rsize, ps);
    uint64_t rdoff = soff + align_up(ssize, ps);
    uint64_t doff  = rdoff + ((hv >= 1) ? align_up(rdtbo_size, ps) : 0);
    if (doff + dtb_size > stock_len) die("Corrupt boot offsets (hv=%u)", hv);

    uint32_t ksize = 0;
    int was_gzip = 0;
    uint8_t *kern_buf = gunzip_kernel_if_needed(stock + koff, raw_ksize, &ksize, &was_gzip);
    if (was_gzip) {
        ui_print("Unpacked Image.gz kernel (%u -> %u bytes)", raw_ksize, ksize);
    }
    if (ksize < 0x40 || memcmp(kern_buf + 0x38, "ARMd", 4) != 0) {
        free(kern_buf);
        die("Android kernel is not an ARM64 Linux Image (missing ARM64 magic at +0x38)");
    }

    uint32_t real_ksize = ksize;
    uint32_t orig_insn0 = rd32(kern_buf);
    uint32_t orig_insn1 = rd32(kern_buf + 4);
    int valid_entry = ((orig_insn0 >> 26) == 5u) ||
                      (kern_buf[0] == 'M' && kern_buf[1] == 'Z' && ((orig_insn1 >> 26) == 5u));
    if (!valid_entry) {
        free(kern_buf);
        die("Unrecognized ARM64 kernel entry words (%08x %08x)", orig_insn0, orig_insn1);
    }

    /* If kernel already had Stage 1 embedded, recover clean 2-word entry first. */
    if ((orig_insn0 >> 26) == 5u) {
        uint64_t maybe_entry = (uint64_t)(orig_insn0 & 0x03ffffffu) << 2;
        if (maybe_entry >= 0x40 && maybe_entry - 0x40 + 0x30 <= ksize) {
            uint64_t prev_soff = maybe_entry - 0x40;
            if (rd32(kern_buf + prev_soff + 0x24) == 0x44424d45u) {
                orig_insn0 = rd32(kern_buf + prev_soff + 0x20);
                if (rd32(kern_buf + prev_soff + 0x2c) == 0x32564245u) {
                    orig_insn1 = rd32(kern_buf + prev_soff + 0x28);
                }
                real_ksize = (uint32_t)prev_soff;
            }
        }
    }

    uint64_t s_off = align_up(real_ksize, 64u);
    uint64_t new_ksize = s_off + stage1_len;
    uint64_t entry = s_off + 0x40u;
    if (entry >= (1ULL << 27)) {
        free(kern_buf);
        die("Kernel too large to branch to Stage 1");
    }

    uint8_t *new_kernel = calloc(1, (size_t)new_ksize);
    if (!new_kernel) die("Out of memory building Stage 1 kernel");
    memcpy(new_kernel, kern_buf, real_ksize);
    free(kern_buf);
    memcpy(new_kernel + s_off, stage1, stage1_len);
    wr32(new_kernel + s_off + 0x20, orig_insn0);
    wr32(new_kernel + s_off + 0x24, 0x44424d45u);
    wr32(new_kernel + s_off + 0x28, orig_insn1);
    wr32(new_kernel + s_off + 0x2c, 0x32564245u);
    wr32(new_kernel, 0x14000000u | (uint32_t)(entry >> 2));

    const uint8_t *ramdisk = stock + roff;
    const uint8_t *second  = stock + soff;
    const uint8_t *rdtbo   = stock + rdoff;
    const uint8_t *dtb     = stock + doff;
    if (hv >= 2 && dtb_size > 0) {
        int ok_dt_tbl = (dtb_size >= 4 && dtb[0] == 0xd7 && dtb[1] == 0xb7 && dtb[2] == 0xab && dtb[3] == 0x1e);
        int ok_fdt    = (dtb_size >= 4 && dtb[0] == 0xd0 && dtb[1] == 0x0d && dtb[2] == 0xfe && dtb[3] == 0xed);
        if (!ok_dt_tbl && !ok_fdt) {
            free(new_kernel);
            die("Invalid DTB magic in v2 boot image (%02x%02x%02x%02x)", dtb[0], dtb[1], dtb[2], dtb[3]);
        }
    }

    memset(out_boot, 0, STAGE1_MAX_BODY);
    memcpy(out_boot, stock, ps);
    wr32(out_boot + 8, (uint32_t)new_ksize);
    wr32(out_boot + 16, rsize);

    uint64_t cur = ps;
    uint64_t k_aligned  = align_up(new_ksize, ps);
    uint64_t r_aligned  = align_up(rsize, ps);
    uint64_t s_aligned  = align_up(ssize, ps);
    uint64_t rd_aligned = (hv >= 1) ? align_up(rdtbo_size, ps) : 0;
    uint64_t d_aligned  = (hv >= 2) ? align_up(dtb_size, ps) : 0;
    static const char trailer[] = "SEANDROIDENFORCE";
    /* Keep Stage 1 boot image strictly below logdump sector 71552 (36,634,624 B) & map tail */
    if (cur + k_aligned + r_aligned + s_aligned + rd_aligned + d_aligned + 16 > 71552ULL * 512ULL) {
        free(new_kernel);
        die("Stage 1 boot image exceeds safe boot partition payload limit");
    }

    memcpy(out_boot + cur, new_kernel, (size_t)new_ksize); cur += k_aligned;
    if (rsize > 0) { memcpy(out_boot + cur, ramdisk, rsize); cur += r_aligned; }
    if (ssize > 0) { memcpy(out_boot + cur, second, ssize);  cur += s_aligned; }
    if (hv >= 1) {
        if (rdtbo_size > 0) {
            wr64(out_boot + 1636, cur);
            memcpy(out_boot + cur, rdtbo, rdtbo_size);
            cur += rd_aligned;
        } else {
            wr64(out_boot + 1636, 0);
        }
    }
    if (hv >= 2 && dtb_size > 0) {
        memcpy(out_boot + cur, dtb, dtb_size);
        cur += d_aligned;
    }

    uint8_t digest[20];
    compute_boot_sha1(hv, new_kernel, (uint32_t)new_ksize, ramdisk, rsize, second, ssize, rdtbo, rdtbo_size, dtb, dtb_size, digest);
    memcpy(out_boot + 576, digest, 20);
    memset(out_boot + 596, 0, 12);
    memcpy(out_boot + cur, trailer, 16);
    free(new_kernel);
}
#endif

static const char *resolve_vbmeta_path(void) {
#ifdef HOST_TEST
    const char *tv = getenv("TEST_VBMETA");
    return (tv && tv[0]) ? tv : NULL;
#else
    if (resolve_part_dev("vbmeta", g_vbmeta_dev_buf, sizeof(g_vbmeta_dev_buf)) == 0) {
        return g_vbmeta_dev_buf;
    }
    return NULL;
#endif
}

#if !defined(UNINSTALL_ONLY) || defined(HOST_TEST)
static void patch_vbmeta_disable_verity(void) {
    const char *vb_dev = resolve_vbmeta_path();
    if (!vb_dev) return;
    int fd = open(vb_dev, O_RDWR);
    if (fd < 0) return;
    uint8_t *vb = malloc(VBMETA_BACKUP_BYTES);
    if (!vb) { close(fd); return; }
    if (pread_full(fd, vb, VBMETA_BACKUP_BYTES, 0) == 0 && memcmp(vb, "AVB0", 4) == 0) {
        char bkp_path[512];
        snprintf(bkp_path, sizeof(bkp_path), "%s/stock_vbmeta.img", g_ios_dir);
        if (access(bkp_path, F_OK) != 0) {
            int bfd = open(bkp_path, O_WRONLY | O_CREAT | O_EXCL, 0600);
            if (bfd >= 0) {
                (void)pwrite_full(bfd, vb, VBMETA_BACKUP_BYTES, 0);
                (void)fsync(bfd);
                close(bfd);
            }
        }
        if ((vb[123] & 0x03u) != 0x03u) {
            ui_print("Disabling AVB boot verification in vbmeta...");
            vb[123] |= 0x03u;
            if (pwrite_full(fd, vb, 256, 0) == 0) (void)fsync(fd);
        }
    }
    free(vb);
    close(fd);
}
#endif

#if defined(UNINSTALL_ONLY) || defined(HOST_TEST)
static void restore_vbmeta_if_backed_up(void) {
    char bkp_path[512];
    snprintf(bkp_path, sizeof(bkp_path), "%s/stock_vbmeta.img", g_ios_dir);
    if (access(bkp_path, F_OK) != 0) return;
    const char *vb_dev = resolve_vbmeta_path();
    if (!vb_dev) return;
    int bfd = open(bkp_path, O_RDONLY);
    if (bfd < 0) return;
    uint8_t *vb = malloc(VBMETA_BACKUP_BYTES);
    if (vb && pread_full(bfd, vb, VBMETA_BACKUP_BYTES, 0) == 0 && memcmp(vb, "AVB0", 4) == 0) {
        int vfd = open(vb_dev, O_RDWR);
        if (vfd >= 0) {
            ui_print("Restoring stock vbmeta partition...");
            if (pwrite_full(vfd, vb, VBMETA_BACKUP_BYTES, 0) == 0) (void)fsync(vfd);
            close(vfd);
        }
    }
    free(vb);
    close(bfd);
}
#endif

static void ensure_data_mounted(void) {
#ifdef HOST_TEST
    return;
#else
    struct stat st;
    if (stat("/data", &st) == 0) {
        FILE *f = fopen("/proc/mounts", "r");
        if (f) {
            char line[512];
            int mounted = 0;
            while (fgets(line, sizeof(line), f)) {
                if (strstr(line, " /data ")) { mounted = 1; break; }
            }
            fclose(f);
            if (mounted) return;
        }
    }
    (void)mkdir("/data", 0755);
    const char *udev = (resolve_part_dev("userdata", g_userdata_dev_buf, sizeof(g_userdata_dev_buf)) == 0) ? g_userdata_dev_buf : "/dev/block/by-name/userdata";
    if (mount(udev, "/data", "f2fs", 0, NULL) != 0) {
        if (system("mount /data >/dev/null 2>&1") != 0) {
            die("Failed to mount /data (please mount Data in TWRP/OrangeFox and retry)");
        }
    }
#endif
}

static void write_boot_and_verify(const uint8_t *buf, size_t len, off_t offset) {
    ensure_boot_dev_resolved();
    int bfd = open(g_boot_dev, O_RDWR);
    if (bfd < 0) die("Cannot open %s for writing: %s", g_boot_dev, strerror(errno));
    if (pwrite_full(bfd, buf, len, offset) < 0) die("Failed writing %s: %s", g_boot_dev, strerror(errno));
    if (fsync(bfd) < 0) die("fsync failed on %s: %s", g_boot_dev, strerror(errno));

    uint8_t *rb = malloc(len);
    if (!rb) die("Out of memory verifying boot write");
    if (pread_full(bfd, rb, len, offset) < 0) die("Readback failed on %s", g_boot_dev);
    if (memcmp(buf, rb, len) != 0) die("Readback verification mismatch on %s", g_boot_dev);
    free(rb);
    close(bfd);
}

#if !defined(UNINSTALL_ONLY) || defined(HOST_TEST)
static void build_ios_map(uint8_t *map_blob,
                          const char **names, const uint64_t *sizes,
                          const struct ext_rec *const *exts, const size_t *nexts,
                          size_t nfiles) {
    memset(map_blob, 0, MAP_BYTES);
    uint32_t total_exts = 0;
    for (size_t i = 0; i < nfiles; i++) total_exts += (uint32_t)nexts[i];

    size_t hdr_len = 32;
    size_t ftab_len = 8 * 48;
    if (hdr_len + ftab_len + (size_t)total_exts * 24u > MAP_BYTES) {
        die("Too many F2FS extents (%u) to fit in 64 KiB map", total_exts);
    }

    memcpy(map_blob, "A21SIOS1", 8);
    wr32(map_blob + 8, 1);
    wr32(map_blob + 12, (uint32_t)nfiles);
    wr32(map_blob + 16, total_exts);
    wr32(map_blob + 20, 0);

    uint32_t cur_ext = 0;
    size_t eoff = hdr_len + ftab_len;
    for (size_t i = 0; i < nfiles; i++) {
        uint8_t *fe = map_blob + hdr_len + i * 48;
        strncpy((char *)fe, names[i], 15);
        strncpy((char *)(fe + 16), "userdata", 15);
        wr64(fe + 32, sizes[i]);
        wr32(fe + 40, cur_ext);
        wr32(fe + 44, (uint32_t)nexts[i]);
        for (size_t j = 0; j < nexts[i]; j++) {
            wr64(map_blob + eoff, exts[i][j].logical);
            wr64(map_blob + eoff + 8, exts[i][j].phys);
            wr64(map_blob + eoff + 16, exts[i][j].len);
            eoff += 24;
        }
        cur_ext += (uint32_t)nexts[i];
    }

    uint32_t crc = crc32_buf(map_blob, MAP_BYTES);
    wr32(map_blob + 20, crc);
}
#endif

#if defined(UNINSTALL_ONLY) || defined(HOST_TEST)
static void run_uninstall(void) {
    ensure_boot_dev_resolved();
    ensure_data_mounted();
    char backup_path[512];
    snprintf(backup_path, sizeof(backup_path), "%s/stock_boot.img", g_ios_dir);
    int fd = open(backup_path, O_RDONLY);
    if (fd < 0) die("Stock backup not found at %s", backup_path);
    uint8_t *stock = malloc(BOOT_BYTES);
    if (!stock) die("Out of memory reading stock backup");
    if (pread_full(fd, stock, BOOT_BYTES, 0) < 0) die("Failed reading %s", backup_path);
    close(fd);
    if (memcmp(stock, "ANDROID!", 8) != 0) die("Stock backup has invalid ANDROID! magic");

    ui_print("Restoring stock Android boot partition...");
    set_progress(0.4);
    write_boot_and_verify(stock, BOOT_BYTES, 0);
    free(stock);
    restore_vbmeta_if_backed_up();

    ui_print("Removing /data/ios files...");
    set_progress(0.8);
    static const char *const rm_files[] = {
        "payload", "system", "payload16", "system16", "var16.hfs", "stock_boot.img", "stock_vbmeta.img"
    };
    char p[512];
    for (size_t i = 0; i < sizeof(rm_files) / sizeof(rm_files[0]); i++) {
        snprintf(p, sizeof(p), "%s/%s", g_ios_dir, rm_files[i]);
        (void)unlink(p);
    }
    (void)rmdir(g_ios_dir);
    sync();
    set_progress(1.0);
    ui_print("Done! Stock Android boot restored.");
}
#endif

#if !defined(UNINSTALL_ONLY) || defined(HOST_TEST)
static void run_install(const char *zip_path) {
    ensure_boot_dev_resolved();
    ensure_data_mounted();
    if (mkdir(g_ios_dir, 0700) != 0 && errno != EEXIST) {
        die("Cannot create %s: %s", g_ios_dir, strerror(errno));
    }

#if IOS_GENERATION == 16
    const char *label = "iOS 16.5";
    const char *zip_payload_xz_name = "a21s-ios16.bin.xz";
    const char *zip_payload_name    = "a21s-ios16.bin";
    const char *zip_system_xz_name  = "a21s-ios16-system.apfs.xz";
    const char *zip_system_zst_name = "a21s-ios16-system.apfs.zst";
    const char *zip_system_name     = "a21s-ios16-system.apfs";
    const char *dst_payload_rel     = "payload16";
    const char *dst_system_rel      = "system16";
#else
    const char *label = "iOS 27";
    const char *zip_payload_xz_name = "payload-ios27.bin.xz";
    const char *zip_payload_name    = "payload-ios27.bin";
    const char *zip_system_xz_name  = "root-slim.img.xz";
    const char *zip_system_zst_name = "root-slim.img.zst";
    const char *zip_system_name     = "root-slim.img";
    const char *dst_payload_rel     = "payload";
    const char *dst_system_rel      = "system";
#endif

    ui_print("Opening %s TWRP package...", label);
    struct zip_archive z;
    zip_open_archive(&z, zip_path);

    const struct zip_entry *e_stage1     = zip_find(&z, "stage1.bin");
    const struct zip_entry *e_payload_xz = zip_find(&z, zip_payload_xz_name);
    const struct zip_entry *e_payload    = zip_find(&z, zip_payload_name);
    const struct zip_entry *e_system_xz  = zip_find(&z, zip_system_xz_name);
    const struct zip_entry *e_system_zst = zip_find(&z, zip_system_zst_name);
    const struct zip_entry *e_system     = zip_find(&z, zip_system_name);
#if IOS_GENERATION == 16
    const struct zip_entry *e_vartpl     = zip_find(&z, "var16.template");
#endif
    if (!e_stage1) die("Zip missing stage1.bin");
    if (!e_payload_xz && !e_payload) die("Zip missing %s / %s", zip_payload_xz_name, zip_payload_name);
    if (!e_system_xz && !e_system_zst && !e_system) {
        die("Zip missing %s / %s / %s", zip_system_xz_name, zip_system_zst_name, zip_system_name);
    }

    /* Back up current boot partition once before touching it. */
    char backup_path[512];
    snprintf(backup_path, sizeof(backup_path), "%s/stock_boot.img", g_ios_dir);
    uint8_t *boot_cur = malloc(BOOT_BYTES);
    if (!boot_cur) die("Out of memory reading boot partition");

    int bfd = open(g_boot_dev, O_RDONLY);
    if (bfd < 0) die("Cannot open %s: %s", g_boot_dev, strerror(errno));
    if (pread_full(bfd, boot_cur, BOOT_BYTES, 0) < 0) die("Failed reading %s", g_boot_dev);
    close(bfd);

    if (access(backup_path, F_OK) != 0) {
        if (memcmp(boot_cur, "ANDROID!", 8) != 0) die("Current boot partition is not an ANDROID! image");
        ui_print("Backing up stock Android boot to /data/ios/stock_boot.img...");
        uint8_t *clean_stock = malloc(BOOT_BYTES);
        if (!clean_stock) die("Out of memory preparing stock boot backup");
        recover_clean_stock_boot(boot_cur, BOOT_BYTES, clean_stock);
        memcpy(boot_cur, clean_stock, BOOT_BYTES);
        free(clean_stock);
        int bkp = open(backup_path, O_WRONLY | O_CREAT | O_EXCL, 0600);
        if (bkp < 0) die("Cannot create %s: %s", backup_path, strerror(errno));
        if (pwrite_full(bkp, boot_cur, BOOT_BYTES, 0) < 0 || fsync(bkp) < 0) {
            die("Failed writing stock boot backup");
        }
        close(bkp);
    } else {
        int bkp = open(backup_path, O_RDONLY);
        if (bkp >= 0) {
            if (pread_full(bkp, boot_cur, BOOT_BYTES, 0) < 0) die("Failed reading %s", backup_path);
            close(bkp);
        }
    }

    ui_print("Embedding Stage 1 dual-boot menu into boot partition...");
    set_progress(0.05);
    uint8_t *s1 = zip_read_mem(&z, e_stage1);
    uint8_t *stage1_body = malloc(STAGE1_MAX_BODY);
    if (!stage1_body) die("Out of memory allocating Stage 1 boot image");
    build_stage1_boot(boot_cur, BOOT_BYTES, s1, (size_t)e_stage1->size, stage1_body);
    free(s1);
    ui_print("Flashing Stage 1 boot image (preserving extent map)...");
    write_boot_and_verify(stage1_body, STAGE1_MAX_BODY, 0);
    free(stage1_body);
    free(boot_cur);
    patch_vbmeta_disable_verity();

    const char *names[3] = { "payload", "system", "var" };
    uint64_t sizes[3] = { 0, 0, 0 };
    struct ext_rec *exts[3] = { NULL, NULL, NULL };
    size_t nexts[3] = { 0, 0, 0 };
    size_t nfiles = 0;

    char payload_dst[512], system_dst[512];
    snprintf(payload_dst, sizeof(payload_dst), "%s/%s", g_ios_dir, dst_payload_rel);
    snprintf(system_dst, sizeof(system_dst), "%s/%s", g_ios_dir, dst_system_rel);

    ui_print("Installing %s kernel & drivers payload...", label);
    if (e_payload_xz) {
        stream_xz_zip_to_pinned(&z, e_payload_xz, payload_dst, &sizes[nfiles], 0.10, 0.18);
    } else {
        stream_zip_to_pinned(&z, e_payload, payload_dst, &sizes[nfiles], 0.10, 0.18);
    }
    exts[nfiles] = calloc(2560, sizeof(struct ext_rec));
    nexts[nfiles] = collect_extents(payload_dst, sizes[nfiles], 512u, exts[nfiles], 2560);
    nfiles++;

    if (e_system_xz) {
        ui_print("Decompressing & installing %s system image (XZ+ARM64)...", label);
        stream_xz_zip_to_pinned(&z, e_system_xz, system_dst, &sizes[nfiles], 0.18, 0.90);
    } else if (e_system_zst) {
        ui_print("Decompressing & installing %s system image (Zstd)...", label);
        stream_zstd_zip_to_pinned(&z, e_system_zst, system_dst, &sizes[nfiles], 0.18, 0.90);
    } else {
        ui_print("Installing %s system image...", label);
        stream_zip_to_pinned(&z, e_system, system_dst, &sizes[nfiles], 0.18, 0.90);
    }
    exts[nfiles] = calloc(2560, sizeof(struct ext_rec));
    nexts[nfiles] = collect_extents(system_dst, sizes[nfiles], 512u, exts[nfiles], 2560);
    nfiles++;

#if IOS_GENERATION == 16
    char var_dst[512];
    snprintf(var_dst, sizeof(var_dst), "%s/var16.hfs", g_ios_dir);
    ensure_var16_hfs(&z, e_vartpl, var_dst, &sizes[nfiles]);
    exts[nfiles] = calloc(2560, sizeof(struct ext_rec));
    nexts[nfiles] = collect_extents(var_dst, sizes[nfiles], 4096u, exts[nfiles], 2560);
    nfiles++;
#endif

    ui_print("Writing and verifying A21SIOS1 extent map...");
    uint8_t *map_blob = malloc(MAP_BYTES);
    if (!map_blob) die("Out of memory allocating map");
    build_ios_map(map_blob, names, sizes, (const struct ext_rec *const *)exts, nexts, nfiles);
    write_boot_and_verify(map_blob, MAP_BYTES, (off_t)STAGE1_MAX_BODY);
    free(map_blob);
    {
        uint8_t flag_sec[512];
        memset(flag_sec, 0, sizeof(flag_sec));
        memcpy(flag_sec, "A21SBOOT\x02", 9);
        write_boot_and_verify(flag_sec, sizeof(flag_sec), (off_t)(FLAG_SECTOR_IDX * 512ULL));
    }
    for (size_t i = 0; i < nfiles; i++) free(exts[i]);

    sync();
    close(z.fd);
    free(z.entries);
    set_progress(1.0);
    ui_print("%s installed! Reboot and select iOS in the boot menu.", label);
}
#endif

int main(int argc, char **argv) {
#ifdef HOST_TEST
    if (argc == 4 && strcmp(argv[1], "--test-install") == 0) {
        g_boot_dev = argv[2];
        g_ios_dir = argv[3];
        const char *zip_path = getenv("TEST_ZIP");
        if (!zip_path) die("Set TEST_ZIP");
        run_install(zip_path);
        return 0;
    }
    if (argc == 4 && strcmp(argv[1], "--test-uninstall") == 0) {
        g_boot_dev = argv[2];
        g_ios_dir = argv[3];
        run_uninstall();
        return 0;
    }
#endif

    if (argc < 4) {
        fprintf(stderr, "Recovery update-binary: expected 3 arguments\n");
        return 1;
    }
    g_out_fd = atoi(argv[2]);
    const char *zip_path = argv[3];

#ifdef UNINSTALL_ONLY
    (void)zip_path;
    run_uninstall();
#else
    run_install(zip_path);
#endif
    return 0;
}
