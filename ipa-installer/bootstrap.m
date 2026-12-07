// SPDX-License-Identifier: MIT-0
#import "IPAInstall.h"
#include <unistd.h>

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) {
            fprintf(stderr, "Usage: ipa-bootstrap PACKAGE.ipa\n");
            return 2;
        }
        if (geteuid() == 0 && (setgid(501) != 0 || setuid(501) != 0)) {
            perror("Switch to the mobile user");
            return 1;
        }
        NSError *error = nil;
        NSString *bundleID = IPAInstall([NSURL fileURLWithPath:@(argv[1])], nil, NULL, &error);
        if (!bundleID) {
            fprintf(stderr, "%s\n", error.localizedDescription.UTF8String ?: "Installation failed");
            return 1;
        }
        printf("Installed %s\n", bundleID.UTF8String);
        return 0;
    }
}
