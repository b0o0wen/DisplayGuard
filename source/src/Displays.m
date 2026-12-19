@import AppKit;
@import CoreGraphics;

#import "DDC.h"
#import "Displays.h"

@implementation Display

- (instancetype)initWithDisplayID:(CGDirectDisplayID)displayID {
    if ((self = [super init])) {
        _displayID = displayID;
        _builtIn = CGDisplayIsBuiltin(displayID) != 0;
        CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(displayID);
        if (uuid) {
            _identity = CFBridgingRelease(CFUUIDCreateString(NULL, uuid));
            CFRelease(uuid);
        } else {
            _identity = [NSString stringWithFormat:@"display-%u-%u-%u-%u", displayID,
                         CGDisplayVendorNumber(displayID), CGDisplayModelNumber(displayID), CGDisplaySerialNumber(displayID)];
        }
        _bounds = CGDisplayBounds(displayID);
        _visibleBounds = _bounds;

        // NSScreen reports the area free of menu bar and Dock, with a bottom-left origin.
        void (^visibleArea)(void) = ^{
            NSRect main = NSScreen.screens.firstObject.frame;
            for (NSScreen *screen in NSScreen.screens) {
                NSNumber *number = [screen.deviceDescription objectForKey:@"NSScreenNumber"];
                if (number.unsignedIntValue != displayID) continue;
                NSRect visible = screen.visibleFrame;
                self->_visibleBounds = CGRectMake(visible.origin.x, main.size.height - NSMaxY(visible), visible.size.width, visible.size.height);
                break;
            }
        };
        if (NSApp && !NSThread.isMainThread) dispatch_sync(dispatch_get_main_queue(), visibleArea);
        else visibleArea();
    }
    return self;
}

static NSArray<Display *> *DisplaysFromList(CGDisplayErr (*list)(uint32_t, CGDirectDisplayID *, CGDisplayCount *)) {
    CGDirectDisplayID identifiers[16] = {0};
    CGDisplayCount count = 0;
    list(16, identifiers, &count);
    NSMutableArray<Display *> *displays = [NSMutableArray array];
    for (CGDisplayCount i = 0; i < count; i++) [displays addObject:[[Display alloc] initWithDisplayID:identifiers[i]]];
    return displays;
}

+ (NSArray<Display *> *)activeDisplays {
    return DisplaysFromList(CGGetActiveDisplayList);
}

+ (NSArray<Display *> *)onlineDisplays {
    return DisplaysFromList(CGGetOnlineDisplayList);
}

- (BOOL)matchesSink:(DDCSink *)sink amongExternals:(NSArray<Display *> *)externals {
    if (!sink.edidReadable) return externals.count == 1 && externals.firstObject == self;
    return CGDisplayVendorNumber(_displayID) == sink.vendorID && CGDisplayModelNumber(_displayID) == sink.productID &&
           (uint32_t)CGDisplaySerialNumber(_displayID) == sink.serialNumber;
}

- (NSString *)modeKey {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(_displayID);
    if (!mode) return nil;
    double refresh = CGDisplayModeGetRefreshRate(mode);
    NSString *key = nil;
    if (isfinite(refresh) && refresh > 0) {
        key = [NSString stringWithFormat:@"%zux%zu/%zux%zu@%.2f",
               CGDisplayModeGetWidth(mode), CGDisplayModeGetHeight(mode),
               CGDisplayModeGetPixelWidth(mode), CGDisplayModeGetPixelHeight(mode), refresh];
    }
    CGDisplayModeRelease(mode);
    return key;
}

- (BOOL)containsPoint:(CGPoint)point {
    return CGRectContainsPoint(_bounds, point);
}

- (BOOL)hostsFrame:(CGRect)frame {
    if (CGRectContainsPoint(_bounds, CGPointMake(CGRectGetMinX(frame), CGRectGetMinY(frame)))) return YES;
    CGRect intersection = CGRectIntersection(_bounds, frame);
    CGFloat area = CGRectGetWidth(frame) * CGRectGetHeight(frame);
    return area > 0 && CGRectGetWidth(intersection) * CGRectGetHeight(intersection) >= area * 0.5;
}

- (CGRect)clampedFrame:(CGRect)frame {
    return DisplayClampFrame(frame, _visibleBounds);
}

- (NSString *)description {
    return [NSString stringWithFormat:@"display %u%@ frame=%@", _displayID, _builtIn ? @" (built-in)" : @"",
                                      NSStringFromRect(NSRectFromCGRect(_bounds))];
}

@end

CGRect DisplayClampFrame(CGRect frame, CGRect visible) {
    CGFloat width = MIN(CGRectGetWidth(frame), CGRectGetWidth(visible));
    CGFloat height = MIN(CGRectGetHeight(frame), CGRectGetHeight(visible));
    CGFloat x = MAX(CGRectGetMinX(visible), MIN(CGRectGetMinX(frame), CGRectGetMaxX(visible) - width));
    CGFloat y = MAX(CGRectGetMinY(visible), MIN(CGRectGetMinY(frame), CGRectGetMaxY(visible) - height));
    return CGRectMake(x, y, width, height);
}

// The relative position is the share of the window's travel that lies above/left of it, so a window in a
// corner of the source lands in the same corner of the target whatever the two sizes are.
static CGFloat RelativePosition(CGFloat windowMin, CGFloat sourceMin, CGFloat sourceSize, CGFloat windowSize) {
    CGFloat travel = sourceSize - windowSize;
    if (travel <= 0) return 0;
    return MAX(0, MIN(1, (windowMin - sourceMin) / travel));
}

CGRect DisplayRemapFrame(CGRect window, CGRect source, CGRect targetVisible) {
    CGFloat sourceWidth = CGRectGetWidth(source), sourceHeight = CGRectGetHeight(source);
    CGFloat targetWidth = CGRectGetWidth(targetVisible), targetHeight = CGRectGetHeight(targetVisible);
    if (sourceWidth <= 0 || sourceHeight <= 0 || targetWidth <= 0 || targetHeight <= 0) return window;

    CGFloat width = CGRectGetWidth(window), height = CGRectGetHeight(window);
    BOOL fillsSource = width >= sourceWidth * 0.85 && height >= sourceHeight * 0.85;
    if (fillsSource) return targetVisible;

    CGFloat relativeX = RelativePosition(CGRectGetMinX(window), CGRectGetMinX(source), sourceWidth, width);
    CGFloat relativeY = RelativePosition(CGRectGetMinY(window), CGRectGetMinY(source), sourceHeight, height);
    width = MIN(width, targetWidth);
    height = MIN(height, targetHeight);
    CGFloat x = CGRectGetMinX(targetVisible) + relativeX * (targetWidth - width);
    CGFloat y = CGRectGetMinY(targetVisible) + relativeY * (targetHeight - height);
    return CGRectMake(x, y, width, height);
}
