// SPDX-License-Identifier: MIT-0
#import "IPAInstall.h"
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <libkern/OSByteOrder.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;
extern int posix_spawnattr_set_persona_np(const posix_spawnattr_t * __restrict, uid_t, uint32_t);
extern int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t * __restrict, uid_t);
extern int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t * __restrict, gid_t);
#ifndef POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE
#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
#endif

// libarchive is shipped by the A21s system image. The iOS SDK ships its library stub.
struct archive;
struct archive_entry;
extern struct archive *archive_read_new(void);
extern int archive_read_support_format_zip(struct archive *);
extern int archive_read_open_filename(struct archive *, const char *, size_t);
extern int archive_read_next_header(struct archive *, struct archive_entry **);
extern const char *archive_entry_pathname(struct archive_entry *);
extern unsigned int archive_entry_filetype(struct archive_entry *);
extern unsigned int archive_entry_perm(struct archive_entry *);
extern const char *archive_entry_hardlink(struct archive_entry *);
extern ssize_t archive_read_data(struct archive *, void *, size_t);
extern int archive_read_free(struct archive *);

static void IPAError(NSError **error, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"org.scionproject.ipa-installer"
                                           code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
}

static BOOL WriteEntry(struct archive *reader, struct archive_entry *entry, NSURL *destination) {
    mode_t mode = (archive_entry_perm(entry) & 0111) ? 0755 : 0644;
    int fd = open(destination.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode);
    if (fd < 0) return NO;
    BOOL ok = YES;
    char buffer[32768];
    ssize_t length;
    while ((length = archive_read_data(reader, buffer, sizeof(buffer))) > 0) {
        ssize_t offset = 0;
        while (offset < length) {
            ssize_t written = write(fd, buffer + offset, (size_t)(length - offset));
            if (written < 0 && errno == EINTR) continue;
            if (written <= 0) { ok = NO; break; }
            offset += written;
        }
        if (!ok) break;
    }
    return close(fd) == 0 && ok && length == 0;
}

static BOOL ExtractIPA(NSURL *source, NSURL *bundle, NSError **error) {
    struct archive *reader = archive_read_new();
    if (!reader) {
        IPAError(error, @"Couldn’t start reading the archive.");
        return NO;
    }
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *appFolder = nil;
    NSString *problem = nil;
    struct archive_entry *entry;
    int status = archive_read_support_format_zip(reader);
    if (status == 0) status = archive_read_open_filename(reader, source.fileSystemRepresentation, 32768);
    while (status == 0 && (status = archive_read_next_header(reader, &entry)) == 0) {
        @autoreleasepool {
            const char *rawPath = archive_entry_pathname(entry);
            NSString *path = rawPath ? @(rawPath) : nil;
            if ([path hasSuffix:@"/"]) path = [path substringToIndex:path.length - 1];
            NSArray<NSString *> *parts = [path componentsSeparatedByString:@"/"];
            if (parts.count < 2 || ![parts[0] isEqualToString:@"Payload"]) continue;
            if (![parts[1].pathExtension.lowercaseString isEqualToString:@"app"]) continue;
            if (!appFolder) appFolder = parts[1];
            if (![appFolder isEqualToString:parts[1]]) {
                problem = @"The IPA contains more than one app.";
                break;
            }
            NSURL *destination = bundle;
            for (NSUInteger index = 2; index < parts.count; index++) {
                NSString *part = parts[index];
                if (!part.length || [part isEqualToString:@"."] || [part isEqualToString:@".."] ||
                    [part containsString:@"\\"]) {
                    problem = @"The IPA contains an unsafe file path.";
                    break;
                }
                destination = [destination URLByAppendingPathComponent:part];
            }
            if (problem) break;
            unsigned int type = archive_entry_filetype(entry);
            if (archive_entry_hardlink(entry) || (type != S_IFDIR && type != S_IFREG) ||
                (parts.count == 2 && type != S_IFDIR)) {
                problem = @"The IPA contains a link or an unsupported file type.";
                break;
            }
            NSURL *directory = type == S_IFDIR ? destination : destination.URLByDeletingLastPathComponent;
            if (![files createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:error]) break;
            if (type == S_IFREG && !WriteEntry(reader, entry, destination)) {
                problem = @"Couldn’t extract the IPA. It may be damaged or storage may be full.";
                break;
            }
        }
    }
    archive_read_free(reader);
    if (problem) IPAError(error, problem);
    if (!problem && status != 1 && (!error || !*error)) IPAError(error, @"The file is not a readable IPA archive.");
    if (!problem && status == 1 && !appFolder) IPAError(error, @"The IPA has no app in its Payload folder.");
    return !problem && status == 1 && appFolder != nil;
}

