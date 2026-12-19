#pragma once
#import <Foundation/Foundation.h>

/// Checks the running application's signing identity, not a path obtained from a feed.
BOOL FastioHasPublisherSignature(NSString * _Nonnull teamID);

/// Checks the complete on-disk application and nested code before loading Sparkle.
/// Can perform filesystem I/O; call off the main thread.
BOOL FastioVerifyPublisherBundle(NSString * _Nonnull teamID);

/// Uses Sparkle's standard update, installation and relaunch UI. Returns nil on success.
NSString * _Nullable FastioCheckSignedUpdates(NSArray<NSString *> * _Nonnull allowedChannels);
