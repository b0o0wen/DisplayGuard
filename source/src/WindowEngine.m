// Moves other apps' windows between displays through the Accessibility API.
//
// Needs the "Accessibility" privacy permission for this process; without it every call fails and
// `trusted` reads NO. Full-screen windows cannot be repositioned (macOS pins them to their Space),
// so they are left where they are by default.
//
// How real apps take frame changes (measured on macOS 27 with Sublime Text, Chrome, Electron apps):
//   - a resize does not happen at once: it is animated and can take over a second to settle;
//   - a second write that arrives before the previous one was applied is lost (a position write right
//     after a size write left the window with its old size);
//   - a resize larger than the display the window is on at that moment is clipped to that display.
// So the engine moves first and resizes only once the window is on its destination display, waits for
// each write to be applied before sending the next, and polls the result instead of assuming it.
// The polling needs patience of its own: right after a size write apps report the requested size before
// the window really has it (a restore that trusted the first reading left five windows too small).
@import AppKit;
@import ApplicationServices;

#import "Displays.h"
#import "GuardState.h"
#import "Log.h"
#import "WindowEngine.h"

static const float kAXTimeoutSeconds = 0.5;         // per call, so a hung app cannot stall the guard
static const int kListAttempts = 3;                 // an app that is busy (for example right after a resize) may not answer at once
static const double kAXBudgetSeconds = 1.5;         // per app and scan
static const CGFloat kTolerance = 2;                // points: apps may round frames
static const CGFloat kFindTolerance = 4;            // points, when recognising a window after a restart
static const double kApplyDeadlineMS = 5000;        // for a whole batch of windows; the slowest move seen took 2.2 s
static const double kWriteSettleMS = 250;           // how long to wait for one write to become visible
static const double kResendAfterMS = 350;           // no progress since the last write: send it again
static const double kSettleConfirmMS = 300;         // a matching frame must keep matching this long before it is believed
static const double kQuietConfirmMS = 400;         // once all look settled, a last quiet period before the batch is done
static const int kProgressPollMS = 60;

static NSString *const kWindowRole = @"AXWindow";

static AXUIElementRef Element(id object) {
    return (__bridge AXUIElementRef)object;
}

static double NowMS(void) {
    return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6;
}

#pragma mark - Accessibility helpers (out-parameters are released by hand: they are plain CFTypeRef)

static NSString *CopyString(AXUIElementRef element, CFStringRef attribute) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(element, attribute, &value) != kAXErrorSuccess || value == NULL) return nil;
    NSString *text = [NSString stringWithFormat:@"%@", (__bridge id)value];
    CFRelease(value);
    return text;
}

static BOOL CopyBool(AXUIElementRef element, CFStringRef attribute, BOOL *result) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(element, attribute, &value) != kAXErrorSuccess || value == NULL) return NO;
    BOOL ok = CFGetTypeID(value) == CFBooleanGetTypeID();
    if (ok) *result = CFBooleanGetValue((CFBooleanRef)value);
    CFRelease(value);
    return ok;
}

static BOOL CopyRect(AXUIElementRef element, CGRect *rect) {
    CFTypeRef position = NULL, size = NULL;
    CGPoint origin = CGPointZero;
    CGSize dimensions = CGSizeZero;
    BOOL ok = AXUIElementCopyAttributeValue(element, kAXPositionAttribute, &position) == kAXErrorSuccess && position != NULL &&
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute, &size) == kAXErrorSuccess && size != NULL &&
              CFGetTypeID(position) == AXValueGetTypeID() && CFGetTypeID(size) == AXValueGetTypeID() &&
              AXValueGetValue((AXValueRef)position, kAXValueCGPointType, &origin) &&
              AXValueGetValue((AXValueRef)size, kAXValueCGSizeType, &dimensions);
    if (position) CFRelease(position);
    if (size) CFRelease(size);
    if (ok) *rect = CGRectMake(origin.x, origin.y, dimensions.width, dimensions.height);
    return ok;
}

