// SPDX-License-Identifier: MIT-0
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include <dirent.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

typedef struct archive archive;
typedef struct archive_entry archive_entry;

static uint32_t rd32be(const uint8_t *p) { return ((uint32_t)p[0]<<24)|((uint32_t)p[1]<<16)|((uint32_t)p[2]<<8)|p[3]; }
static void wr32be(uint8_t *p, uint32_t v) { p[0]=v>>24; p[1]=v>>16; p[2]=v>>8; p[3]=v; }
static uint32_t rd32le(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static uint64_t rd64le(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return v; }
static void wr32le(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }
static void wr64le(uint8_t *p, uint64_t v) { memcpy(p, &v, 8); }

static NSData *der_wrap(uint8_t tag, NSData *content) {
    NSMutableData *out = [NSMutableData data];
    [out appendBytes:&tag length:1];
    NSUInteger n = content.length;
    if (n < 0x80) {
        uint8_t l = (uint8_t)n;
        [out appendBytes:&l length:1];
    } else {
        uint8_t buf[8];
        int k = 0;
        NSUInteger tmp = n;
        while (tmp > 0) { buf[k++] = (uint8_t)(tmp & 0xff); tmp >>= 8; }
        uint8_t hdr = (uint8_t)(0x80 | k);
        [out appendBytes:&hdr length:1];
        for (int i = k - 1; i >= 0; i--) [out appendBytes:&buf[i] length:1];
    }
    [out appendData:content];
    return out;
}

static NSData *der_encode(id val) {
    if ([val isKindOfClass:[NSNumber class]]) {
        if (CFGetTypeID((__bridge CFTypeRef)val) == CFBooleanGetTypeID()) {
            uint8_t b = [val boolValue] ? 0xff : 0x00;
            return der_wrap(0x01, [NSData dataWithBytes:&b length:1]);
        }
        long long iv = [val longLongValue];
        uint8_t buf[9];
        int k = 0;
        long long tmp = iv;
        do {
            buf[k++] = (uint8_t)(tmp & 0xff);
            tmp >>= 8;
        } while ((iv >= 0 && (tmp > 0 || (buf[k-1] & 0x80))) ||
                 (iv < 0 && (tmp < -1 || !(buf[k-1] & 0x80))));
        NSMutableData *d = [NSMutableData data];
        for (int i = k - 1; i >= 0; i--) [d appendBytes:&buf[i] length:1];
        return der_wrap(0x02, d);
    }
    if ([val isKindOfClass:[NSString class]]) {
        return der_wrap(0x0c, [(NSString *)val dataUsingEncoding:NSUTF8StringEncoding]);
    }
    if ([val isKindOfClass:[NSArray class]]) {
        NSMutableData *seq = [NSMutableData data];
        for (id item in (NSArray *)val) [seq appendData:der_encode(item)];
        return der_wrap(0x30, seq);
    }
    if ([val isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)val;
        NSArray *keys = [[dict allKeys] sortedArrayUsingSelector:@selector(compare:)];
        NSMutableData *body = [NSMutableData data];
        for (NSString *k in keys) {
            NSMutableData *pair = [NSMutableData data];
            [pair appendData:der_encode(k)];
            [pair appendData:der_encode(dict[k])];
            [body appendData:der_wrap(0x30, pair)];
        }
        return der_wrap(0xb0, body);
    }
    return [NSData data];
}

static NSData *cs_blob(uint32_t magic, NSData *payload) {
    uint8_t hdr[8];
    wr32be(hdr, magic);
    wr32be(hdr + 4, (uint32_t)(8 + payload.length));
    NSMutableData *d = [NSMutableData dataWithBytes:hdr length:8];
    [d appendData:payload];
    return d;
}

static id rewrite_obj(id obj, NSString *oldBase, NSString *newBase) {
    if (!oldBase || !newBase || [oldBase isEqualToString:newBase]) return obj;
    if ([obj isKindOfClass:[NSString class]]) {
        return [(NSString *)obj stringByReplacingOccurrencesOfString:oldBase withString:newBase];
    }
    if ([obj isKindOfClass:[NSArray class]]) {
        NSMutableArray *arr = [NSMutableArray array];
        for (id x in (NSArray *)obj) [arr addObject:rewrite_obj(x, oldBase, newBase)];
        return arr;
    }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        for (NSString *k in (NSDictionary *)obj) {
            NSString *nk = [k stringByReplacingOccurrencesOfString:oldBase withString:newBase];
            d[nk] = rewrite_obj(obj[k], oldBase, newBase);
        }
        return d;
    }
    return obj;
}

static NSDictionary *extract_macho_ents(NSData *bin) {
    const uint8_t *p = bin.bytes;
    size_t len = bin.length;
    if (len < 32 || rd32le(p) != 0xfeedfacf) return nil;
    uint32_t ncmds = rd32le(p + 16);
    size_t off = 32;
    for (uint32_t i = 0; i < ncmds && off + 8 <= len; i++) {
        uint32_t cmd = rd32le(p + off);
        uint32_t sz = rd32le(p + off + 4);
        if (cmd == 0x1d && off + 16 <= len) {
            uint32_t dataoff = rd32le(p + off + 8);
            uint32_t datasize = rd32le(p + off + 12);
            if ((size_t)dataoff + datasize <= len && datasize >= 12 && rd32be(p + dataoff) == 0xfade0cc0) {
                uint32_t count = rd32be(p + dataoff + 8);
                for (uint32_t c = 0; c < count && 12 + (c + 1) * 8 <= datasize; c++) {
                    uint32_t btype = rd32be(p + dataoff + 12 + c * 8);
                    uint32_t boff = rd32be(p + dataoff + 12 + c * 8 + 4);
                    if (btype == 5 && boff + 8 <= datasize && rd32be(p + dataoff + boff) == 0xfade7171) {
                        uint32_t blen = rd32be(p + dataoff + boff + 4);
                        if (blen > 8 && boff + blen <= datasize) {
                            NSData *xd = [NSData dataWithBytes:p + dataoff + boff + 8 length:blen - 8];
                            id pl = [NSPropertyListSerialization propertyListWithData:xd options:0 format:NULL error:NULL];
                            if ([pl isKindOfClass:[NSDictionary class]]) return pl;
                        }
                    }
                }
            }
        }
        if (sz == 0) break;
        off += sz;
    }
    return nil;
}

