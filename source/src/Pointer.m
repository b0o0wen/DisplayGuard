#import "Pointer.h"
#import "Displays.h"
#import "Log.h"

BOOL SessionUnavailable(void) {
    NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    return !session || [session[@"CGSSessionScreenIsLocked"] boolValue] ||
           (session[@"kCGSSessionOnConsoleKey"] && ![session[@"kCGSSessionOnConsoleKey"] boolValue]);
}

PointerScreens PointerPair(Display *external, Display *builtIn) {
    if (!external || !builtIn || external.builtIn || !builtIn.builtIn) return (PointerScreens){0};
    return (PointerScreens){external.displayID, builtIn.displayID, external.bounds, builtIn.bounds};
}

static BOOL UsableRect(CGRect r) {
    return !CGRectIsInfinite(r) && isfinite(CGRectGetMinX(r)) && isfinite(CGRectGetMinY(r)) &&
           isfinite(CGRectGetMaxX(r)) && isfinite(CGRectGetMaxY(r)) && r.size.width >= 2 && r.size.height >= 2;
}

BOOL PointerScreensValid(PointerScreens s) {
    return s.externalID && s.builtInID && s.externalID != s.builtInID && UsableRect(s.external) && UsableRect(s.builtIn)
        && !CGRectIntersectsRect(s.external, s.builtIn);
}

static BOOL SameScreens(PointerScreens a, PointerScreens b) {
    return a.externalID == b.externalID && a.builtInID == b.builtInID &&
           CGRectEqualToRect(a.external, b.external) && CGRectEqualToRect(a.builtIn, b.builtIn);
}

// Right and bottom are exclusive. The centre of an outside screen on the left or
// above the primary can have either coordinate negative.
static CGFloat MapCoordinate(CGFloat v, CGFloat from, CGFloat span, CGFloat to, CGFloat length, BOOL first) {
    if (first) v = to + (v - from) * length / span;
    CGFloat margin = first ? MIN(32, floor(length / 4)) : 0;
    return MAX(to + margin, MIN(round(v), to + length - 1 - margin));
}

BOOL PointerDestination(PointerScreens s, CGPoint p, BOOL first, CGPoint *target) {
    if (!target || !PointerScreensValid(s) || !isfinite(p.x) || !isfinite(p.y) ||
        CGRectContainsPoint(s.builtIn, p) || !CGRectContainsPoint(s.external, p)) return NO;
    CGRect a = s.external, b = s.builtIn;
    *target = CGPointMake(MapCoordinate(p.x, a.origin.x, a.size.width, b.origin.x, b.size.width, first),
                          MapCoordinate(p.y, a.origin.y, a.size.height, b.origin.y, b.size.height, first));
    return YES;
}

// Check again immediately before a warp. A changed desktop invalidates the whole
// operation, even if AX has kept the watcher's thread busy for several seconds.
static BOOL StillUsable(PointerScreens s) {
    CGDirectDisplayID ids[3];
    uint32_t count = 0;
    if (CGGetActiveDisplayList(3, ids, &count) != kCGErrorSuccess || count != 2 ||
        !((ids[0] == s.builtInID && ids[1] == s.externalID) || (ids[1] == s.builtInID && ids[0] == s.externalID))) return NO;
    return CGDisplayIsBuiltin(s.builtInID) && !CGDisplayIsBuiltin(s.externalID) &&
           !CGDisplayIsInMirrorSet(s.externalID) && !CGDisplayIsInMirrorSet(s.builtInID) &&
           !CGDisplayIsAsleep(s.externalID) && !CGDisplayIsAsleep(s.builtInID) &&
           CGRectEqualToRect(CGDisplayBounds(s.externalID), s.external) &&
           CGRectEqualToRect(CGDisplayBounds(s.builtInID), s.builtIn) && !SessionUnavailable();
}

static BOOL ReadPoint(CGPoint *p) {
    CGEventRef sample = CGEventCreate(NULL);
    if (!sample) return NO;
    *p = CGEventGetLocation(sample);
    CFRelease(sample);
    return YES;
}

static BOOL ButtonDown(void) {
    return CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft) ||
           CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonRight) ||
           CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonCenter);
}