static AXError SetPosition(AXUIElementRef element, CGPoint point) {
    id value = CFBridgingRelease(AXValueCreate(kAXValueCGPointType, &point));
    return value ? AXUIElementSetAttributeValue(element, kAXPositionAttribute, (__bridge CFTypeRef)value) : kAXErrorFailure;
}

static AXError SetSize(AXUIElementRef element, CGSize size) {
    id value = CFBridgingRelease(AXValueCreate(kAXValueCGSizeType, &size));
    return value ? AXUIElementSetAttributeValue(element, kAXSizeAttribute, (__bridge CFTypeRef)value) : kAXErrorFailure;
}

static BOOL SameOrigin(CGRect a, CGRect b) {
    return fabs(CGRectGetMinX(a) - CGRectGetMinX(b)) <= kTolerance && fabs(CGRectGetMinY(a) - CGRectGetMinY(b)) <= kTolerance;
}

static BOOL SameSize(CGRect a, CGRect b) {
    return fabs(CGRectGetWidth(a) - CGRectGetWidth(b)) <= kTolerance && fabs(CGRectGetHeight(a) - CGRectGetHeight(b)) <= kTolerance;
}

#pragma mark - A window on its way to a new frame

@interface FrameTarget : NSObject

@property (nonatomic, strong) id element;
@property (nonatomic) CGRect target;
@property (nonatomic) CGRect frame;        // as last read back
@property (nonatomic) BOOL readable;       // the window still exists (a few failed reads in a row mean it does not)
@property (nonatomic) NSInteger readFailures;
@property (nonatomic) BOOL placed;         // it is where it belongs (origin); the size may still be settling
@property (nonatomic) BOOL settled;        // frame equals the target
@property (nonatomic) double writtenMS;         // when the last write went out
@property (nonatomic) BOOL writeFailed;
@property (nonatomic) BOOL pendingSize;        // the window has not reached its place yet, so its size was not written
@property (nonatomic) double matchingSinceMS;  // since when the frame has matched the target without a gap (0: it does not)

@end

@implementation FrameTarget
@end

#pragma mark - WindowEngine

@implementation WindowEngine {
    BOOL _skipFullScreen;
}

- (instancetype)init {
    if ((self = [super init])) {
        _skipFullScreen = YES;
    }
    return self;
}

- (BOOL)isTrusted {
    return AXIsProcessTrusted();
}

- (void)setSkipFullScreen:(BOOL)skipFullScreen {
    _skipFullScreen = skipFullScreen;
}

- (BOOL)skipFullScreen {
    return _skipFullScreen;
}

// Apps with a normal window list; menu-bar helpers and agents have nothing worth moving.
- (NSArray<NSRunningApplication *> *)guiApplications {
    NSMutableArray<NSRunningApplication *> *apps = [NSMutableArray array];
    for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
        if (app.terminated || app.processIdentifier == getpid()) continue;
        if (app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
        [apps addObject:app];
    }
    return apps;
}

// AX elements of the app's top-level windows (all Spaces, minimized ones included). `error` gets the listing error.
// An app that does not answer in time is asked again: measured on macOS 27, Sublime Text and the Codex app
// each missed one listing right after their windows had been resized.
- (NSArray *)axWindowsForApplication:(NSRunningApplication *)app error:(AXError *)error {
    AXError failure = kAXErrorFailure;
    for (int attempt = 1; attempt <= kListAttempts; attempt++) {
        AXUIElementRef application = AXUIElementCreateApplication(app.processIdentifier);
        if (!application) break;
        AXUIElementSetMessagingTimeout(application, kAXTimeoutSeconds);
        CFTypeRef rawWindows = NULL;
        failure = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute, &rawWindows);
        CFRelease(application);
        if (failure != kAXErrorCannotComplete) {
            if (error) *error = failure;
            if (failure != kAXErrorSuccess || rawWindows == NULL) return @[];
            NSArray *windows = CFBridgingRelease(rawWindows);
            return [windows isKindOfClass:NSArray.class] ? windows : @[];
        }
        usleep(150000);
    }
    if (error) *error = failure;
    return @[];
}

