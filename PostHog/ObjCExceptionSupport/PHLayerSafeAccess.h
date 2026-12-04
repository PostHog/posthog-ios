#import <Foundation/Foundation.h>
#import <TargetConditionals.h>

#if TARGET_OS_IOS
#import <QuartzCore/QuartzCore.h>

NS_ASSUME_NONNULL_BEGIN

@interface PHLayerSafeAccess : NSObject

/// Whether `presentationLayer` returns without raising. Core Animation raises an Objective-C exception, which Swift
/// can't catch, when it interpolates an animation whose values it can't mix, such as an NSNumber and a boxed CGPoint.
/// Probe before reading instead of catching around `renderInContext:`: an exception there leaves a Core Animation lock held.
+ (BOOL)canReadPresentationOfLayer:(CALayer *)layer NS_SWIFT_NAME(canReadPresentation(of:));

@end

NS_ASSUME_NONNULL_END
#endif