static BOOL resign_macho(NSString *path, NSDictionary *ents, NSString *ident) {
    NSMutableData *data = [NSMutableData dataWithContentsOfFile:path];
    if (!data || data.length < 32) return NO;
    uint8_t *b = data.mutableBytes;
    if (rd32le(b) != 0xfeedfacf) return NO;

    uint32_t ncmds = rd32le(b + 16);
    uint32_t sizeofcmds = rd32le(b + 20);
    size_t off = 32, linkedit = 0, sigcmd = 0, first_sect = data.length;
    uint64_t text_off = 0, text_sz = 0;
    BOOL has_text = NO;

    for (uint32_t i = 0; i < ncmds && off + 8 <= data.length; i++) {
        uint32_t cmd = rd32le(b + off);
        uint32_t sz = rd32le(b + off + 4);
        if (cmd == 0x19 && off + 72 <= data.length) {
            char segname[17] = {0};
            memcpy(segname, b + off + 8, 16);
            uint64_t foff = rd64le(b + off + 40);
            uint64_t fsz = rd64le(b + off + 48);
            uint32_t nsects = rd32le(b + off + 64);
            for (uint32_t s = 0; s < nsects && off + 72 + (s + 1) * 80 <= data.length; s++) {
                uint32_t so = rd32le(b + off + 72 + s * 80 + 48);
                if (so && so < first_sect) first_sect = so;
            }
            if (strcmp(segname, "__TEXT") == 0) { text_off = foff; text_sz = fsz; has_text = YES; }
            else if (strcmp(segname, "__LINKEDIT") == 0) linkedit = off;
        } else if (cmd == 0x1d) {
            sigcmd = off;
        }
        off += sz;
    }
    if (!linkedit || !has_text) return NO;

    uint32_t dataoff = 0;
    if (!sigcmd) {
        if (off + 16 > first_sect) return NO;
        sigcmd = off;
        wr32le(b + sigcmd, 0x1d);
        wr32le(b + sigcmd + 4, 16);
        wr32le(b + 16, ncmds + 1);
        wr32le(b + 20, sizeofcmds + 16);
        uint64_t le_off = rd64le(b + linkedit + 40);
        uint64_t le_sz = rd64le(b + linkedit + 48);
        dataoff = (uint32_t)((le_off + le_sz + 15) & ~15ULL);
    } else {
        dataoff = rd32le(b + sigcmd + 8);
    }
    [data setLength:dataoff];
    b = data.mutableBytes;

    NSMutableData *idNull = [NSMutableData dataWithData:[ident ?: path.lastPathComponent dataUsingEncoding:NSUTF8StringEncoding]];
    uint8_t zero = 0;
    [idNull appendBytes:&zero length:1];

    uint32_t z4 = 0;
    NSData *reqBlob = cs_blob(0xfade0c01, [NSData dataWithBytes:&z4 length:4]);
    NSData *xmlBlob = nil, *derBlob = nil;
    uint32_t nspecial = 2, sb_count = 2;
    if (ents && ents.count > 0) {
        NSData *xml = [NSPropertyListSerialization dataWithPropertyList:ents format:NSPropertyListXMLFormat_v1_0 options:0 error:NULL];
        xmlBlob = cs_blob(0xfade7171, xml);
        uint8_t ver1[3] = {0x02, 0x01, 0x01};
        NSMutableData *derInner = [NSMutableData dataWithBytes:ver1 length:3];
        [derInner appendData:der_encode(ents)];
        derBlob = cs_blob(0xfade7172, der_wrap(0x70, derInner));
        nspecial = 7;
        sb_count = 4;
    }

    uint32_t ncode = (dataoff + 4095) / 4096;
    uint32_t hdr_len = 88;
    uint32_t hash_off = hdr_len + (uint32_t)idNull.length + nspecial * 32;
    uint32_t cd_len = hash_off + ncode * 32;
    uint32_t specials_len = (uint32_t)reqBlob.length + (xmlBlob ? (uint32_t)xmlBlob.length + (uint32_t)derBlob.length : 0);
    uint32_t sb_len = 12 + 8 * sb_count + cd_len + specials_len;
    uint32_t sig_size = (sb_len + 15) & ~15U;

    wr32le(b + sigcmd + 8, dataoff);
    wr32le(b + sigcmd + 12, sig_size);
    uint64_t le_off = rd64le(b + linkedit + 40);
    uint64_t le_vm = rd64le(b + linkedit + 32);
    uint64_t le_file = dataoff + sig_size - le_off;
    wr64le(b + linkedit + 48, le_file);
    if (le_vm < le_file) wr64le(b + linkedit + 32, (le_file + 0x3fffULL) & ~0x3fffULL);

    NSMutableData *cd = [NSMutableData dataWithLength:hdr_len];
    uint8_t *ch = cd.mutableBytes;
    wr32be(ch + 0, 0xfade0c02);
    wr32be(ch + 4, cd_len);
    wr32be(ch + 8, 0x20400);
    wr32be(ch + 12, 0x2);
    wr32be(ch + 16, hash_off);
    wr32be(ch + 20, hdr_len);
    wr32be(ch + 24, nspecial);
    wr32be(ch + 28, ncode);
    wr32be(ch + 32, dataoff);
    ch[36] = 32; ch[37] = 2; ch[38] = 0; ch[39] = 12;
    wr32be(ch + 56, (uint32_t)(text_off >> 32)); wr32be(ch + 60, (uint32_t)text_off);
    wr32be(ch + 64, (uint32_t)(text_sz >> 32));  wr32be(ch + 68, (uint32_t)text_sz);
    wr32be(ch + 72, 0); wr32be(ch + 76, (rd32le(b + 12) == 2) ? 1 : 0);
    [cd appendData:idNull];

    uint8_t zeroHash[32] = {0};
    for (int slot = (int)nspecial; slot >= 1; slot--) {
        NSData *sbItem = (slot == 2) ? reqBlob : (slot == 5) ? xmlBlob : (slot == 7) ? derBlob : nil;
        if (sbItem) {
            uint8_t h[32];
            CC_SHA256(sbItem.bytes, (CC_LONG)sbItem.length, h);
            [cd appendBytes:h length:32];
        } else {
            [cd appendBytes:zeroHash length:32];
        }
    }
    b = data.mutableBytes;
    for (uint32_t p = 0; p < ncode; p++) {
        uint32_t ps = p * 4096;
        uint32_t pl = (ps + 4096 <= dataoff) ? 4096 : (dataoff - ps);
        uint8_t h[32];
        CC_SHA256(b + ps, pl, h);
        [cd appendBytes:h length:32];
    }

    NSMutableData *sb = [NSMutableData data];
    uint8_t sbh[12];
    wr32be(sbh + 0, 0xfade0cc0);
    wr32be(sbh + 4, sb_len);
    wr32be(sbh + 8, sb_count);
    [sb appendBytes:sbh length:12];

    uint32_t pos = 12 + 8 * sb_count;
    uint32_t types[4] = {0, 2, 5, 7};
    NSData *blobs[4] = {cd, reqBlob, xmlBlob, derBlob};
    int nb = xmlBlob ? 4 : 2;
    for (int i = 0; i < nb; i++) {
        uint8_t idx[8];
        wr32be(idx, types[i]);
        wr32be(idx + 4, pos);
        [sb appendBytes:idx length:8];
        pos += (uint32_t)blobs[i].length;
    }
    for (int i = 0; i < nb; i++) [sb appendData:blobs[i]];
    if (sb.length < sig_size) [sb increaseLengthBy:(sig_size - sb.length)];
    [data appendData:sb];
    return [data writeToFile:path atomically:YES];
}