- (void)enumerateWindowsOnDisplay:(Display *)source
                         reporting:(void (^)(NSRunningApplication *app, AXUIElementRef element, CGRect frame, NSString *title, NSString *subrole))visit
                           counts:(WindowOpReport *)report {
    for (NSRunningApplication *app in [self guiApplications]) {
        @autoreleasepool {
            double started = NowMS();
            AXError error = kAXErrorSuccess;
            NSArray *windows = [self axWindowsForApplication:app error:&error];
            if (error == kAXErrorAPIDisabled) {
                LogLine(@"没有辅助功能权限，读不到 %@ 的窗口", app.localizedName);
                continue;
            }
            if (error != kAXErrorSuccess) {
                report->unreachable++;   // timed out three times: its windows are left for the next sweep
                continue;
            }
            for (id window in windows) {
                if (NowMS() - started > kAXBudgetSeconds * 1000.0) break;   // the app is not answering; try again next time
                AXUIElementRef element = Element(window);
                AXUIElementSetMessagingTimeout(element, kAXTimeoutSeconds);
                if (![CopyString(element, kAXRoleAttribute) isEqualToString:kWindowRole]) continue;

                CGRect frame;
                if (!CopyRect(element, &frame) || CGRectGetWidth(frame) < 2 || CGRectGetHeight(frame) < 2) {
                    report->unreadable++;
                    continue;
                }
                if (![source hostsFrame:frame]) continue;

                BOOL flag = NO;
                if (CopyBool(element, kAXMinimizedAttribute, &flag) && flag) {
                    report->skippedMinimized++;
                    continue;
                }
                if (_skipFullScreen && CopyBool(element, CFSTR("AXFullScreen"), &flag) && flag) {
                    report->skippedFullScreen++;
                    continue;
                }
                visit(app, element, frame, CopyString(element, kAXTitleAttribute) ?: @"", CopyString(element, kAXSubroleAttribute) ?: @"");
            }
        }
    }
}

#pragma mark Applying frames

// Reads the window's frame; NO when the window is gone or cannot be read any more. One failed read is not
// taken as "gone": apps in the middle of a resize answer erratically, and giving up on the first failure left
// a window stranded at the wrong size.
- (BOOL)refresh:(FrameTarget *)target {
    CGRect frame;
    if (CopyRect(Element(target.element), &frame)) {
        target.readFailures = 0;
        target.readable = YES;
        target.frame = frame;
        return YES;
    }
    target.readFailures++;
    target.readable = target.readFailures < 8;
    return NO;
}

// Moves the window to the target's origin and, once that has been applied, asks for the target size.
// The size is not written before the position is in place: it would be clipped to the old display or lost.
- (void)write:(FrameTarget *)target {
    AXUIElementRef element = Element(target.element);
    target.pendingSize = NO;
    CGRect frame;
    if (!CopyRect(element, &frame)) {
        target.readable = NO;
        return;
    }
    target.readable = YES;
    if (!SameOrigin(frame, target.target)) {
        if (SetPosition(element, CGPointMake(CGRectGetMinX(target.target), CGRectGetMinY(target.target))) != kAXErrorSuccess) {
            target.writeFailed = YES;
        }
        double waited = 0;
        while (waited < kWriteSettleMS) {
            usleep(20000);
            waited += 20;
            if (!CopyRect(element, &frame)) {
                target.readable = NO;
                return;
            }
            if (SameOrigin(frame, target.target)) break;
        }
        if (!SameOrigin(frame, target.target)) {
            // Not there yet. The size waits for the next write, when the window is really on the other display.
            target.pendingSize = !SameSize(frame, target.target);
            target.frame = frame;
            target.writtenMS = NowMS();
            return;
        }
    }
    if (!SameSize(frame, target.target) && SetSize(element, CGSizeMake(CGRectGetWidth(target.target), CGRectGetHeight(target.target))) != kAXErrorSuccess) {
        target.writeFailed = YES;
    }
    target.frame = frame;
    target.writtenMS = NowMS();
}