static BOOL AvailableARM64Executable(NSURL *url) {
    NSData *data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:nil];
    const uint8_t *bytes = data.bytes;
    NSUInteger length = data.length;
    if (length < sizeof(struct mach_header_64)) return NO;
    struct fat_header fat;
    memcpy(&fat, bytes, sizeof(fat));
    if (OSSwapBigToHostInt32(fat.magic) == FAT_MAGIC) {
        uint32_t count = OSSwapBigToHostInt32(fat.nfat_arch);
        if (count > (length - sizeof(fat)) / sizeof(struct fat_arch)) return NO;
        BOOL found = NO;
        for (uint32_t i = 0; i < count; i++) {
            struct fat_arch slice;
            memcpy(&slice, bytes + sizeof(fat) + i * sizeof(slice), sizeof(slice));
            if (OSSwapBigToHostInt32(slice.cputype) != CPU_TYPE_ARM64 ||
                (OSSwapBigToHostInt32(slice.cpusubtype) & ~CPU_SUBTYPE_MASK) == CPU_SUBTYPE_ARM64E) continue;
            NSUInteger offset = OSSwapBigToHostInt32(slice.offset);
            NSUInteger size = OSSwapBigToHostInt32(slice.size);
            if (offset > length || size > length - offset) return NO;
            bytes += offset;
            length = size;
            found = YES;
            break;
        }
        if (!found || length < sizeof(struct mach_header_64)) return NO;
    }
    struct mach_header_64 header;
    memcpy(&header, bytes, sizeof(header));
    if (header.magic != MH_MAGIC_64 || header.cputype != CPU_TYPE_ARM64 || header.filetype != MH_EXECUTE ||
        (header.cpusubtype & ~CPU_SUBTYPE_MASK) == CPU_SUBTYPE_ARM64E ||
        header.sizeofcmds > length - sizeof(header)) return NO;

    NSUInteger offset = sizeof(header);
    NSUInteger end = offset + header.sizeofcmds;
    BOOL ios = NO;
    for (uint32_t i = 0; i < header.ncmds; i++) {
        struct load_command command;
        if (end - offset < sizeof(command)) return NO;
        memcpy(&command, bytes + offset, sizeof(command));
        if (command.cmdsize < sizeof(command) || command.cmdsize > end - offset) return NO;
        if (command.cmd == LC_ENCRYPTION_INFO || command.cmd == LC_ENCRYPTION_INFO_64) {
            struct encryption_info_command encryption;
            if (command.cmdsize < sizeof(encryption)) return NO;
            memcpy(&encryption, bytes + offset, sizeof(encryption));
            if (encryption.cryptid != 0) return NO;
        } else if (command.cmd == LC_BUILD_VERSION) {
            struct build_version_command version;
            if (command.cmdsize < sizeof(version)) return NO;
            memcpy(&version, bytes + offset, sizeof(version));
            ios = version.platform == PLATFORM_IOS;
        } else if (command.cmd == LC_VERSION_MIN_IPHONEOS) {
            ios = YES;
        }
        offset += command.cmdsize;
    }
    return ios;
}

static id AppWorkspace(void) {
    dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY);
    return ((id (*)(id, SEL))objc_msgSend)(objc_getClass("LSApplicationWorkspace"),
                                         sel_registerName("defaultWorkspace"));
}

