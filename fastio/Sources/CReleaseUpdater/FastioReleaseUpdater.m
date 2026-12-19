#import "FastioReleaseUpdater.h"
#import <Security/Security.h>
#define BUILDING_SPARKLE_SOURCES_EXTERNALLY 1
#import "upstream/SPUStandardUpdaterController.h"
#import "upstream/SPUUpdater.h"
#import "upstream/SPUUpdaterDelegate.h"

static SecRequirementRef publisherRequirement(NSString *teamID) {
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"] invertedSet];
    if (teamID.length != 10 || [teamID rangeOfCharacterFromSet:invalid].location != NSNotFound) return NULL;
    NSString *rule = [NSString stringWithFormat:
        @"anchor apple generic and identifier \"com.fastio.app\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"%@\"", teamID];
    SecRequirementRef requirement = NULL;
    if (SecRequirementCreateWithString((__bridge CFStringRef)rule, kSecCSDefaultFlags, &requirement) != errSecSuccess) return NULL;
    return requirement;
}

BOOL FastioHasPublisherSignature(NSString *teamID) {
    SecRequirementRef requirement = publisherRequirement(teamID);
    if (!requirement) return NO;
    SecCodeRef process = NULL;
    BOOL valid = SecCodeCopySelf(kSecCSDefaultFlags, &process) == errSecSuccess
        && SecCodeCheckValidity(process, kSecCSDefaultFlags, requirement) == errSecSuccess;
    if (process) CFRelease(process);
    CFRelease(requirement);
    return valid;
}

BOOL FastioVerifyPublisherBundle(NSString *teamID) {
    SecRequirementRef requirement = publisherRequirement(teamID);
    if (!requirement) return NO;
    SecStaticCodeRef bundle = NULL;
    NSURL *url = NSBundle.mainBundle.bundleURL;
    BOOL valid = SecStaticCodeCreateWithPath((__bridge CFURLRef)url, kSecCSDefaultFlags, &bundle) == errSecSuccess
        && SecStaticCodeCheckValidity(bundle, kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode, requirement) == errSecSuccess;
    if (bundle) CFRelease(bundle);
    CFRelease(requirement);
    return valid;
}

@interface FIUpdateDelegate : NSObject <SPUUpdaterDelegate>
@property (nonatomic, copy) NSSet<NSString *> *channels;
@end

@implementation FIUpdateDelegate
- (NSSet<NSString *> *)allowedChannelsForUpdater:(SPUUpdater *)updater { return self.channels; }
// The feed is fixed in the signed host. A preferences override must not redirect this check.
- (NSString *)feedURLStringForUpdater:(SPUUpdater *)updater {
    return [NSBundle.mainBundle objectForInfoDictionaryKey:@"SUFeedURL"];
}
@end

NSString *FastioCheckSignedUpdates(NSArray<NSString *> *allowedChannels) {
    if (![NSThread isMainThread]) return @"Updates must be checked from the app window.";
    static SPUStandardUpdaterController *controller;
    static FIUpdateDelegate *delegate;
    if (!controller) {
        // Ad-hoc builds do not contain Sparkle. A configured publisher bundle
        // embeds the full framework, with its installer and XPC services.
        NSURL *url = [NSBundle.mainBundle.privateFrameworksURL URLByAppendingPathComponent:@"Sparkle.framework" isDirectory:YES];
        NSBundle *framework = [NSBundle bundleWithURL:url];
        if (![framework.bundleIdentifier isEqual:@"org.sparkle-project.Sparkle"] ||
            ![[framework objectForInfoDictionaryKey:@"CFBundleShortVersionString"] isEqual:@"2.10.1"] ||
            ![framework loadAndReturnError:NULL]) return @"The signed updater framework could not be loaded.";
        Class type = [framework classNamed:@"SPUStandardUpdaterController"];
        if (!type) return @"The signed updater is incomplete.";
        delegate = [FIUpdateDelegate new];
        delegate.channels = [NSSet setWithArray:allowedChannels];
        controller = [(SPUStandardUpdaterController *)[type alloc] initWithStartingUpdater:NO updaterDelegate:delegate userDriverDelegate:nil];
        NSError *error = nil;
        if (!controller || ![controller.updater startUpdater:&error]) {
            controller = nil;
            delegate = nil;
            return @"Sparkle could not start. Check the publisher’s update configuration.";
        }
    }
    if (!controller.updater.canCheckForUpdates) return @"An update check is already in progress.";
    delegate.channels = [NSSet setWithArray:allowedChannels];
    [controller checkForUpdates:nil];
    return nil;
}
