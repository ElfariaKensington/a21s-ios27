// SPDX-License-Identifier: MIT-0
#import <UIKit/UIKit.h>
#import "IPAInstall.h"
#import "Sources.h"

@interface InstallerController : UIViewController
@property (nonatomic, strong) UILabel *status;
@property (nonatomic, strong) UIButton *choose;
@property (nonatomic, strong) UIButton *sources;
@property (nonatomic, strong) UIActivityIndicatorView *activity;
@property (nonatomic) BOOL installing;
- (void)confirmInstall:(NSURL *)url name:(NSString *)name bundleID:(NSString *)bundleID;
@end

@implementation InstallerController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.navigationItem.title = @"IPA Installer";
    self.navigationController.navigationBar.prefersLargeTitles = YES;

    UIView *card = [UIView new];
    card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    card.layer.cornerRadius = 22;

    UIImage *image = [UIImage systemImageNamed:@"shippingbox.fill"
                             withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:48
                                                                                weight:UIImageSymbolWeightSemibold]];
    UIImageView *symbol = [[UIImageView alloc] initWithImage:image];
    symbol.tintColor = UIColor.systemIndigoColor;
    symbol.contentMode = UIViewContentModeScaleAspectFit;
    symbol.accessibilityElementsHidden = YES;

    UILabel *title = [UILabel new];
    title.text = @"Install an iOS app";
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
    title.adjustsFontForContentSizeCategory = YES;
    title.textAlignment = NSTextAlignmentCenter;
    title.numberOfLines = 0;
    title.accessibilityTraits = UIAccessibilityTraitHeader;

    UILabel *instructions = [UILabel new];
    instructions.text = @"Choose an IPA from Downloads or add a source you trust.";
    instructions.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    instructions.adjustsFontForContentSizeCategory = YES;
    instructions.textAlignment = NSTextAlignmentCenter;
    instructions.textColor = UIColor.secondaryLabelColor;
    instructions.numberOfLines = 0;

    UIButtonConfiguration *config = [UIButtonConfiguration filledButtonConfiguration];
    config.title = @"Choose IPA";
    config.image = [UIImage systemImageNamed:@"folder"];
    config.imagePadding = 9;
    config.baseBackgroundColor = UIColor.systemIndigoColor;
    config.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    config.contentInsets = NSDirectionalEdgeInsetsMake(14, 16, 14, 16);
    self.choose = [UIButton buttonWithConfiguration:config primaryAction:nil];
    [self.choose addTarget:self action:@selector(chooseIPA) forControlEvents:UIControlEventTouchUpInside];

    UIButtonConfiguration *sourceConfig = [UIButtonConfiguration tintedButtonConfiguration];
    sourceConfig.title = @"Sources";
    sourceConfig.image = [UIImage systemImageNamed:@"link"];
    sourceConfig.imagePadding = 9;
    sourceConfig.baseForegroundColor = UIColor.systemIndigoColor;
    sourceConfig.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    sourceConfig.contentInsets = config.contentInsets;
    self.sources = [UIButton buttonWithConfiguration:sourceConfig primaryAction:nil];
    [self.sources addTarget:self action:@selector(openSources) forControlEvents:UIControlEventTouchUpInside];

    self.activity = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.activity.hidesWhenStopped = YES;
    self.activity.hidden = YES;
    self.status = [UILabel new];
    self.status.numberOfLines = 0;
    self.status.textAlignment = NSTextAlignmentCenter;
    self.status.textColor = UIColor.secondaryLabelColor;
    self.status.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.status.adjustsFontForContentSizeCategory = YES;
    self.status.hidden = YES;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:
        @[symbol, title, instructions, self.choose, self.sources, self.activity, self.status]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [stack setCustomSpacing:24 afterView:instructions];
    [card addSubview:stack];

    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    [scroll addSubview:card];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    UILayoutGuide *frame = scroll.frameLayoutGuide;
    UILayoutGuide *content = scroll.contentLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [card.topAnchor constraintEqualToAnchor:content.topAnchor constant:20],
        [card.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20],
        [card.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [card.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
        [card.widthAnchor constraintEqualToAnchor:frame.widthAnchor constant:-40],
        [stack.topAnchor constraintEqualToAnchor:card.topAnchor constant:26],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-22],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
    ]];
}

