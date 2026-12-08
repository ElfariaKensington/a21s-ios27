#import <Foundation/Foundation.h>

NSString *IPAInstall(NSURL *source, NSString *expectedBundleID, NSString **displayName, NSError **error);
BOOL IPAOpenApp(NSString *bundleID);
