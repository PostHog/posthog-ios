#import "PHLayerSafeAccess.h"

#if TARGET_OS_IOS
@implementation PHLayerSafeAccess

+ (BOOL)canReadPresentationOfLayer:(CALayer *)layer {
    @try {
        [layer presentationLayer];
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

@end
#endif