static NSString *create_mcm_container(const char *clsName, NSString *ident, NSString *fallbackBase) {
    Class c = objc_getClass(clsName);
    SEL sel = sel_registerName("containerWithIdentifier:createIfNecessary:existed:error:");
    if (c && [c respondsToSelector:sel]) {
        BOOL existed = NO;
        NSError *err = nil;
        id cont = ((id (*)(Class, SEL, id, BOOL, BOOL *, NSError **))objc_msgSend)(c, sel, ident, YES, &existed, &err);
        if (cont && [cont respondsToSelector:sel_registerName("url")]) {
            NSURL *u = ((id (*)(id, SEL))objc_msgSend)(cont, sel_registerName("url"));
            if (u.path.length) return u.path;
        }
    }
    NSString *fb = [fallbackBase stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:fb withIntermediateDirectories:YES attributes:nil error:nil];
    chown(fb.UTF8String, 501, 501);
    return fb;
}

static NSDictionary *make_group_containers(NSDictionary *ents) {
    NSMutableDictionary *groups = [NSMutableDictionary dictionary];
    NSArray *glist = ents[@"com.apple.security.application-groups"];
    if ([glist isKindOfClass:[NSArray class]]) {
        for (NSString *gid in glist) {
            if (![gid isKindOfClass:[NSString class]]) continue;
            NSString *gp = create_mcm_container("MCMSharedDataContainer", gid, @"/private/var/containers/Shared/AppGroup");
            if (gp) groups[gid] = gp;
        }
    }
    return groups;
}

static void chown_recursive(NSString *root, uid_t uid, gid_t gid) {
    chown(root.UTF8String, uid, gid);
    NSDirectoryEnumerator *en = [[NSFileManager defaultManager] enumeratorAtPath:root];
    NSString *rel = nil;
    while ((rel = [en nextObject])) {
        lchown([root stringByAppendingPathComponent:rel].UTF8String, uid, gid);
    }
}


static void repair_container_tree(const char *root) {
    struct stat st;
    if (lstat(root, &st) != 0 || S_ISLNK(st.st_mode)) return;
    int is_dir = S_ISDIR(st.st_mode);
    mode_t perm = st.st_mode & 07777;
    int bad_ug = (st.st_uid == (uid_t)-2 || st.st_gid == (gid_t)-2 || st.st_uid == 99 || st.st_gid == 99);
    int bad_mode = is_dir ? ((perm & 0700) != 0700) : ((perm & 0400) != 0400);
    if (bad_ug || bad_mode) {
        chown(root, bad_ug ? 501 : st.st_uid, bad_ug ? 501 : st.st_gid);
        chmod(root, is_dir ? 0775 : (perm ? (perm | 0644) : 0644));
    }
    if (!is_dir) return;
    DIR *d = opendir(root);
    if (!d) return;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
        char child[1024];
        snprintf(child, sizeof(child), "%s/%s", root, de->d_name);
        repair_container_tree(child);
    }
    closedir(d);
}

static void register_embedded_system_apps(id ws) {
    NSFileManager *fm = [NSFileManager defaultManager];
    // Clean up old test/duplicate ScionIPA bundles for ipa-installer & test apps
    NSString *scionRoot = @"/private/var/mobile/Library/ScionIPA";
    for (NSString *u in [fm contentsOfDirectoryAtPath:scionRoot error:nil]) {
        NSString *cdir = [scionRoot stringByAppendingPathComponent:u];
        NSString *apath = [cdir stringByAppendingPathComponent:@"Application.app"];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[apath stringByAppendingPathComponent:@"Info.plist"]];
        NSString *bid = info[@"CFBundleIdentifier"] ?: @"";
        if ([bid isEqualToString:@"org.scionproject.ipa-installer"] ||
            [bid isEqualToString:@"org.scionproject.ipa-install-ui-check"] ||
            [bid isEqualToString:@"org.scionproject.ipa-install-source-check"] ||
            [bid isEqualToString:@"org.scionproject.ipa-install-check"]) {
            ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, sel_registerName("unregisterApplication:"), [NSURL fileURLWithPath:apath]);
            [fm removeItemAtPath:cdir error:nil];
        }
    }

    NSString *sysAppPath = nil;
    for (NSString *cand in @[@"/redwood/Applications/IPAInstaller.app", @"/Applications/IPAInstaller.app", @"/private/var/local/IPAInstaller.app"]) {
        if ([fm fileExistsAtPath:[cand stringByAppendingPathComponent:@"Info.plist"]]) {
            sysAppPath = cand;
            break;
        }
    }
    if (!sysAppPath) return;

    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[sysAppPath stringByAppendingPathComponent:@"Info.plist"]];
    NSString *bid = info[@"CFBundleIdentifier"] ?: @"org.scionproject.ipa-installer";
    NSString *dataContainer = create_mcm_container("MCMAppDataContainer", bid, @"/private/var/mobile/Containers/Data/Application");
    for (NSString *sub in @[@"Documents", @"Library", @"Library/Preferences", @"Library/Caches", @"tmp"]) {
        NSString *sd = [dataContainer stringByAppendingPathComponent:sub];
        [fm createDirectoryAtPath:sd withIntermediateDirectories:YES attributes:nil error:nil];
        chown(sd.UTF8String, 501, 501);
        chmod(sd.UTF8String, 0755);
    }
    chown(dataContainer.UTF8String, 501, 501);
    chmod(dataContainer.UTF8String, 0755);

    [fm createDirectoryAtPath:@"/private/var/mobile/Media/Downloads" withIntermediateDirectories:YES attributes:nil error:nil];
    chown("/private/var/mobile/Media/Downloads", 501, 501);
    chmod("/private/var/mobile/Media/Downloads", 0755);

    NSMutableDictionary *reg = [NSMutableDictionary dictionary];
    reg[@"ApplicationType"] = @"System";
    reg[@"CFBundleIdentifier"] = bid;
    reg[@"Path"] = sysAppPath;
    reg[@"Container"] = dataContainer;
    reg[@"EnvironmentVariables"] = @{
        @"CFFIXED_USER_HOME": dataContainer,
        @"HOME": dataContainer,
        @"TMPDIR": [dataContainer stringByAppendingPathComponent:@"tmp"]
    };
    reg[@"IsDeletable"] = @NO;
    reg[@"IsContainerized"] = @YES;
    reg[@"IsPlaceholder"] = @NO;
    reg[@"SignatureVersion"] = @(0x20400);

    BOOL ok = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, sel_registerName("registerApplicationDictionary:"), reg);
    printf("hakios-appinst: embedded System app %s at %s -> ok=%d\n", bid.UTF8String, sysAppPath.UTF8String, ok);
}