- (void)chooseIPA {
    IPALocalController *downloads = [[IPALocalController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    __weak typeof(self) weakSelf = self;
    downloads.choose = ^(NSURL *url, NSString *name, NSString *bundleID) {
        [weakSelf confirmInstall:url name:name bundleID:bundleID];
    };
    [self.navigationController pushViewController:downloads animated:YES];
}

- (void)openSources {
    IPASourcesController *sources = [[IPASourcesController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    __weak typeof(self) weakSelf = self;
    sources.choose = ^(NSURL *url, NSString *name, NSString *bundleID) {
        [weakSelf confirmInstall:url name:name bundleID:bundleID];
    };
    [self.navigationController pushViewController:sources animated:YES];
}

- (void)confirmInstall:(NSURL *)url name:(NSString *)name bundleID:(NSString *)bundleID {
    if (self.installing) return;
    NSString *message = url.isFileURL ? name : [NSString stringWithFormat:@"%@\nFrom %@", name, url.host];
    UIAlertController *confirmation = [UIAlertController alertControllerWithTitle:
        (url.isFileURL ? @"Install this app?" : @"Download and install?") message:message preferredStyle:UIAlertControllerStyleAlert];
    [confirmation addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [confirmation addAction:[UIAlertAction actionWithTitle:@"Install" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        [self.navigationController popToRootViewControllerAnimated:NO];
        [self beginInstallation:url expectedBundleID:bundleID];
    }]];
    [self.navigationController.topViewController presentViewController:confirmation animated:YES completion:nil];
}

- (void)beginInstallation:(NSURL *)url expectedBundleID:(NSString *)expectedBundleID {
    self.installing = YES;
    self.choose.enabled = NO;
    self.sources.enabled = NO;
    self.status.text = url.isFileURL ? @"Installing…" : @"Downloading…";
    self.status.hidden = NO;
    [self.activity startAnimating];
    if (url.isFileURL) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [self installFile:url expectedBundleID:expectedBundleID removeAfterUse:NO];
        });
        return;
    }
    IPADownload(url, INT64_C(2) * 1024 * 1024 * 1024, ^(NSURL *file, __unused NSURL *responseURL, NSError *error) {
        NSURL *stage = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
            URLByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"ipa"]];
        NSError *stageError = error;
        if (!file || ![NSFileManager.defaultManager moveItemAtURL:file toURL:stage error:&stageError]) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self finishInstallation:nil name:nil error:stageError]; });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ self.status.text = @"Installing…"; });
        [self installFile:stage expectedBundleID:expectedBundleID removeAfterUse:YES];
    });
}

- (void)installFile:(NSURL *)url expectedBundleID:(NSString *)expectedBundleID removeAfterUse:(BOOL)remove {
    NSString *name = nil;
    NSError *error = nil;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSString *bundleID = IPAInstall(url, expectedBundleID, &name, &error);
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (remove) [NSFileManager.defaultManager removeItemAtURL:url error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{ [self finishInstallation:bundleID name:name error:error]; });
}

- (void)finishInstallation:(NSString *)bundleID name:(NSString *)name error:(NSError *)error {
    [self.activity stopAnimating];
    self.installing = NO;
    self.choose.enabled = YES;
    self.sources.enabled = YES;
    if (!bundleID) {
        self.status.text = error.localizedDescription ?: @"Installation failed.";
        return;
    }
    self.status.text = [NSString stringWithFormat:@"%@ installed.", name];
    UIAlertController *done = [UIAlertController alertControllerWithTitle:@"App installed"
        message:name preferredStyle:UIAlertControllerStyleAlert];
    [done addAction:[UIAlertAction actionWithTitle:@"Done" style:UIAlertActionStyleCancel handler:nil]];
    [done addAction:[UIAlertAction actionWithTitle:@"Open" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        if (!IPAOpenApp(bundleID)) self.status.text = @"Installed. Open the app from the Home Screen.";
    }]];
    [self presentViewController:done animated:YES completion:nil];
}
@end

@interface InstallerSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) InstallerController *installer;
@end

@implementation InstallerSceneDelegate
- (void)handleURLContexts:(NSSet<UIOpenURLContext *> *)contexts {
    for (UIOpenURLContext *ctx in contexts) {
        NSURL *url = ctx.URL;
        if (!url.isFileURL || ![url.pathExtension.lowercaseString isEqualToString:@"ipa"]) continue;
        InstallerController *target = self.installer;
        dispatch_async(dispatch_get_main_queue(), ^{
            [target confirmInstall:url name:url.lastPathComponent bundleID:nil];
        });
        break;
    }
}

- (void)scene:(UIScene *)scene willConnectToSession:(__unused UISceneSession *)session
      options:(UISceneConnectionOptions *)connectionOptions {
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    self.installer = [InstallerController new];
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:self.installer];
    [self.window makeKeyAndVisible];
    if (connectionOptions.URLContexts.count) {
        [self handleURLContexts:connectionOptions.URLContexts];
    }
}

- (void)scene:(__unused UIScene *)scene openURLContexts:(NSSet<UIOpenURLContext *> *)URLContexts {
    [self handleURLContexts:URLContexts];
}
@end

@interface InstallerDelegate : UIResponder <UIApplicationDelegate>
@end

@implementation InstallerDelegate
- (BOOL)application:(__unused UIApplication *)app didFinishLaunchingWithOptions:(__unused NSDictionary *)options {
    return YES;
}

- (UISceneConfiguration *)application:(__unused UIApplication *)application
    configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession
    options:(__unused UISceneConnectionOptions *)options {
    UISceneConfiguration *config = [[UISceneConfiguration alloc] initWithName:@"Default Configuration"
                                                                  sessionRole:connectingSceneSession.role];
    config.delegateClass = InstallerSceneDelegate.class;
    return config;
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(InstallerDelegate.class)); }
}
