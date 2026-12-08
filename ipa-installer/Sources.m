// SPDX-License-Identifier: MIT-0
#import "Sources.h"

static NSString *const SourcesKey = @"IPASourceURLs";

static NSError *SourceError(NSString *message) {
    return [NSError errorWithDomain:@"org.scionproject.ipa-installer.sources" code:1
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static BOOL AllowedURL(NSURL *url) {
    if (!url.host.length || url.user || url.password) return NO;
    if ([url.scheme.lowercaseString isEqualToString:@"https"]) return YES;
    return [url.scheme.lowercaseString isEqualToString:@"http"] &&
           [@[@"localhost", @"127.0.0.1", @"::1", @"[::1]"] containsObject:url.host.lowercaseString];
}

@interface IPADownloadTask : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic) int64_t maximumSize;
@property (nonatomic, copy) IPADownloadResult completion;
@property (nonatomic, strong) NSError *limitError;
@end

@implementation IPADownloadTask
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURLRequest *))handler {
    BOOL downgrade = [response.URL.scheme.lowercaseString isEqualToString:@"https"] &&
                    ![request.URL.scheme.lowercaseString isEqualToString:@"https"];
    handler(!downgrade && AllowedURL(request.URL) ? request : nil);
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
    didWriteData:(int64_t)bytes totalBytesWritten:(int64_t)total totalBytesExpectedToWrite:(int64_t)expected {
    if (total > self.maximumSize || expected > self.maximumSize) {
        self.limitError = SourceError(@"The download is too large.");
        [task cancel];
    }
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
    didFinishDownloadingToURL:(NSURL *)location {
    NSHTTPURLResponse *response = (NSHTTPURLResponse *)task.response;
    NSNumber *size = nil;
    [location getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    NSError *error = nil;
    if (![response isKindOfClass:NSHTTPURLResponse.class] || !AllowedURL(response.URL) ||
        response.statusCode < 200 || response.statusCode >= 300) {
        error = SourceError([NSString stringWithFormat:@"The server returned HTTP %ld.", (long)response.statusCode]);
    } else if (!size || size.longLongValue > self.maximumSize) {
        error = SourceError(@"The download is too large or could not be read.");
    }
    self.completion(error ? nil : location, response.URL, error);
    self.completion = nil;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (self.completion) self.completion(nil, nil, self.limitError ?: error ?: SourceError(@"The download did not finish."));
    self.completion = nil;
    [session finishTasksAndInvalidate];
}
@end

void IPADownload(NSURL *url, int64_t maximumSize, IPADownloadResult completion) {
    if (!AllowedURL(url)) {
        completion(nil, nil, SourceError(@"Use an HTTPS URL."));
        return;
    }
    IPADownloadTask *delegate = [IPADownloadTask new];
    delegate.maximumSize = maximumSize;
    delegate.completion = completion;
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 30;
    config.timeoutIntervalForResource = 900;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config delegate:delegate delegateQueue:nil];
    [[session downloadTaskWithURL:url] resume];
}

static NSString *StringValue(id value) {
    return [value isKindOfClass:NSString.class] ? value : nil;
}

static NSArray *ArrayValue(id value) {
    return [value isKindOfClass:NSArray.class] ? value : @[];
}

static NSDictionary *DictValue(id value) {
    return [value isKindOfClass:NSDictionary.class] ? value : @{};
}

static NSString *SystemVersion(void) {
    NSOperatingSystemVersion version = NSProcessInfo.processInfo.operatingSystemVersion;
    return [NSString stringWithFormat:@"%ld.%ld.%ld", (long)version.majorVersion, (long)version.minorVersion, (long)version.patchVersion];
}

static NSString *WithPatchVersion(NSString *version) {
    NSArray *components = [version componentsSeparatedByString:@"."];
    return components.count == 2 ? [version stringByAppendingString:@".0"] : version;
}

static NSArray<NSDictionary *> *CatalogApps(NSDictionary *catalog, NSURL *base) {
    NSMutableArray *result = [NSMutableArray new];
    NSString *current = SystemVersion();
    for (id raw in ArrayValue(catalog[@"apps"])) {
        NSDictionary *app = DictValue(raw);
        NSString *name = StringValue(app[@"name"]);
        NSString *bundleID = StringValue(app[@"bundleIdentifier"]);
        if (!name.length || !bundleID.length) continue;
        NSArray *versions = ArrayValue(app[@"versions"]);
        for (id item in versions.count ? versions : @[app]) {
            NSDictionary *version = DictValue(item);
            NSString *minimum = WithPatchVersion(StringValue(version[@"minOSVersion"]) ?: StringValue(app[@"minOSVersion"]));
            NSString *maximum = WithPatchVersion(StringValue(version[@"maxOSVersion"]) ?: StringValue(app[@"maxOSVersion"]));
            if ((minimum.length && [minimum compare:current options:NSNumericSearch] == NSOrderedDescending) ||
                (maximum.length && [maximum compare:current options:NSNumericSearch] == NSOrderedAscending)) continue;
            NSString *address = StringValue(version[@"downloadURL"]);
            NSURL *url = address.length ? [NSURL URLWithString:address relativeToURL:base].absoluteURL : nil;
            if (!AllowedURL(url)) continue;
            [result addObject:@{@"url": url, @"name": name, @"bundleID": bundleID,
                                @"version": StringValue(version[@"version"]) ?: @""}];
            break;
        }
    }
    return result;
}

@interface IPACatalogController : UITableViewController
@property (nonatomic, strong) NSURL *source;
@property (nonatomic, copy) IPAChoice choose;
@property (nonatomic, copy) NSArray<NSDictionary *> *apps;
@end

@implementation IPACatalogController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.source.host;
    UIActivityIndicatorView *loading = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:loading];
    [loading startAnimating];
    IPADownload(self.source, 2 * 1024 * 1024, ^(NSURL *file, NSURL *finalURL, NSError *error) {
        NSError *parseError = error;
        NSData *data = file ? [NSData dataWithContentsOfURL:file options:0 error:&parseError] : nil;
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&parseError] : nil;
        NSDictionary *catalog = DictValue(json);
        BOOL valid = [catalog[@"apps"] isKindOfClass:NSArray.class];
        NSArray *apps = valid ? CatalogApps(catalog, finalURL) : @[];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.navigationItem.rightBarButtonItem = nil;
            self.title = StringValue(catalog[@"name"]) ?: self.source.host;
            self.apps = apps;
            if (!apps.count) {
                UILabel *message = [UILabel new];
                message.text = parseError.localizedDescription ?: (valid ? @"No compatible apps in this source." :
                    @"This URL must return an AltStore-style JSON catalog.");
                message.textColor = UIColor.secondaryLabelColor;
                message.textAlignment = NSTextAlignmentCenter;
                message.numberOfLines = 0;
                self.tableView.backgroundView = message;
            }
            [self.tableView reloadData];
        });
    });
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return self.apps.count; }

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)index {
    NSDictionary *item = self.apps[index.row];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = item[@"name"];
    cell.detailTextLabel.text = item[@"version"];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)index {
    [table deselectRowAtIndexPath:index animated:YES];
    NSDictionary *item = self.apps[index.row];
    if (self.choose) self.choose(item[@"url"], item[@"name"], item[@"bundleID"]);
}
@end