static void prune_var_bloat(NSFileManager *fm) {
    repair_container_tree("/private/var/containers/Data/System");
    repair_container_tree("/private/var/containers/Shared/SystemGroup");
    repair_container_tree("/private/var/mobile/Containers/Data");
    repair_container_tree("/private/var/mobile/Containers/Shared/AppGroup");
    for (NSString *sub in @[@"/private/var/db/diagnostics/Persist", @"/private/var/db/diagnostics/Special", @"/private/var/db/diagnostics/Signpost"]) {
        NSArray *items = [[fm contentsOfDirectoryAtPath:sub error:nil] sortedArrayUsingSelector:@selector(compare:)];
        if (items.count > 1) {
            for (NSUInteger i = 0; i + 1 < items.count; i++) {
                NSString *it = items[i];
                if ([it hasSuffix:@".tracev3"]) {
                    [fm removeItemAtPath:[sub stringByAppendingPathComponent:it] error:nil];
                }
            }
        }
    }
    // Reclaim Siri/VoiceServices/GeoPolygon MobileAsset downloads consuming 400+ MB on 1 GiB /private/var
    NSString *maRoot = @"/private/var/MobileAsset/AssetsV2";
    for (NSString *item in [fm contentsOfDirectoryAtPath:maRoot error:nil]) {
        if ([item containsString:@"Voice"] || [item containsString:@"Speech"] || [item containsString:@"GeoPolygon"] ||
            [item containsString:@"CarExperience"] || [item containsString:@"Trial"] || [item containsString:@"ContextKit"]) {
            [fm removeItemAtPath:[maRoot stringByAppendingPathComponent:item] error:nil];
        }
    }
    NSString *nsdl = @"/private/var/mobile/Library/Caches/com.apple.nsurlsessiond/Downloads";
    for (NSString *item in [fm contentsOfDirectoryAtPath:nsdl error:nil]) {
        [fm removeItemAtPath:[nsdl stringByAppendingPathComponent:item] error:nil];
    }
    for (NSString *pruneDir in @[@"/private/var/MobileAsset/AssetsV2/staging", @"/private/var/mobile/Library/DuetExpertCenter"]) {
        for (NSString *item in [fm contentsOfDirectoryAtPath:pruneDir error:nil]) {
            [fm removeItemAtPath:[pruneDir stringByAppendingPathComponent:item] error:nil];
        }
    }
    for (NSString *tmpItem in [fm contentsOfDirectoryAtPath:@"/private/var/tmp" error:nil]) {
        if ([tmpItem hasPrefix:@"hakios-extract-"] || [tmpItem hasSuffix:@".z"] ||
            [tmpItem hasPrefix:@"sb_"] || [tmpItem hasPrefix:@"stage_mc"] ||
            [tmpItem hasPrefix:@"open_mc"] || [tmpItem hasPrefix:@"queue_mc"] ||
            [tmpItem isEqualToString:@"seed_sb_profile"]) {
            [fm removeItemAtPath:[@"/private/var/tmp" stringByAppendingPathComponent:tmpItem] error:nil];
        }
    }
}

static id g_ne_cfg_ent_val = nil;

