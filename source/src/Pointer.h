// Coordinates here, including the cursor, are Quartz global points. No pixel scaling.
@import CoreGraphics;
@import Foundation;

@class Display;

typedef struct {
    CGDirectDisplayID externalID, builtInID;
    CGRect external, builtIn;
} PointerScreens;

BOOL SessionUnavailable(void);
BOOL PointerScreensValid(PointerScreens screens);
BOOL PointerDestination(PointerScreens screens, CGPoint p, BOOL first, CGPoint *target);
PointerScreens PointerPair(Display *external, Display *builtIn);

// The watcher is the only writer. The guard has an independent serial queue so a slow
// window resize or a DDC timeout cannot leave the pointer on an invisible monitor.
@interface PointerGuard : NSObject
@property (nonatomic, readonly) BOOL active;
@property (nonatomic, readonly) NSString *status;
- (void)start:(PointerScreens)screens;
- (void)stop;
- (NSString *)recall:(PointerScreens)screens;
@end
