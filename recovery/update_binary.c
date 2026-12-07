/*
 * TWRP / OrangeFox update-binary for Samsung Galaxy A21s (SM-A217F) iOS dual-boot.
 * Supports both iOS 27 (IOS_GENERATION=27) and iOS 16.5 (IOS_GENERATION=16).
 *
 * Static aarch64-linux-musl binary: parses ZIP32/ZIP64 directly (no BusyBox unzip
 * 4 GiB limit), backs up stock Android boot, embeds Stage 1 dual-boot menu,
 * allocates pinned F2FS files, formats /data/ios/var16.hfs on iOS 16.5 when needed,
 * streams payload/system images, and writes/verifies the A21SIOS1 extent map.
 */
#define _GNU_SOURCE
#define _FILE_OFFSET_BITS 64

#include <errno.h>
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

#define BOOT_BYTES      37748736u
#define MAP_BYTES       65536u
#define STAGE1_MAX_BODY (BOOT_BYTES - MAP_BYTES)
#define VAR16_BYTES     (1024ULL * 1024ULL * 1024ULL)
#define F2FS_IOCTL_MAGIC 0xf5
#define F2FS_IOC_SET_PIN_FILE _IOW(F2FS_IOCTL_MAGIC, 13, uint32_t)

static int g_out_fd = -1;
static const char *g_boot_dev = "/dev/block/by-name/boot";
static const char *g_ios_dir = "/data/ios";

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