static int finalize_and_register_app(NSString *dstAppPath, NSString *bundleRoot, NSString *origBundleID, NSString *finalBundleID, long long itemID, NSDictionary *overrideEnts) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *mainPlistPath = [dstAppPath stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *preInfo = [NSDictionary dictionaryWithContentsOfFile:mainPlistPath];
    NSString *mainExecRel = preInfo[@"CFBundleExecutable"] ?: @"";

    NSDirectoryEnumerator *en = [fm enumeratorAtPath:dstAppPath];
    NSString *rel = nil;
    while ((rel = [en nextObject])) {
        NSString *full = [dstAppPath stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;
        if ([rel.lastPathComponent isEqualToString:@"Info.plist"] && origBundleID.length && ![origBundleID isEqualToString:finalBundleID]) {
            NSData *pd = [NSData dataWithContentsOfFile:full];
            id pl = [NSPropertyListSerialization propertyListWithData:pd options:NSPropertyListMutableContainersAndLeaves format:NULL error:NULL];
            if ([pl isKindOfClass:[NSDictionary class]]) {
                NSMutableDictionary *mp = [rewrite_obj(pl, origBundleID, finalBundleID) mutableCopy];
                if ([rel isEqualToString:@"Info.plist"] && [mp[@"CFBundleDisplayName"] isEqualToString:@"sing-box JB"]) {
                    mp[@"CFBundleDisplayName"] = @"sing-box";
                }
                NSData *out = [NSPropertyListSerialization dataWithPropertyList:mp format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
                [out writeToFile:full atomically:YES];
            }
        } else if (![rel containsString:@"Frameworks/"]) {
            int fd = open(full.UTF8String, O_RDONLY);
            if (fd >= 0) {
                uint32_t magic = 0;
                ssize_t nr = read(fd, &magic, 4);
                close(fd);
                if (nr == 4 && magic == 0xfeedfacf) {
                    NSData *bd = [NSData dataWithContentsOfFile:full];
                    NSDictionary *ents = overrideEnts ?: extract_macho_ents(bd);
                    NSDictionary *newEnts = (ents && origBundleID.length) ? rewrite_obj(ents, origBundleID, finalBundleID) : ents;
                    if (!overrideEnts && [rel isEqualToString:mainExecRel] &&
                        newEnts[@"com.apple.developer.networking.networkextension"] != nil) {
                        NSMutableDictionary *me = [newEnts mutableCopy];
                        me[@"com.apple.private.networkextension.configuration"] = g_ne_cfg_ent_val ?: @"super";
                        newEnts = me;
                    }
                    NSString *ident = newEnts[@"application-identifier"] ?: finalBundleID;
                    NSRange dot = [ident rangeOfString:@"."];
                    if (dot.location != NSNotFound && dot.location == 10) ident = [ident substringFromIndex:11];
                    resign_macho(full, newEnts, ident);
                    chmod(full.UTF8String, 0755);
                }
            }
        }
    }

    NSDictionary *appInfo = [NSDictionary dictionaryWithContentsOfFile:mainPlistPath];
    if (!appInfo) return 6;
    long long resolvedItemID = itemID;
    if (resolvedItemID <= 0) {
        NSDictionary *existingMeta = [NSDictionary dictionaryWithContentsOfFile:[bundleRoot stringByAppendingPathComponent:@"iTunesMetadata.plist"]];
        resolvedItemID = [existingMeta[@"itemId"] longLongValue];
        if (resolvedItemID <= 0 && [finalBundleID isEqualToString:@"io.nekohasekai.sfamt"]) resolvedItemID = 6785326793LL;
        if (resolvedItemID <= 0 && [finalBundleID isEqualToString:@"io.nekohasekai.sfavt"]) resolvedItemID = 6673731168LL;
        if (resolvedItemID <= 0) resolvedItemID = 1LL;
    }

    NSMutableDictionary *itunesMeta = [NSMutableDictionary dictionary];
    itunesMeta[@"softwareVersionBundleId"] = finalBundleID;
    itunesMeta[@"itemName"] = appInfo[@"CFBundleDisplayName"] ?: appInfo[@"CFBundleName"] ?: finalBundleID;
    itunesMeta[@"bundleShortVersionString"] = appInfo[@"CFBundleShortVersionString"] ?: @"1.0";
    itunesMeta[@"softwareVersionExternalIdentifier"] = @(870000001);
    itunesMeta[@"itemId"] = @(resolvedItemID);
    itunesMeta[@"genre"] = @"Utilities";
    itunesMeta[@"genreId"] = @(6002);
    [itunesMeta writeToFile:[bundleRoot stringByAppendingPathComponent:@"iTunesMetadata.plist"] atomically:YES];

    chown_recursive(bundleRoot, 501, 501);

    NSString *mainExec = [dstAppPath stringByAppendingPathComponent:appInfo[@"CFBundleExecutable"] ?: @""];
    NSDictionary *appEnts = extract_macho_ents([NSData dataWithContentsOfFile:mainExec]) ?: @{};

    NSString *dataContainer = create_mcm_container("MCMAppDataContainer", finalBundleID, @"/private/var/mobile/Containers/Data/Application");
    NSDictionary *appGroups = make_group_containers(appEnts);

    NSMutableDictionary *reg = [NSMutableDictionary dictionary];
    reg[@"ApplicationType"] = @"User";
    reg[@"CFBundleIdentifier"] = finalBundleID;
    reg[@"Path"] = dstAppPath;
    reg[@"BundleContainer"] = bundleRoot;
    if (dataContainer) {
        reg[@"Container"] = dataContainer;
        reg[@"EnvironmentVariables"] = @{
            @"CFFIXED_USER_HOME": dataContainer,
            @"HOME": dataContainer,
            @"TMPDIR": [dataContainer stringByAppendingPathComponent:@"tmp"]
        };
    }
    reg[@"IsDeletable"] = @YES;
    reg[@"IsContainerized"] = @YES;
    reg[@"IsPlaceholder"] = @NO;
    reg[@"SignatureVersion"] = @(0x20400);
    reg[@"SignerIdentity"] = @"Apple iPhone OS Application Signing";
    reg[@"Entitlements"] = appEnts;
    if (appGroups.count) reg[@"GroupContainers"] = appGroups;

    NSMutableDictionary *plugins = [NSMutableDictionary dictionary];
    for (NSString *sub in @[@"PlugIns", @"Extensions"]) {
        NSString *pdir = [dstAppPath stringByAppendingPathComponent:sub];
        for (NSString *item in [fm contentsOfDirectoryAtPath:pdir error:nil]) {
            if (![item.pathExtension isEqualToString:@"appex"]) continue;
            NSString *ppath = [pdir stringByAppendingPathComponent:item];
            NSDictionary *pinfo = [NSDictionary dictionaryWithContentsOfFile:[ppath stringByAppendingPathComponent:@"Info.plist"]];
            NSString *pbid = pinfo[@"CFBundleIdentifier"];
            if (!pbid.length) continue;
            NSString *pexec = [ppath stringByAppendingPathComponent:pinfo[@"CFBundleExecutable"] ?: @""];
            NSDictionary *pents = extract_macho_ents([NSData dataWithContentsOfFile:pexec]) ?: @{};
            NSString *pcont = create_mcm_container("MCMPluginKitPluginDataContainer", pbid, @"/private/var/mobile/Containers/Data/PluginKitPlugin");
            NSDictionary *pgroups = make_group_containers(pents);
            NSMutableDictionary *pd = [NSMutableDictionary dictionary];
            pd[@"ApplicationType"] = @"PluginKitPlugin";
            pd[@"CFBundleIdentifier"] = pbid;
            pd[@"Path"] = ppath;
            pd[@"PluginOwnerBundleID"] = finalBundleID;
            pd[@"SignatureVersion"] = @(0x20400);
            pd[@"Entitlements"] = pents;
            if (pcont) {
                pd[@"Container"] = pcont;
                pd[@"EnvironmentVariables"] = @{
                    @"CFFIXED_USER_HOME": pcont,
                    @"HOME": pcont,
                    @"TMPDIR": [pcont stringByAppendingPathComponent:@"tmp"]
                };
            }
            if (pgroups.count) pd[@"GroupContainers"] = pgroups;
            plugins[pbid] = pd;
        }
    }
    if (plugins.count) reg[@"_LSBundlePlugins"] = plugins;

    Class WS = objc_getClass("LSApplicationWorkspace");
    id ws = ((id (*)(Class, SEL))objc_msgSend)(WS, sel_registerName("defaultWorkspace"));
    BOOL ok = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, sel_registerName("registerApplicationDictionary:"), reg);
    BOOL inst = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, sel_registerName("applicationIsInstalled:"), finalBundleID);
    printf("hakios-appinst: registered %s at %s (itemID=%lld) -> ok=%d installed=%d\n",
           finalBundleID.UTF8String, dstAppPath.UTF8String, resolvedItemID, ok, inst);
    if (ok && inst) return 0;

    int osMajor = (int)[[NSProcessInfo processInfo] operatingSystemVersion].majorVersion;
    if (osMajor >= 26) {
        NSString *safeBid = [[finalBundleID componentsSeparatedByCharactersInSet:
            [[NSCharacterSet alphanumericCharacterSet] invertedSet]] componentsJoinedByString:@"_"];
        NSString *candName = dstAppPath.lastPathComponent;
        NSString *sysDst = [@"/Applications" stringByAppendingPathComponent:candName];
        NSString *marker = [sysDst stringByAppendingPathComponent:@".hakios-user-app"];
        if ([fm fileExistsAtPath:sysDst] && ![fm fileExistsAtPath:marker]) {
            NSDictionary *exInfo = [NSDictionary dictionaryWithContentsOfFile:[sysDst stringByAppendingPathComponent:@"Info.plist"]];
            if (![exInfo[@"CFBundleIdentifier"] isEqualToString:finalBundleID]) {
                sysDst = [@"/Applications" stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.app", safeBid.length ? safeBid : @"UserApp"]];
            }
        }
        NSString *tmpDst = [sysDst stringByAppendingString:@".hakios-new"];
        [fm removeItemAtPath:tmpDst error:nil];
        if ([fm copyItemAtPath:dstAppPath toPath:tmpDst error:nil]) {
            [finalBundleID writeToFile:[tmpDst stringByAppendingPathComponent:@".hakios-user-app"]
                            atomically:YES encoding:NSUTF8StringEncoding error:nil];
            chown_recursive(tmpDst, 0, 0);
            chmod(tmpDst.UTF8String, 0755);
            NSDirectoryEnumerator *pe = [fm enumeratorAtPath:tmpDst];
            NSString *prel = nil;
            while ((prel = [pe nextObject])) {
                NSString *pfull = [tmpDst stringByAppendingPathComponent:prel];
                struct stat pst;
                if (lstat(pfull.UTF8String, &pst) == 0 && !S_ISLNK(pst.st_mode)) {
                    mode_t m = (pst.st_mode & 07777) & ~(S_IWGRP | S_IWOTH);
                    if (S_ISDIR(pst.st_mode) || (m & 0100)) m |= 0755;
                    else m |= 0644;
                    chmod(pfull.UTF8String, m);
                }
            }
            if (mainExecRel.length) {
                chmod([tmpDst stringByAppendingPathComponent:mainExecRel].UTF8String, 0755);
            }
            [fm removeItemAtPath:sysDst error:nil];
            if ([fm moveItemAtPath:tmpDst toPath:sysDst error:nil]) {
                NSString *idRoot = @"/private/var/mobile/Containers/Data/InternalDaemon";
                for (NSString *du in [fm contentsOfDirectoryAtPath:idRoot error:nil]) {
                    NSString *cdir = [[idRoot stringByAppendingPathComponent:du] stringByAppendingPathComponent:@"Library/Caches"];
                    for (NSString *cf in [fm contentsOfDirectoryAtPath:cdir error:nil]) {
                        if ([cf containsString:@"com.apple.LaunchServices-"] && [cf hasSuffix:@".csstore"]) {
                            [fm removeItemAtPath:[cdir stringByAppendingPathComponent:cf] error:nil];
                        }
                    }
                }
                const char *ka = access("/var/jb/usr/bin/killall", X_OK) == 0 ? "/var/jb/usr/bin/killall" : "/usr/bin/killall";
                if (access(ka, X_OK) == 0) {
                    pid_t kpid = fork();
                    if (kpid == 0) {
                        execl(ka, "killall", "-9", "lsd", NULL);
                        _exit(0);
                    }
                    if (kpid > 0) waitpid(kpid, NULL, 0);
                }
                sync();
                printf("hakios-appinst: staged %s at %s and invalidated lsd cache for iOS %d\n",
                       finalBundleID.UTF8String, sysDst.UTF8String, osMajor);
                return 0;
            }
        }
        [fm removeItemAtPath:tmpDst error:nil];
    }
    return 7;
}

static int install_archive(NSString *pkgPath, NSString *targetBundleID, long long itemID) {
    NSFileManager *fm = [NSFileManager defaultManager];
    prune_var_bloat(fm);
    void *la = dlopen("/usr/lib/libarchive.2.dylib", RTLD_NOW);
    if (!la) { fprintf(stderr, "libarchive unavailable\n"); return 1; }

    archive *(*ar_new)(void) = dlsym(la, "archive_read_new");
    int (*ar_all_fmt)(archive *) = dlsym(la, "archive_read_support_format_all");
    int (*ar_all_flt)(archive *) = dlsym(la, "archive_read_support_filter_all");
    int (*ar_open_file)(archive *, const char *, size_t) = dlsym(la, "archive_read_open_filename");
    int (*ar_open_mem)(archive *, const void *, size_t) = dlsym(la, "archive_read_open_memory");
    int (*ar_next)(archive *, archive_entry **) = dlsym(la, "archive_read_next_header");
    const char *(*ae_path)(archive_entry *) = dlsym(la, "archive_entry_pathname");
    int64_t (*ae_size)(archive_entry *) = dlsym(la, "archive_entry_size");
    unsigned int (*ae_type)(archive_entry *) = dlsym(la, "archive_entry_filetype");
    unsigned int (*ae_perm)(archive_entry *) = dlsym(la, "archive_entry_perm");
    ssize_t (*ar_data)(archive *, void *, size_t) = dlsym(la, "archive_read_data");
    int (*ar_free)(archive *) = dlsym(la, "archive_read_free");

    NSMutableData *innerTar = nil;
    if ([pkgPath.pathExtension.lowercaseString isEqualToString:@"deb"]) {
        archive *a = ar_new(); ar_all_fmt(a); ar_all_flt(a);
        if (ar_open_file(a, pkgPath.UTF8String, 65536) != 0) { ar_free(a); return 2; }
        archive_entry *e = NULL;
        while (ar_next(a, &e) == 0) {
            if (strncmp(ae_path(e), "data.tar", 8) == 0) {
                innerTar = [NSMutableData dataWithLength:(NSUInteger)ae_size(e)];
                ar_data(a, innerTar.mutableBytes, (size_t)ae_size(e));
                break;
            }
        }
        ar_free(a);
        if (!innerTar) return 3;
    }

    NSString *prelimBundleID = targetBundleID.length ? targetBundleID : [[NSUUID UUID] UUIDString];
    NSString *bundleRoot = create_mcm_container("MCMAppContainer", prelimBundleID, @"/private/var/containers/Bundle/Application");

    archive *ta = ar_new(); ar_all_fmt(ta); ar_all_flt(ta);
    int r = innerTar ? ar_open_mem(ta, innerTar.bytes, innerTar.length) : ar_open_file(ta, pkgPath.UTF8String, 65536);
    if (r != 0) { ar_free(ta); return 4; }

    NSString *appFolderName = nil;
    archive_entry *e = NULL;
    int osMajor = (int)[[NSProcessInfo processInfo] operatingSystemVersion].majorVersion;

    while (ar_next(ta, &e) == 0) {
        NSString *ep = [NSString stringWithUTF8String:ae_path(e)];
        NSRange ar = [ep rangeOfString:@".app/"];
        if (ar.location == NSNotFound) continue;
        NSString *prefix = [ep substringToIndex:ar.location + 4];
        NSString *candName = prefix.lastPathComponent;
        if (!appFolderName) {
            appFolderName = candName;
            [fm removeItemAtPath:[bundleRoot stringByAppendingPathComponent:appFolderName] error:nil];
        }
        NSRange appStart = [ep rangeOfString:[candName stringByAppendingString:@"/"]];
        if (appStart.location == NSNotFound) continue;
        NSString *rel = [ep substringFromIndex:NSMaxRange(appStart)];
        if (rel.length == 0) continue;
        if (osMajor < 18 && [rel hasPrefix:@"PlugIns/WidgetExtension.appex"]) continue;

        NSString *dst = [[bundleRoot stringByAppendingPathComponent:appFolderName] stringByAppendingPathComponent:rel];
        unsigned int ft = ae_type(e);
        if (ft == 0040000) {
            [fm createDirectoryAtPath:dst withIntermediateDirectories:YES attributes:nil error:nil];
        } else if (ft == 0100000) {
            [fm createDirectoryAtPath:[dst stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
            int fd = open(dst.UTF8String, O_WRONLY | O_CREAT | O_TRUNC, ae_perm(e) ?: 0644);
            if (fd >= 0) {
                uint8_t buf[65536];
                int64_t rem = ae_size(e);
                while (rem > 0) {
                    ssize_t got = ar_data(ta, buf, (size_t)(rem > 65536 ? 65536 : rem));
                    if (got <= 0) break;
                    if (write(fd, buf, (size_t)got) != got) { close(fd); ar_free(ta); return 9; }
                    rem -= got;
                }
                close(fd);
                chmod(dst.UTF8String, ae_perm(e) ?: 0644);
            }
        }
    }
    ar_free(ta);
    innerTar = nil;
    if (!appFolderName) return 5;

    NSString *dstAppPath = [bundleRoot stringByAppendingPathComponent:appFolderName];
    NSDictionary *origInfo = [NSDictionary dictionaryWithContentsOfFile:[dstAppPath stringByAppendingPathComponent:@"Info.plist"]];
    NSString *origBundleID = origInfo[@"CFBundleIdentifier"] ?: prelimBundleID;
    NSString *finalBundleID = targetBundleID.length ? targetBundleID : origBundleID;

    return finalize_and_register_app(dstAppPath, bundleRoot, origBundleID, finalBundleID, itemID, nil);
}

static void write_opaque_icon_png(NSString *srcImgPath, NSString *dstPngPath, size_t dim) {
    CGImageRef srcImg = NULL;
    if (srcImgPath.length && [[NSFileManager defaultManager] fileExistsAtPath:srcImgPath]) {
        CGImageSourceRef isrc = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:srcImgPath], NULL);
        if (isrc) {
            srcImg = CGImageSourceCreateImageAtIndex(isrc, 0, NULL);
            CFRelease(isrc);
        }
    }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, dim, dim, 8, dim * 4, cs, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    if (ctx) {
        CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
        CGContextFillRect(ctx, CGRectMake(0, 0, dim, dim));
        if (srcImg) {
            CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
            CGContextDrawImage(ctx, CGRectMake(0, 0, dim, dim), srcImg);
        } else {
            CGContextSetRGBFillColor(ctx, 0.12, 0.48, 0.96, 1.0);
            CGContextFillRect(ctx, CGRectMake(0, 0, dim, dim));
        }
        CGImageRef outImg = CGBitmapContextCreateImage(ctx);
        if (outImg) {
            CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:dstPngPath], CFSTR("public.png"), 1, NULL);
            if (dest) {
                CGImageDestinationAddImage(dest, outImg, NULL);
                CGImageDestinationFinalize(dest);
                CFRelease(dest);
            }
            CGImageRelease(outImg);
        }
        CGContextRelease(ctx);
    }
    if (srcImg) CGImageRelease(srcImg);
    CGColorSpaceRelease(cs);
}