static NSString *InstallBundle(NSURL *bundle, NSURL *container, NSURL *data, NSString *expectedBundleID,
                               NSString **name, NSError **error) {
    NSURL *infoURL = [bundle URLByAppendingPathComponent:@"Info.plist"];
    NSNumber *size = nil;
    if (![infoURL getResourceValue:&size forKey:NSURLFileSizeKey error:nil] || size.unsignedLongLongValue > 1048576) {
        IPAError(error, @"The app is missing a valid Info.plist.");
        return nil;
    }
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:infoURL];
    NSString *bundleID = info[@"CFBundleIdentifier"];
    NSString *executable = info[@"CFBundleExecutable"];
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-"] invertedSet];
    if (![info[@"CFBundlePackageType"] isEqual:@"APPL"] ||
        ![bundleID isKindOfClass:NSString.class] || !bundleID.length || bundleID.length > 255 ||
        [bundleID rangeOfCharacterFromSet:invalid].location != NSNotFound ||
        [bundleID.lowercaseString hasPrefix:@"com.apple."] ||
        ![executable isKindOfClass:NSString.class] || !executable.length ||
        ![executable isEqualToString:executable.lastPathComponent] ||
        [executable isEqualToString:@"."] || [executable isEqualToString:@".."]) {
        IPAError(error, @"The IPA has invalid app metadata or uses a reserved bundle identifier.");
        return nil;
    }
    if (expectedBundleID.length && ![bundleID isEqualToString:expectedBundleID]) {
        IPAError(error, @"The downloaded IPA does not match the catalog’s bundle identifier.");
        return nil;
    }

    NSString *minimum = info[@"MinimumOSVersion"];
    NSOperatingSystemVersion version = NSProcessInfo.processInfo.operatingSystemVersion;
    NSString *current = [NSString stringWithFormat:@"%ld.%ld.%ld", (long)version.majorVersion,
                         (long)version.minorVersion, (long)version.patchVersion];
    if ([minimum isKindOfClass:NSString.class] &&
        [minimum compare:current options:NSNumericSearch] == NSOrderedDescending) {
        IPAError(error, [NSString stringWithFormat:@"This app requires iOS %@ or later.", minimum]);
        return nil;
    }
    NSURL *binary = [bundle URLByAppendingPathComponent:executable];
    if (!AvailableARM64Executable(binary) || chmod(binary.fileSystemRepresentation, 0755) != 0) {
        IPAError(error, @"This IPA needs an unencrypted arm64 executable built for iOS.");
        return nil;
    }

    id ws = AppWorkspace();
    SEL installed = sel_registerName("applicationIsInstalled:");
    SEL add = sel_registerName("registerApplicationDictionary:");
    if (![ws respondsToSelector:installed] || ![ws respondsToSelector:add]) {
        IPAError(error, @"Scion’s local app registration service is unavailable.");
        return nil;
    }
    if (((BOOL (*)(id, SEL, id))objc_msgSend)(ws, installed, bundleID)) {
        IPAError(error, @"An app with this bundle identifier is already installed.");
        return nil;
    }
    NSURL *temp = [data URLByAppendingPathComponent:@"tmp" isDirectory:YES];
    for (NSString *folder in @[@"Documents", @"Library", @"tmp"]) {
        NSURL *directory = [data URLByAppendingPathComponent:folder isDirectory:YES];
        if (![NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES
            attributes:@{NSFilePosixPermissions: @0700} error:error]) return nil;
    }
    NSDictionary *record = @{
        @"ApplicationType": @"User",
        @"CFBundleIdentifier": bundleID,
        @"Path": bundle.path,
        @"BundleContainer": container.path,
        @"Container": data.path,
        @"EnvironmentVariables": @{@"HOME": data.path, @"CFFIXED_USER_HOME": data.path, @"TMPDIR": temp.path},
        @"IsDeletable": @YES, @"IsContainerized": @YES, @"IsPlaceholder": @NO,
    };
    if (!((BOOL (*)(id, SEL, id))objc_msgSend)(ws, add, record) ||
        !((BOOL (*)(id, SEL, id))objc_msgSend)(ws, installed, bundleID)) {
        IPAError(error, @"Scion couldn’t register this app with SpringBoard.");
        return nil;
    }
    NSString *display = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
    if (name) *name = [display isKindOfClass:NSString.class] && display.length ? display : bundleID;
    return bundleID;
}

static NSDictionary *ReadIPAInfoPlist(NSURL *source) {
    struct archive *reader = archive_read_new();
    if (!reader) return nil;
    NSDictionary *info = nil;
    struct archive_entry *entry;
    if (archive_read_support_format_zip(reader) == 0 &&
        archive_read_open_filename(reader, source.fileSystemRepresentation, 32768) == 0) {
        while (archive_read_next_header(reader, &entry) == 0) {
            const char *raw = archive_entry_pathname(entry);
            NSString *path = raw ? @(raw) : nil;
            NSArray<NSString *> *parts = [path componentsSeparatedByString:@"/"];
            if (parts.count == 3 && [parts[0] isEqualToString:@"Payload"] &&
                [parts[1].pathExtension.lowercaseString isEqualToString:@"app"] &&
                [parts[2] isEqualToString:@"Info.plist"]) {
                NSMutableData *buf = [NSMutableData data];
                char chunk[16384];
                ssize_t got;
                while ((got = archive_read_data(reader, chunk, sizeof(chunk))) > 0 && buf.length < 1048576) {
                    [buf appendBytes:chunk length:(NSUInteger)got];
                }
                id pl = [NSPropertyListSerialization propertyListWithData:buf options:0 format:NULL error:NULL];
                if ([pl isKindOfClass:NSDictionary.class]) info = pl;
                break;
            }
        }
    }
    archive_read_free(reader);
    return info;
}