@interface IPASourcesController ()
@property (nonatomic, strong) NSMutableArray<NSString *> *addresses;
@end

@implementation IPASourcesController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Sources";
    self.addresses = [ArrayValue([NSUserDefaults.standardUserDefaults objectForKey:SourcesKey]) mutableCopy];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                                                         target:self action:@selector(addSource)];
}

- (void)addSource {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Add source"
        message:@"Enter a catalog URL or a direct IPA link." preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"https://example.com/apps.json";
        field.keyboardType = UIKeyboardTypeURL;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Add" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        NSString *input = [weakAlert.textFields.firstObject.text stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSURLComponents *parts = input.length ? [NSURLComponents componentsWithString:input] : nil;
        parts.fragment = nil;
        NSURL *url = parts.URL;
        if (!AllowedURL(url)) {
            UIAlertController *error = [UIAlertController alertControllerWithTitle:@"Invalid URL"
                message:@"Enter an HTTPS catalog or IPA URL." preferredStyle:UIAlertControllerStyleAlert];
            [error addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
            [self presentViewController:error animated:YES completion:nil];
            return;
        }
        if (![self.addresses containsObject:url.absoluteString]) {
            [self.addresses addObject:url.absoluteString];
            [self saveSources];
            [self.tableView reloadData];
        }
        [self openSource:url];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)saveSources {
    [NSUserDefaults.standardUserDefaults setObject:self.addresses forKey:SourcesKey];
}

- (void)openSource:(NSURL *)url {
    if ([url.pathExtension.lowercaseString isEqualToString:@"ipa"]) {
        if (self.choose) self.choose(url, url.lastPathComponent, nil);
        return;
    }
    IPACatalogController *catalog = [[IPACatalogController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    catalog.source = url;
    catalog.choose = self.choose;
    [self.navigationController pushViewController:catalog animated:YES];
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return self.addresses.count; }

- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    return self.addresses.count ? nil : @"Tap + to add an IPA source.";
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)index {
    NSURL *url = [NSURL URLWithString:self.addresses[index.row]];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = url.host;
    cell.detailTextLabel.text = url.path.length ? url.path : @"/";
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)index {
    [table deselectRowAtIndexPath:index animated:YES];
    [self openSource:[NSURL URLWithString:self.addresses[index.row]]];
}

- (void)tableView:(UITableView *)table commitEditingStyle:(UITableViewCellEditingStyle)style
    forRowAtIndexPath:(NSIndexPath *)index {
    if (style != UITableViewCellEditingStyleDelete) return;
    [self.addresses removeObjectAtIndex:index.row];
    [self saveSources];
    [table reloadData];
}
@end

@interface IPALocalController ()
@property (nonatomic, copy) NSArray<NSURL *> *files;
@end

@implementation IPALocalController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Downloads";
    NSURL *downloads = [NSURL fileURLWithPath:@"/private/var/mobile/Media/Downloads" isDirectory:YES];
    NSArray<NSURL *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtURL:downloads
        includingPropertiesForKeys:@[NSURLIsRegularFileKey] options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    NSMutableArray *packages = [NSMutableArray new];
    for (NSURL *url in entries) {
        NSNumber *file = nil;
        [url getResourceValue:&file forKey:NSURLIsRegularFileKey error:nil];
        if (file.boolValue && [url.pathExtension.lowercaseString isEqualToString:@"ipa"]) [packages addObject:url];
    }
    self.files = [packages sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [a.lastPathComponent localizedStandardCompare:b.lastPathComponent];
    }];
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return self.files.count; }

- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    return self.files.count ? nil : @"Save an IPA to Downloads, then reopen this list.";
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)index {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.textLabel.text = self.files[index.row].lastPathComponent;
    cell.imageView.image = [UIImage systemImageNamed:@"shippingbox"];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)index {
    [table deselectRowAtIndexPath:index animated:YES];
    NSURL *url = self.files[index.row];
    if (self.choose) self.choose(url, url.lastPathComponent, nil);
}
@end
