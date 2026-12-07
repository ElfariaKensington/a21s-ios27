#import <UIKit/UIKit.h>

typedef void (^IPAChoice)(NSURL *url, NSString *name, NSString *bundleID);
typedef void (^IPADownloadResult)(NSURL *file, NSURL *responseURL, NSError *error);

// Read or move the temporary file inside the completion block.
void IPADownload(NSURL *url, int64_t maximumSize, IPADownloadResult completion);

@interface IPASourcesController : UITableViewController
@property (nonatomic, copy) IPAChoice choose;
@end

@interface IPALocalController : UITableViewController
@property (nonatomic, copy) IPAChoice choose;
@end