// Sends every window on its way, then watches until they all have arrived (or time is up). A window that has not
// moved for a while gets its frame written again: some apps drop a write now and then. A frame is believed
// only after it has matched the target for kSettleConfirmMS: the first reading after a write can be the
// requested size rather than the window's real one.
- (void)apply:(NSArray<FrameTarget *> *)targets {
    if (targets.count == 0) return;
    for (FrameTarget *target in targets) [self write:target];
    double startedMS = NowMS();
    double settledSinceMS = 0;
    while (YES) {
        usleep(kProgressPollMS * 1000);
        double now = NowMS();
        BOOL settled = YES;
        for (FrameTarget *target in targets) {
            if (!target.readable) continue;
            CGRect previous = target.frame;
            if (![self refresh:target]) {
                if (target.readable) settled = NO;
                target.matchingSinceMS = 0;
                target.settled = NO;
                continue;
            }
            target.placed = SameOrigin(target.frame, target.target);
            if (target.placed && SameSize(target.frame, target.target)) {
                if (target.matchingSinceMS == 0) target.matchingSinceMS = now;
                target.settled = now - target.matchingSinceMS >= kSettleConfirmMS;
            } else {
                target.matchingSinceMS = 0;
                target.settled = NO;
            }
            if (target.settled) continue;
            settled = NO;
            BOOL stalled = CGRectEqualToRect(target.frame, previous);
            if (target.pendingSize || (stalled && now - target.writtenMS >= kResendAfterMS)) [self write:target];
        }
        if (NowMS() - startedMS > kApplyDeadlineMS) return;
        // A frame can read back as requested and still change afterwards; so "all settled" has to hold for a moment.
        if (!settled) {
            settledSinceMS = 0;
        } else {
            if (settledSinceMS == 0) settledSinceMS = now;
            if (now - settledSinceMS >= kQuietConfirmMS) return;
        }
    }
}

#pragma mark Relocating

- (NSArray<WindowRecord *> *)relocateFrom:(Display *)source to:(Display *)target dryRun:(BOOL)dryRun report:(WindowOpReport *)report {
    memset(report, 0, sizeof(*report));
    if (!target || !source) return @[];

    NSMutableArray<FrameTarget *> *moves = [NSMutableArray array];
    NSMutableArray<WindowRecord *> *records = [NSMutableArray array];
    __block WindowRecord *record = nil;
    [self enumerateWindowsOnDisplay:source
                           reporting:^(NSRunningApplication *app, AXUIElementRef element, CGRect frame, NSString *title, NSString *subrole) {
                               record = [[WindowRecord alloc] init];
                               record.pid = app.processIdentifier;
                               record.bundleIdentifier = app.bundleIdentifier ?: @"";
                               record.title = title;
                               record.subrole = subrole;
                               record.savedFrame = frame;
                               record.movedFrame = [target clampedFrame:DisplayRemapFrame(frame, source.bounds, target.visibleBounds)];
                               record.element = (__bridge id)element;
                               [records addObject:record];
                               if (!dryRun) {
                                   FrameTarget *move = [[FrameTarget alloc] init];
                                   move.element = record.element;
                                   move.target = record.movedFrame;
                                   [moves addObject:move];
                               }
                           }
                             counts:report];
    if (dryRun) {
        report->moved = (NSInteger)records.count;
        return records;
    }

    [self apply:moves];
    NSMutableArray<WindowRecord *> *placed = [NSMutableArray array];
    for (NSUInteger i = 0; i < records.count; i++) {
        FrameTarget *move = moves[i];
        if (!move.placed) {
            report->failed++;
            LogLine(@"%@ 的窗口没能移动%@", records[i].bundleIdentifier, move.writeFailed ? @"：系统拒绝" : @"");
            continue;
        }
        records[i].movedFrame = move.frame;   // where it really went, to recognise it when it is put back
        [placed addObject:records[i]];
    }
    report->moved = (NSInteger)placed.count;
    return placed;
}

#pragma mark Restoring