@implementation PointerGuard {
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    PointerScreens _pair;
    BOOL _initial;
    BOOL _failed;
    NSUInteger _generation;
}

- (instancetype)init {
    if ((self = [super init])) _queue = dispatch_queue_create("local.displayguard.pointer", DISPATCH_QUEUE_SERIAL);
    return self;
}

- (BOOL)active {
    __block BOOL active;
    dispatch_sync(_queue, ^{ active = self->_timer != nil; });
    return active;
}

- (NSString *)status {
    __block NSString *value;
    dispatch_sync(_queue, ^{
        value = self->_failed ? @"移动失败，检查权限或屏幕布局" :
                (!self->_timer ? @"自由移动" : self->_initial ? @"等待拖动结束" : @"留在内置屏");
    });
    return value;
}

// Keep the system boundary small so the same timer and state machine can be
// exercised with a simulated pointer without affecting a real desktop.
- (BOOL)readPosition:(CGPoint *)point { return ReadPoint(point); }
- (BOOL)dragging { return ButtonDown(); }
- (BOOL)canWarp:(PointerScreens)s { return StillUsable(s); }
- (CGError)warp:(CGPoint)point { return CGWarpMouseCursorPosition(point); }

- (NSString *)correct:(PointerScreens)s first:(BOOL *)first {
    CGPoint p, target;
    if (![self readPosition:&p]) return @"无法读取鼠标位置";
    if (!PointerDestination(s, p, *first, &target)) {
        *first = NO;
        return @"鼠标不在目标外屏，无需移动";
    }
    // Never teleport an existing drag to the middle of a different screen.
    if (*first && [self dragging]) return @"正在拖动，松开后再收回鼠标";
    if (![self canWarp:s]) return @"屏幕布局或会话已变化，已跳过鼠标移动";
    // The user may already have returned to the laptop during the checks.
    if (![self readPosition:&p] || !PointerDestination(s, p, *first, &target)) {
        *first = NO;
        return @"鼠标已离开外屏";
    }
    CGError error = [self warp:target];
    if (error != kCGErrorSuccess) {
        if (!_failed) LogLine(@"系统拒绝移动鼠标（错误码 %d）", (int)error);
        _failed = YES;
        return @"系统拒绝移动鼠标";
    }
    _failed = NO;
    *first = NO;
    return @"已将鼠标带回内置屏";
}

- (NSString *)recall:(PointerScreens)s {
    if (!PointerScreensValid(s)) return @"需要一块内置屏和一块独立的外屏";
    __block NSString *reply;
    dispatch_sync(_queue, ^{
        BOOL first = YES;
        reply = [self correct:s first:&first];
    });
    return reply;
}

- (void)cancelOnQueue {
    _generation++;
    if (_timer) dispatch_source_cancel(_timer);
    _timer = nil;
    _failed = NO;
}

- (void)start:(PointerScreens)s {
    if (!PointerScreensValid(s)) { [self stop]; return; }
    dispatch_sync(_queue, ^{
        if (self->_timer && SameScreens(s, self->_pair)) return;
        [self cancelOnQueue];
        self->_pair = s;
        self->_initial = YES;
        [self correct:s first:&self->_initial];
        // Only sample while the external desktop is hidden. No input event tap, no
        // stored coordinates, no synthetic clicks. Stop is a synchronous barrier.
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_queue);
        self->_timer = timer;
        NSUInteger generation = self->_generation;
        __weak PointerGuard *weakSelf = self;
        dispatch_source_set_event_handler(timer, ^{
            @autoreleasepool {
                PointerGuard *guard = weakSelf;
                if (!guard || guard->_generation != generation) return;
                [guard correct:s first:&guard->_initial];
            }
        });
        uint64_t frame = NSEC_PER_SEC / 60;
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, frame), frame, 2 * NSEC_PER_MSEC);
        dispatch_resume(timer);
    });
}

- (void)stop {
    dispatch_sync(_queue, ^{ [self cancelOnQueue]; });
}

- (void)dealloc {
    if (_timer) dispatch_source_cancel(_timer);
}
@end