#if IOS_GENERATION == 16
static void ensure_var16_hfs(const struct zip_archive *z, const struct zip_entry *e_tpl,
                             const char *var_path, uint64_t *out_size) {
    struct stat st;
    if (stat(var_path, &st) == 0 && (uint64_t)st.st_size == VAR16_BYTES) {
        ui_print("Keeping existing /data/ios/var16.hfs (1 GiB user data)...");
        *out_size = VAR16_BYTES;
        return;
    }
    if (!e_tpl) die("Missing var16.template in zip to format /data/ios/var16.hfs");
    uint8_t *tpl = zip_read_mem(z, e_tpl);
    if (e_tpl->size < 12 || memcmp(tpl, "HFSJ1G\x00\x01", 8) != 0) {
        die("Invalid var16.template header");
    }
    uint32_t nruns = rd32(tpl + 8);
    ui_print("Creating persistent 1 GiB HFS+J /data/ios/var16.hfs...");
    int fd = alloc_pinned_file(var_path, VAR16_BYTES);

    /* Zero first 32 MiB and last 1 MiB so unwritten extents expose clean zero blocks. */
    size_t zchunk = 1024u * 1024u;
    uint8_t *zbuf = calloc(1, zchunk);
    if (!zbuf) die("Out of memory allocating zero buffer");
    for (uint64_t mb = 0; mb < 32; mb++) {
        if (pwrite_full(fd, zbuf, zchunk, (off_t)(mb * zchunk)) < 0) die("Failed zeroing var16 header");
    }
    if (pwrite_full(fd, zbuf, zchunk, (off_t)(VAR16_BYTES - zchunk)) < 0) die("Failed zeroing var16 tail");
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

/* ---- Stage 1 boot embedding (exact mkboot.py --embed parity) ---- */
static void build_stage1_boot(const uint8_t *stock, size_t stock_len,
                              const uint8_t *stage1, size_t stage1_len,
                              uint8_t *out_boot) {
    if (stock_len < BOOT_BYTES) die("Stock boot image smaller than 36 MiB");
    if (memcmp(stock, "ANDROID!", 8) != 0) die("Boot image does not start with ANDROID!");

    uint32_t ksize = rd32(stock + 8);
    uint32_t rsize = rd32(stock + 16);
    uint32_t ssize = rd32(stock + 24);
    uint32_t ps    = rd32(stock + 36);
    uint32_t hv    = rd32(stock + 40);
    if (hv != 2 || ssize != 0 || ps == 0) die("Unsupported Android boot header (hv=%u ssize=%u ps=%u)", hv, ssize, ps);

    uint64_t koff = ps;
    uint64_t roff = koff + align_up(ksize, ps);
    uint32_t dtb_size = rd32(stock + 1648);
    uint64_t doff = roff + align_up(rsize, ps);
    if (doff + dtb_size > stock_len) die("Corrupt boot offsets");

    const uint8_t *orig_kernel = stock + koff;
    if (ksize < 0x40 || memcmp(orig_kernel + 0x38, "ARMd", 4) != 0) {
        die("Android kernel is not an ARM64 Linux Image");
    }
    uint32_t real_ksize = ksize;
    uint32_t orig_insn = rd32(orig_kernel);
    if ((orig_insn >> 26) != 5u) die("Android kernel first instruction is not an unconditional branch");

    /* If boot already had Stage 1 embedded, recover the clean Android kernel slice first. */
    uint64_t maybe_entry = (uint64_t)(orig_insn & 0x03ffffffu) << 2;
    if (maybe_entry >= 0x40 && maybe_entry - 0x40 + 0x28 <= ksize) {
        uint64_t prev_soff = maybe_entry - 0x40;
        if (rd32(orig_kernel + prev_soff + 0x24) == 0x44424d45u) {
            orig_insn = rd32(orig_kernel + prev_soff + 0x20);
            real_ksize = (uint32_t)prev_soff;
        }
    }

    uint64_t s_off = align_up(real_ksize, 64u);
    uint64_t new_ksize = s_off + stage1_len;
    uint64_t entry = s_off + 0x40u;
    if (entry >= (1ULL << 27)) die("Kernel too large to branch to Stage 1");

    uint8_t *new_kernel = calloc(1, (size_t)new_ksize);
    if (!new_kernel) die("Out of memory building Stage 1 kernel");
    memcpy(new_kernel, orig_kernel, real_ksize);
    memcpy(new_kernel + s_off, stage1, stage1_len);
    wr32(new_kernel + s_off + 0x20, orig_insn);
    wr32(new_kernel + s_off + 0x24, 0x44424d45u);
    wr32(new_kernel, 0x14000000u | (uint32_t)(entry >> 2));

    const uint8_t *ramdisk = stock + roff;
    const uint8_t *dtb = stock + doff;
    if (dtb_size < 4 || dtb[0] != 0xd7 || dtb[1] != 0xb7 || dtb[2] != 0xab || dtb[3] != 0x1e) {
        die("Invalid DTB magic in boot image");
    }

    memset(out_boot, 0, STAGE1_MAX_BODY);
    memcpy(out_boot, stock, ps);
    wr32(out_boot + 8, (uint32_t)new_ksize);
    wr32(out_boot + 16, rsize);

    struct sha1_ctx s1;
    uint8_t len_le[4], zero_le[4] = {0, 0, 0, 0};
    sha1_init(&s1);
    sha1_update(&s1, new_kernel, (size_t)new_ksize);
    wr32(len_le, (uint32_t)new_ksize); sha1_update(&s1, len_le, 4);
    sha1_update(&s1, ramdisk, rsize);
    wr32(len_le, rsize); sha1_update(&s1, len_le, 4);
    sha1_update(&s1, zero_le, 4);
    sha1_update(&s1, zero_le, 4);
    sha1_update(&s1, dtb, dtb_size);
    wr32(len_le, dtb_size); sha1_update(&s1, len_le, 4);
    uint8_t digest[20];
    sha1_final(&s1, digest);
    memcpy(out_boot + 576, digest, 20);
    memset(out_boot + 596, 0, 12);

    uint64_t cur = ps;
    uint64_t k_aligned = align_up(new_ksize, ps);
    uint64_t r_aligned = align_up(rsize, ps);
    uint64_t d_aligned = align_up(dtb_size, ps);
    static const char trailer[] = "SEANDROIDENFORCE";
    if (cur + k_aligned + r_aligned + d_aligned + 16 > STAGE1_MAX_BODY - 4096u) {
        die("Stage 1 boot image overlaps the 64 KiB map tail");
    }

    memcpy(out_boot + cur, new_kernel, (size_t)new_ksize); cur += k_aligned;
    memcpy(out_boot + cur, ramdisk, rsize);               cur += r_aligned;
    memcpy(out_boot + cur, dtb, dtb_size);                cur += d_aligned;
    memcpy(out_boot + cur, trailer, 16);
    free(new_kernel);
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
    if (mount("/dev/block/by-name/userdata", "/data", "f2fs", 0, NULL) != 0) {
        if (system("mount /data >/dev/null 2>&1") != 0) {
            die("Failed to mount /data (please mount Data in TWRP/OrangeFox and retry)");
        }
    }
#endif
}

static void write_boot_and_verify(const uint8_t *buf, size_t len, off_t offset) {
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

    ui_print("Removing /data/ios files...");
    set_progress(0.8);
    static const char *const rm_files[] = {
        "payload", "system", "payload16", "system16", "var16.hfs", "stock_boot.img"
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
    ensure_data_mounted();
    if (mkdir(g_ios_dir, 0700) != 0 && errno != EEXIST) {
        die("Cannot create %s: %s", g_ios_dir, strerror(errno));
    }

#if IOS_GENERATION == 16
    const char *label = "iOS 16.5";
    const char *zip_payload_name = "a21s-ios16.bin";
    const char *zip_system_name  = "a21s-ios16-system.apfs";
    const char *dst_payload_rel  = "payload16";
    const char *dst_system_rel   = "system16";
#else
    const char *label = "iOS 27";
    const char *zip_payload_name = "payload-ios27.bin";
    const char *zip_system_name  = "root-slim.img";
    const char *dst_payload_rel  = "payload";
    const char *dst_system_rel   = "system";
#endif

    ui_print("Opening %s TWRP package...", label);
    struct zip_archive z;
    zip_open_archive(&z, zip_path);

    const struct zip_entry *e_stage1  = zip_find(&z, "stage1.bin");
    const struct zip_entry *e_payload = zip_find(&z, zip_payload_name);
    const struct zip_entry *e_system  = zip_find(&z, zip_system_name);
#if IOS_GENERATION == 16
    const struct zip_entry *e_vartpl  = zip_find(&z, "var16.template");
#endif
    if (!e_payload) die("Zip missing %s", zip_payload_name);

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

    if (e_stage1) {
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
    }
    free(boot_cur);

    const char *names[3] = { "payload", "system", "var" };
    uint64_t sizes[3] = { 0, 0, 0 };
    struct ext_rec *exts[3] = { NULL, NULL, NULL };
    size_t nexts[3] = { 0, 0, 0 };
    size_t nfiles = 0;

    char payload_dst[512], system_dst[512];
    snprintf(payload_dst, sizeof(payload_dst), "%s/%s", g_ios_dir, dst_payload_rel);
    snprintf(system_dst, sizeof(system_dst), "%s/%s", g_ios_dir, dst_system_rel);

    ui_print("Installing %s kernel & drivers payload...", label);
    stream_zip_to_pinned(&z, e_payload, payload_dst, &sizes[nfiles], 0.10, 0.18);
    exts[nfiles] = calloc(2560, sizeof(struct ext_rec));
    nexts[nfiles] = collect_extents(payload_dst, sizes[nfiles], 512u, exts[nfiles], 2560);
    nfiles++;

    if (e_system) {
        ui_print("Installing %s system image (please wait)...", label);
        stream_zip_to_pinned(&z, e_system, system_dst, &sizes[nfiles], 0.18, 0.90);
        exts[nfiles] = calloc(2560, sizeof(struct ext_rec));
        nexts[nfiles] = collect_extents(system_dst, sizes[nfiles], 512u, exts[nfiles], 2560);
        nfiles++;
    } else {
        struct stat sst;
        if (stat(system_dst, &sst) != 0) {
            die("Zip has no %s and %s does not exist on device", zip_system_name, system_dst);
        }
        ui_print("Keeping existing %s (%llu MiB)...", system_dst, (unsigned long long)(sst.st_size >> 20));
        sizes[nfiles] = align_up((uint64_t)sst.st_size, 4096u);
        exts[nfiles] = calloc(2560, sizeof(struct ext_rec));
        nexts[nfiles] = collect_extents(system_dst, sizes[nfiles], 512u, exts[nfiles], 2560);
        nfiles++;
    }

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