static int install_webapp(NSString *bundleID, long long itemID, NSString *appName, NSString *version, NSString *webURL, NSString *iconFile) {
    NSFileManager *fm = [NSFileManager defaultManager];
    prune_var_bloat(fm);
    const char *stub = access("/redwood/bin/hakios-webapp", R_OK) == 0 ? "/redwood/bin/hakios-webapp" : (access("/usr/local/bin/hakios-webapp", R_OK) == 0 ? "/usr/local/bin/hakios-webapp" : "/private/var/local/hakios-webapp");
    if (access(stub, R_OK) != 0) {
        fprintf(stderr, "missing hakios-webapp stub at %s\n", stub);
        return 10;
    }

    NSString *bundleRoot = create_mcm_container("MCMAppContainer", bundleID, @"/private/var/containers/Bundle/Application");
    NSString *safeFolder = [[bundleID componentsSeparatedByCharactersInSet:[[NSCharacterSet alphanumericCharacterSet] invertedSet]] componentsJoinedByString:@"_"];
    NSString *dstAppPath = [bundleRoot stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.app", safeFolder.length ? safeFolder : @"App"]];
    [fm removeItemAtPath:dstAppPath error:nil];
    [fm createDirectoryAtPath:dstAppPath withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *execName = @"HakiosWebApp";
    NSString *execDst = [dstAppPath stringByAppendingPathComponent:execName];
    [fm copyItemAtPath:[NSString stringWithUTF8String:stub] toPath:execDst error:nil];
    chmod(execDst.UTF8String, 0755);
    [@"APPL????" writeToFile:[dstAppPath stringByAppendingPathComponent:@"PkgInfo"] atomically:YES encoding:NSUTF8StringEncoding error:nil];

    write_opaque_icon_png(iconFile, [dstAppPath stringByAppendingPathComponent:@"AppIcon60x60@2x.png"], 120);
    write_opaque_icon_png(iconFile, [dstAppPath stringByAppendingPathComponent:@"AppIcon60x60@3x.png"], 180);

    NSDictionary *plist = @{
        @"CFBundleExecutable": execName,
        @"CFBundleIdentifier": bundleID,
        @"CFBundleName": appName.length ? appName : bundleID,
        @"CFBundleDisplayName": appName.length ? appName : bundleID,
        @"CFBundlePackageType": @"APPL",
        @"CFBundleShortVersionString": version.length ? version : @"1.0",
        @"CFBundleVersion": @"1",
        @"MinimumOSVersion": @"15.0",
        @"LSRequiresIPhoneOS": @YES,
        @"UIDeviceFamily": @[@1, @2],
        @"UILaunchScreen": @{},
        @"CFBundleIcons": @{
            @"CFBundlePrimaryIcon": @{
                @"CFBundleIconFiles": @[@"AppIcon60x60"],
                @"UIPrerenderedIcon": @YES
            }
        },
        @"NSAppTransportSecurity": @{@"NSAllowsArbitraryLoads": @YES},
        @"HakiosWebAppURL": webURL.length ? webURL : @"https://chatgpt.com/"
    };
    NSData *plData = [NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    [plData writeToFile:[dstAppPath stringByAppendingPathComponent:@"Info.plist"] atomically:YES];

    NSDictionary *ents = @{
        @"application-identifier": bundleID,
        @"com.apple.runningboard.assertions.webkit": @YES,
        @"com.apple.private.webkit.use-xpc-endpoint": @YES,
        @"com.apple.security.network.client": @YES
    };
    return finalize_and_register_app(dstAppPath, bundleRoot, bundleID, bundleID, itemID, ents);
}

static int rescan_containers(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    prune_var_bloat(fm);
    Class WS = objc_getClass("LSApplicationWorkspace");
    id ws = ((id (*)(Class, SEL))objc_msgSend)(WS, sel_registerName("defaultWorkspace"));
    NSString *base = @"/private/var/containers/Bundle/Application";
    for (NSString *uuid in [fm contentsOfDirectoryAtPath:base error:nil]) {
        NSString *broot = [base stringByAppendingPathComponent:uuid];
        NSDictionary *meta = [NSDictionary dictionaryWithContentsOfFile:[broot stringByAppendingPathComponent:@"iTunesMetadata.plist"]];
        long long iid = [meta[@"itemId"] longLongValue];
        for (NSString *sub in [fm contentsOfDirectoryAtPath:broot error:nil]) {
            if (![sub.pathExtension isEqualToString:@"app"]) continue;
            NSString *appPath = [broot stringByAppendingPathComponent:sub];
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[appPath stringByAppendingPathComponent:@"Info.plist"]];
            NSString *bid = info[@"CFBundleIdentifier"];
            if (!bid.length) continue;
            BOOL inst = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, sel_registerName("applicationIsInstalled:"), bid);
            if (!inst) {
                finalize_and_register_app(appPath, broot, bid, bid, iid, nil);
            }
        }
    }
    register_embedded_system_apps(ws);
    return 0;
}

static int uninstall_bundle(NSString *bundleID) {
    Class WS = objc_getClass("LSApplicationWorkspace");
    id ws = ((id (*)(Class, SEL))objc_msgSend)(WS, sel_registerName("defaultWorkspace"));
    Class ProxyCls = objc_getClass("LSApplicationProxy");
    id proxy = ProxyCls ? ((id (*)(Class, SEL, id))objc_msgSend)(ProxyCls, sel_registerName("applicationProxyForIdentifier:"), bundleID) : nil;
    NSURL *burl = (proxy && [proxy respondsToSelector:sel_registerName("bundleURL")])
        ? ((id (*)(id, SEL))objc_msgSend)(proxy, sel_registerName("bundleURL")) : nil;
    BOOL ok = NO;
    if (burl) {
        ok = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, sel_registerName("unregisterApplication:"), burl);
        NSString *parent = burl.path.stringByDeletingLastPathComponent;
        if ([parent hasPrefix:@"/private/var/containers/Bundle/Application/"]) {
            [[NSFileManager defaultManager] removeItemAtPath:parent error:nil];
        }
    }
    printf("hakios-appinst: uninstalled %s -> ok=%d\n", bundleID.UTF8String, ok);
    return ok ? 0 : 1;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_NOW);
        dlopen("/System/Library/PrivateFrameworks/MobileContainerManager.framework/MobileContainerManager", RTLD_NOW);
        if (argc >= 3 && strcmp(argv[1], "install") == 0) {
            NSString *pkg = [NSString stringWithUTF8String:argv[2]];
            NSString *bid = argc >= 4 ? [NSString stringWithUTF8String:argv[3]] : nil;
            long long iid = argc >= 5 ? atoll(argv[4]) : 0;
            return install_archive(pkg, bid, iid);
        }
        if (argc >= 7 && strcmp(argv[1], "install-webapp") == 0) {
            NSString *bid = [NSString stringWithUTF8String:argv[2]];
            long long iid = atoll(argv[3]);
            NSString *name = [NSString stringWithUTF8String:argv[4]];
            NSString *ver = [NSString stringWithUTF8String:argv[5]];
            NSString *url = [NSString stringWithUTF8String:argv[6]];
            NSString *icon = argc >= 8 ? [NSString stringWithUTF8String:argv[7]] : @"";
            return install_webapp(bid, iid, name, ver, url, icon);
        }
        if (argc >= 2 && strcmp(argv[1], "rescan") == 0) {
            return rescan_containers();
        }
        if (argc >= 3 && strcmp(argv[1], "reregister") == 0) {
            if (argc >= 4 && strcmp(argv[3], "bool") == 0) g_ne_cfg_ent_val = @YES;
            NSString *target = [NSString stringWithUTF8String:argv[2]];
            NSFileManager *fm = [NSFileManager defaultManager];
            prune_var_bloat(fm);
            Class WS = objc_getClass("LSApplicationWorkspace");
            id ws = ((id (*)(Class, SEL))objc_msgSend)(WS, sel_registerName("defaultWorkspace"));
            NSString *base = @"/private/var/containers/Bundle/Application";
            for (NSString *uuid in [fm contentsOfDirectoryAtPath:base error:nil]) {
                NSString *broot = [base stringByAppendingPathComponent:uuid];
                NSDictionary *meta = [NSDictionary dictionaryWithContentsOfFile:[broot stringByAppendingPathComponent:@"iTunesMetadata.plist"]];
                long long iid = [meta[@"itemId"] longLongValue];
                for (NSString *sub in [fm contentsOfDirectoryAtPath:broot error:nil]) {
                    if (![sub.pathExtension isEqualToString:@"app"]) continue;
                    NSString *appPath = [broot stringByAppendingPathComponent:sub];
                    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[appPath stringByAppendingPathComponent:@"Info.plist"]];
                    if ([info[@"CFBundleIdentifier"] isEqualToString:target]) {
                        ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, sel_registerName("unregisterApplication:"), [NSURL fileURLWithPath:appPath]);
                        usleep(500000);
                        return finalize_and_register_app(appPath, broot, target, target, iid, nil);
                    }
                }
            }
            return 1;
        }
        if (argc >= 3 && strcmp(argv[1], "uninstall") == 0) {
            return uninstall_bundle([NSString stringWithUTF8String:argv[2]]);
        }
        if (argc >= 3 && strcmp(argv[1], "launch") == 0) {
            Class WS = objc_getClass("LSApplicationWorkspace");
            id ws = ((id (*)(Class, SEL))objc_msgSend)(WS, sel_registerName("defaultWorkspace"));
            BOOL ok = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, sel_registerName("openApplicationWithBundleID:"), [NSString stringWithUTF8String:argv[2]]);
            printf("openApplicationWithBundleID(%s) = %d\n", argv[2], ok);
            return ok ? 0 : 1;
        }
        fprintf(stderr, "usage: hakios-appinst install PKG [BUNDLE_ID] [ITEM_ID] | install-webapp BUNDLE_ID ITEM_ID NAME VER URL [ICON] | rescan | reregister BUNDLE_ID | uninstall BUNDLE_ID | launch BUNDLE_ID\n");
        return 2;
    }
}