// A timeout or window closure must never redirect a live record to another
// window. Only a record loaded from disk needs to be matched again.
- (id)liveElementForRecord:(WindowRecord *)record {
    if (record.element) {
        AXUIElementRef element = Element(record.element);
        CGRect frame;
        if ([CopyString(element, kAXRoleAttribute) isEqualToString:kWindowRole] && CopyRect(element, &frame)) return record.element;
        return nil;
    }

    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:record.pid];
    if (app.terminated || (app && record.bundleIdentifier.length && ![app.bundleIdentifier isEqualToString:record.bundleIdentifier])) app = nil;
    if (!app) return nil;

    id exact = nil, onlyTitleMatch = nil;
    NSInteger exactMatches = 0, titleMatches = 0;
    for (id window in [self axWindowsForApplication:app error:NULL]) {
        AXUIElementRef element = Element(window);
        AXUIElementSetMessagingTimeout(element, kAXTimeoutSeconds);
        CGRect frame;
        if (![CopyString(element, kAXRoleAttribute) isEqualToString:kWindowRole] || !CopyRect(element, &frame)) continue;
        BOOL sameTitle = [(CopyString(element, kAXTitleAttribute) ?: @"") isEqualToString:record.title];
        BOOL sameFrame = fabs(CGRectGetMinX(frame) - CGRectGetMinX(record.movedFrame)) <= kFindTolerance &&
                         fabs(CGRectGetMinY(frame) - CGRectGetMinY(record.movedFrame)) <= kFindTolerance &&
                         fabs(CGRectGetWidth(frame) - CGRectGetWidth(record.movedFrame)) <= kFindTolerance &&
                         fabs(CGRectGetHeight(frame) - CGRectGetHeight(record.movedFrame)) <= kFindTolerance;
        if (sameFrame && sameTitle) {
            exactMatches++;
            exact = window;
        }
        if (sameTitle && record.title.length) {
            titleMatches++;
            onlyTitleMatch = window;
        }
    }
    if (exactMatches == 1) return exact;
    return titleMatches == 1 ? onlyTitleMatch : nil;
}

- (NSArray<WindowRecord *> *)restore:(NSArray<WindowRecord *> *)records to:(Display *)target dryRun:(BOOL)dryRun report:(WindowOpReport *)report {
    memset(report, 0, sizeof(*report));
    if (!target) {
        report->failed = (NSInteger)records.count;
        return [records copy];
    }
    if (dryRun) {
        report->moved = (NSInteger)records.count;
        return @[];
    }

    NSMutableArray<FrameTarget *> *moves = [NSMutableArray array];
    NSMutableArray<WindowRecord *> *found = [NSMutableArray array];   // records[i] is moved by moves[i]
    NSMutableSet *assigned = [NSMutableSet set];
    for (WindowRecord *record in records) {
        id element = [self liveElementForRecord:record];
        if (!element || [assigned containsObject:element]) continue;
        BOOL flag = NO;
        if ((CopyBool(Element(element), CFSTR("AXFullScreen"), &flag) && flag) ||
            (CopyBool(Element(element), kAXMinimizedAttribute, &flag) && flag)) continue;
        [assigned addObject:element];
        FrameTarget *move = [[FrameTarget alloc] init];
        move.element = element;
        move.target = [target clampedFrame:record.savedFrame];
        move.readable = YES;
        [moves addObject:move];
        [found addObject:record];
    }

    [self apply:moves];
    NSMutableArray<WindowRecord *> *pending = [NSMutableArray array];
    for (NSUInteger i = 0; i < found.count; i++) {
        WindowRecord *record = found[i];
        if (moves[i].placed) {
            record.element = moves[i].element;
            report->moved++;
        } else {
            [pending addObject:record];
        }
    }
    for (WindowRecord *record in records) {
        if (![found containsObject:record]) [pending addObject:record];   // the window is gone
    }
    report->failed = (NSInteger)pending.count;
    if (pending.count) LogLine(@"%ld 个窗口没能移回外接显示器（窗口已关闭，或应用拒绝移动）", (long)pending.count);
    return pending;
}

@end