static NSString *TryInstallWithHelper(NSURL *source, NSString *expectedBundleID, NSString **displayName) {
    const char *candidates[] = {
        "/redwood/bin/hakios-appinst",
        "/usr/local/bin/hakios-appinst",
        "/private/var/local/hakios-appinst",
        NULL
    };
    const char *helper = NULL;
    for (int i = 0; candidates[i]; i++) {
        if (access(candidates[i], X_OK) == 0) { helper = candidates[i]; break; }
    }
    if (!helper) return nil;
    NSDictionary *info = ReadIPAInfoPlist(source);
    NSString *bid = info[@"CFBundleIdentifier"];
    if (![bid isKindOfClass:NSString.class] || !bid.length) return nil;
    if (expectedBundleID.length && ![bid isEqualToString:expectedBundleID]) return nil;

    char *argv[] = { (char *)helper, "install", (char *)source.fileSystemRepresentation, (char *)bid.UTF8String, NULL };
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    if (geteuid() != 0) {
        posix_spawnattr_set_persona_np(&attr, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
        posix_spawnattr_set_persona_uid_np(&attr, 0);
        posix_spawnattr_set_persona_gid_np(&attr, 0);
    }
    pid_t pid = 0;
    int sr = posix_spawn(&pid, helper, NULL, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    if (sr != 0) return nil;
    int status = 0;
    if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 0) return nil;

    id ws = AppWorkspace();
    SEL installed = sel_registerName("applicationIsInstalled:");
    if (![ws respondsToSelector:installed]) return nil;
    BOOL isInstalled = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, installed, bid);
    if (!isInstalled && NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26) {
        for (int attempt = 0; attempt < 180 && !isInstalled; attempt++) {
            usleep(500000);
            ws = AppWorkspace();
            isInstalled = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, installed, bid);
        }
    }
    if (!isInstalled) return nil;
    NSString *disp = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
    if (displayName) *displayName = [disp isKindOfClass:NSString.class] && disp.length ? disp : bid;
    return bid;
}

NSString *IPAInstall(NSURL *source, NSString *expectedBundleID, NSString **displayName, NSError **error) {
    if (!source.isFileURL || ![source.pathExtension.lowercaseString isEqualToString:@"ipa"]) {
        IPAError(error, @"Choose a file ending in .ipa.");
        return nil;
    }
    NSString *helperResult = TryInstallWithHelper(source, expectedBundleID, displayName);
    if (helperResult) return helperResult;

    NSFileManager *files = NSFileManager.defaultManager;
    NSString *identifier = NSUUID.UUID.UUIDString;
    NSURL *parent = [NSURL fileURLWithPath:@"/private/var/mobile/Library/ScionIPA" isDirectory:YES];
    NSURL *container = [parent URLByAppendingPathComponent:identifier isDirectory:YES];
    NSURL *bundle = [container URLByAppendingPathComponent:@"Application.app" isDirectory:YES];
    NSURL *data = [[NSURL fileURLWithPath:@"/private/var/mobile/Containers/Data/Application" isDirectory:YES]
                   URLByAppendingPathComponent:identifier isDirectory:YES];
    if (![files createDirectoryAtURL:bundle withIntermediateDirectories:YES
        attributes:@{NSFilePosixPermissions: @0755} error:error]) return nil;
    NSString *result = ExtractIPA(source, bundle, error)
        ? InstallBundle(bundle, container, data, expectedBundleID, displayName, error) : nil;
    if (!result) {
        [files removeItemAtURL:container error:nil];
        [files removeItemAtURL:data error:nil];
    }
    return result;
}

BOOL IPAOpenApp(NSString *bundleID) {
    id ws = AppWorkspace();
    SEL open = sel_registerName("openApplicationWithBundleID:");
    if ([ws respondsToSelector:open] && ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, open, bundleID)) {
        return YES;
    }
    dlopen("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices", RTLD_LAZY);
    Class Svc = objc_getClass("FBSOpenApplicationService");
    SEL epSel = sel_registerName("serviceWithDefaultShellEndpoint");
    SEL openSel = sel_registerName("openApplication:withOptions:completion:");
    if (Svc && [Svc respondsToSelector:epSel]) {
        id svc = ((id (*)(Class, SEL))objc_msgSend)(Svc, epSel);
        if (svc && [svc respondsToSelector:openSel]) {
            __block BOOL opened = NO;
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            ((void (*)(id, SEL, id, id, void (^)(id, NSError *)))objc_msgSend)(
                svc, openSel, bundleID, nil, ^(id proc, NSError *err) {
                    opened = (proc != nil && err == nil);
                    dispatch_semaphore_signal(sem);
                });
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
            if (opened) return YES;
        }
    }
    return NO;
}
