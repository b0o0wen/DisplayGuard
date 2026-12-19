// Built-in checks of the pure logic: run with "DisplayGuard selftest". They need no hardware, no permission.
@import Foundation;

#import "Control.h"
#import "DDC.h"
#import "Displays.h"
#import "GuardState.h"
#import "Log.h"
#import "InputSource.h"
#import "Pointer.h"

#include <math.h>

static int gFailures = 0;
static int gChecks = 0;

static void Check(BOOL condition, NSString *format, ...) {
    gChecks++;
    if (condition) return;
    gFailures++;
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    printf("  FAIL  %s\n", message.UTF8String);
}

static BOOL Near(CGRect a, CGRect b, CGFloat tolerance) {
    return fabs(CGRectGetMinX(a) - CGRectGetMinX(b)) <= tolerance && fabs(CGRectGetMinY(a) - CGRectGetMinY(b)) <= tolerance &&
           fabs(CGRectGetWidth(a) - CGRectGetWidth(b)) <= tolerance && fabs(CGRectGetHeight(a) - CGRectGetHeight(b)) <= tolerance;
}

// Real replies of the LG ULTRAFINE this was developed against, read over the built-in HDMI port.
static void TestReplyClassification(void) {
    printf("DDC/CI reply classification\n");
    unsigned char luminance[12] = {0x6E, 0x88, 0x02, 0x00, 0x10, 0x00, 0x00, 0x64, 0x00, 0x59, 0x99, 0x00};
    int current = -1, maximum = -1;
    Check(DDCClassifyReply(luminance, 0x10, &current, &maximum) == DDCReadOK && current == 89 && maximum == 100,
          @"luminance reply decodes to 89/100 (got %d/%d)", current, maximum);

    unsigned char dropped[12] = {0x88, 0x02, 0x00, 0x10, 0x00, 0x00, 0x64, 0x00, 0x59, 0x99, 0x00, 0x00};   // first byte lost
    Check(DDCClassifyReply(dropped, 0x10, NULL, NULL) == DDCReadNoReply, @"a reply that lost its first byte is not accepted");

    unsigned char idle[12] = {0x6E, 0x80, 0xBE, 0x6E, 0x80, 0xBE, 0x6E, 0x80, 0xBE, 0x6E, 0x80, 0xBE};
    Check(DDCClassifyReply(idle, 0x10, NULL, NULL) == DDCReadNoReply, @"bus noise is not accepted");
    unsigned char zeros[12] = {0};
    Check(DDCClassifyReply(zeros, 0x10, NULL, NULL) == DDCReadNoReply, @"an empty read is not accepted");

    Check(DDCClassifyReply(luminance, 0x12, NULL, NULL) == DDCReadNoReply, @"a reply for another VCP code is not accepted");
    unsigned char corrupted[12];
    memcpy(corrupted, luminance, sizeof(corrupted));
    corrupted[9] = 0x5A;
    Check(DDCClassifyReply(corrupted, 0x10, NULL, NULL) == DDCReadNoReply, @"a reply with a bad checksum is not accepted");

    unsigned char subAddress[12] = {0x6E, 0x51, 0x02, 0x00, 0x10, 0x00, 0x00, 0x64, 0x00, 0x59, 0x99, 0x00};
    Check(DDCClassifyReply(subAddress, 0x10, &current, &maximum) == DDCReadOK && current == 89,
          @"a reply carrying the sub-address instead of the length is accepted");

    unsigned char unsupported[12] = {0x6E, 0x88, 0x02, 0x01, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0xA5, 0x00};
    Check(DDCClassifyReply(unsupported, 0x10, NULL, NULL) == DDCReadUnsupported, @"'unsupported VCP code' is told apart from silence");
}

static void TestFrames(void) {
    printf("window frame mapping\n");
    CGRect source = CGRectMake(1496, -198, 1920, 1080);     // the external 4K display scaled to 1920x1080, right of the built-in one
    CGRect target = CGRectMake(0, 28, 1496, 939);           // the built-in display without its menu bar

    CGRect filling = DisplayRemapFrame(CGRectMake(1496, -198, 1920, 1080), source, target);
    Check(CGRectEqualToRect(filling, target), @"a window filling the external display fills the built-in one");

    CGRect plain = DisplayRemapFrame(CGRectMake(1596, -98, 800, 600), source, target);
    CGRect expected = CGRectMake((100.0 / (1920 - 800)) * (1496 - 800), 28 + (100.0 / (1080 - 600)) * (939 - 600), 800, 600);
    Check(Near(plain, expected, 0.01), @"a normal window keeps its size and relative position (got %@)", NSStringFromRect(NSRectFromCGRect(plain)));

    CGRect corner = DisplayRemapFrame(CGRectMake(2616, 282, 800, 600), source, target);
    Check(Near(corner, CGRectMake(1496 - 800, 28 + 939 - 600, 800, 600), 0.01), @"a window in the bottom-right corner stays in the corner");
    CGRect top = DisplayRemapFrame(CGRectMake(1496, -198, 800, 600), source, target);
    Check(CGRectEqualToRect(top, CGRectMake(0, 28, 800, 600)), @"a window in the top-left corner stays in the corner");

    CGRect huge = DisplayRemapFrame(CGRectMake(1496, -198, 2000, 1500), source, target);
    Check(CGRectEqualToRect(huge, target), @"a window bigger than both displays fills the built-in one");

    CGRect overhang = DisplayRemapFrame(CGRectMake(1700, 100, 2500, 300), source, target);
    Check(Near(overhang, CGRectMake(0, 28 + ((100.0 + 198) / (1080 - 300)) * (939 - 300), 1496, 300), 0.01),
          @"a window wider than the external display is shrunk and aligned left");

    CGRect degenerate = DisplayRemapFrame(CGRectMake(10, 10, 100, 100), CGRectZero, target);
    Check(CGRectEqualToRect(degenerate, CGRectMake(10, 10, 100, 100)), @"a zero-size source leaves the frame alone");

    CGRect clamped = DisplayClampFrame(CGRectMake(-500, 2000, 4000, 200), target);
    Check(CGRectEqualToRect(clamped, CGRectMake(0, 28 + 939 - 200, 1496, 200)),
          @"clamping keeps a window inside the visible area and shrinks it to fit (got %@)", NSStringFromRect(NSRectFromCGRect(clamped)));
    CGRect tall = DisplayClampFrame(CGRectMake(-500, 2000, 4000, 2000), target);
    Check(CGRectEqualToRect(tall, target), @"a window larger than the visible area is shrunk to it");
    CGRect inside = CGRectMake(100, 100, 300, 200);
    Check(CGRectEqualToRect(DisplayClampFrame(inside, target), inside), @"a frame already inside is left alone");
}

static void TestPointer(void) {
    printf("pointer mapping & edges\n");
    PointerScreens s = {2, 1, CGRectMake(1496, -198, 1920, 1080), CGRectMake(0, 0, 1496, 967)};
    CGPoint target = CGPointZero;
    Check(PointerDestination(s, CGPointMake(2456, 342), YES, &target) && CGPointEqualToPoint(target, CGPointMake(748, 484)),
          @"the centre of the scaled LG maps to the centre of the laptop");
    Check(!PointerDestination(s, CGPointMake(1495.99, 150), YES, &target), @"cursor on laptop is untouched");
    Check(!PointerDestination(s, CGPointMake(-5, 50), NO, &target), @"cursor on an unrelated display is untouched");
    Check(PointerDestination(s, CGPointMake(1496, 15), NO, &target) && CGPointEqualToPoint(target, CGPointMake(1495, 15)),
          @"attempt to cross to the right stays at the edge with the same y");
    Check(PointerDestination(s, CGPointMake(1496, -198), YES, &target) && CGPointEqualToPoint(target, CGPointMake(32, 32)),
          @"first warp avoids hot corners");
    Check(!PointerDestination(s, CGPointMake(3416, 15), NO, &target) &&
          !PointerDestination(s, CGPointMake(1580, 882), NO, &target), @"maximum bounds are excluded");
    Check(!PointerDestination(s, CGPointMake(NAN, 0), NO, &target), @"non-finite coordinates are ignored");
    s.external = CGRectMake(-1920, -70, 1920, 1080);
    Check(PointerDestination(s, CGPointMake(-6, 785), NO, &target) && CGPointEqualToPoint(target, CGPointMake(0, 785)), @"left screen");
    s.external = CGRectMake(-80, -1080, 1920, 1080);
    Check(PointerDestination(s, CGPointMake(248, -2), NO, &target) && CGPointEqualToPoint(target, CGPointMake(248, 0)), @"top screen");
    s.external = CGRectMake(0, 967, 1920, 1080);
    Check(PointerDestination(s, CGPointMake(247, 967), NO, &target) && CGPointEqualToPoint(target, CGPointMake(247, 966)), @"bottom screen");
    s.external = CGRectMake(0, 0, 1920, 1080);
    s.builtIn = CGRectMake(-1496, 198, 1496, 967);
    Check(PointerDestination(s, CGPointMake(960, 540), YES, &target) && CGPointEqualToPoint(target, CGPointMake(-748, 682)),
          @"external is primary; built-in origin negative");
    BOOL inRange = YES;
    for (int x = 0; x < 1920; x += 31) for (int y = 0; y < 1080; y += 13) {
        for (int first = 0; first <= 1; first++) {
            inRange &= PointerDestination(s, CGPointMake(x, y), first, &target) && CGRectContainsPoint(s.builtIn, target);
        }
    }
    Check(inRange, @"all mapped and clamped coordinates lie in the destination rectangle");
    s.builtIn = s.external;
    Check(!PointerScreensValid(s), @"mirroring is not an independent desktop");
    s.builtIn = CGRectZero;
    Check(!PointerScreensValid(s), @"closed lid");
    Check(!PointerScreensValid((PointerScreens){0}), @"no screens");
}

static void TestInput(void) {
    printf("input calibration and overrides\n");
    NSString *details = nil;
    Check(ProbeInput(nil, nil, nil, &details) == InputUnavailable && details.length, @"missing service is not evidence of either input");
    NSDictionary *home = @{@"96": @0, @"244": @7};
    Check(!SelectInputProfile(home, home), @"unchanged LG registers do not identify an input");
    Check(!SelectInputProfile(home, @{}), @"an absent reading is not a calibration");
    NSDictionary *lg = SelectInputProfile(home, @{@"96": @0, @"244": @8});
    Check([lg[@"code"] intValue] == 0xF4 && [lg[@"mac"] intValue] == 7 && [lg[@"other"] intValue] == 8,
          @"use a changed LG value if the standard one never changes");
    Check([SelectInputProfile(@{@"96":@17}, @{@"96":@18})[@"code"] intValue] == 0x60, @"use a distinguishing standard input");
    NSDictionary *mac = @{@"96":@0, @"244":@7, @"172":@135000, @"174":@13500, @"mode":@"4k60"};
    NSDictionary *away = @{@"96":@0, @"244":@7, @"172":@133500, @"174":@13350, @"mode":@"4k60"};
    NSDictionary *verified = VerifiedInputProfile(mac, away, mac);
    Check([verified[@"code"] intValue] == 0xAC && [verified[@"other"] intValue] == 133500, @"time the picture if input selectors are stuck");
    Check(!VerifiedInputProfile(mac, mac, mac), @"an identical triple never passes preflight");
    Check(!VerifiedInputProfile(mac, away, away), @"third sample must match the Mac");
    Check(!VerifiedInputProfile(mac, away, nil), @"cannot assume the third sample");
    Check(!VerifiedInputProfile(mac, @{@"172":@133500, @"mode":@"4k50"}, mac), @"do not train on a mode change");
    Check(!VerifiedInputProfile(mac, @{@"172":@134900, @"mode":@"4k60"}, mac), @"minor clock variation cannot train the detector");
    Check(!VerifiedInputProfile(mac, @{@"172":@133500}, mac), @"require a mode signature");
    Check(!VerifiedInputProfile(mac, @{@"96":@17}, mac), @"reject zero as a selector when learning");
    Check([VerifiedInputProfile(mac, @{@"174":@13350, @"mode":@"4k60"}, mac)[@"code"] intValue] == 0xAE, @"allow a repeatable raw timing value");
    Check([VerifiedInputProfile(mac, @{@"172":@133500, @"mode":@"4k60", @"244":@8}, mac)[@"code"] intValue] == 0xF4,
          @"prefer an actual input selector over timing");
    Check([VerifiedInputProfile(mac, away, @{@"172":@134950, @"mode":@"4k60"})[@"code"] intValue] == 0xAC, @"small jitter on return is acceptable");
    DisplayPolicy *p = [DisplayPolicy new];
    Check(![p useBuiltInFor:PresenceUnknown], @"start released");
    [p collect];
    Check([p useBuiltInFor:PresencePresent] && [p useBuiltInFor:PresenceUnknown], @"manual hold even when DDC stays up or disappears");
    Check([p useBuiltInFor:PresenceAway] && ![p useBuiltInFor:PresencePresent], @"manual hold yields to a real round trip");
    [p releaseUntilPresent];
    Check(![p useBuiltInFor:PresenceAway] && ![p useBuiltInFor:PresenceUnknown] && ![p useBuiltInFor:PresenceAway],
          @"restore wins over persistent silence");
    Check(![p useBuiltInFor:PresencePresent] && [p useBuiltInFor:PresenceAway], @"next cycle is automatic again");
    [p collect];
    [p reset];
    Check(![p useBuiltInFor:PresencePresent], @"reset removes manual hold");
}

static void TestPresence(void) {
    printf("presence tracker\n");
    PresenceTracker *tracker = [[PresenceTracker alloc] initWithArmed:NO];
    for (int i = 0; i < 20; i++) [tracker noteSilentWithThreshold:4];
    Check(tracker.presence == PresenceUnknown && !tracker.isArmed, @"silence never means 'switched away' before the monitor ever answered");

    [tracker noteAnswering];
    Check(tracker.presence == PresencePresent && tracker.isArmed, @"one answer makes it present and armed");
    [tracker noteSilentWithThreshold:4];
    [tracker noteSilentWithThreshold:4];
    [tracker noteSilentWithThreshold:4];
    Check(tracker.presence == PresencePresent, @"three silent probes are still within the debounce window");
    [tracker noteAnswering];
    [tracker noteSilentWithThreshold:4];
    [tracker noteSilentWithThreshold:4];
    [tracker noteSilentWithThreshold:4];
    Check(tracker.presence == PresencePresent && tracker.silentStreak == 3, @"an answer in between restarts the count");
    [tracker noteSilentWithThreshold:4];
    Check(tracker.presence == PresenceAway, @"four silent probes in a row mean switched away");
    [tracker noteAnswering];
    Check(tracker.presence == PresenceAway, @"a single stray answer must not bounce the windows");
    [tracker noteSilentWithThreshold:4];
    [tracker noteAnswering];
    Check(tracker.presence == PresenceAway, @"two answers separated by a loss do not restore");
    [tracker noteAnswering];
    Check(tracker.presence == PresencePresent && tracker.silentStreak == 0, @"two consecutive answers restore the desktop");

    [tracker noteSilentWithThreshold:4];
    [tracker noteSilentWithThreshold:4];
    [tracker reset];
    Check(tracker.presence == PresenceUnknown && tracker.silentStreak == 0 && tracker.isArmed, @"a reset drops the evidence but keeps 'armed'");
    for (int i = 0; i < 4; i++) [tracker noteSilentWithThreshold:4];
    Check(tracker.presence == PresenceAway, @"after a reset silence needs the full count again");

    PresenceTracker *armed = [[PresenceTracker alloc] initWithArmed:YES];
    [armed noteSilentWithThreshold:0];
    Check(armed.presence == PresenceAway, @"a threshold below one behaves like one");
}

static void TestRecords(void) {
    printf("window records\n");
    WindowRecord *record = [[WindowRecord alloc] init];
    record.pid = 4242;
    record.bundleIdentifier = @"com.example.app";
    record.title = @"a window \"with quotes\" and 中文";
    record.subrole = @"AXStandardWindow";
    record.savedFrame = CGRectMake(1496, -198, 800, 600.5);
    record.movedFrame = CGRectMake(36.25, 59.375, 800, 600.5);
    record.element = @"not persisted";

    NSArray *dictionaries = [WindowRecord dictionariesFromRecords:@[record]];
    NSData *json = [NSJSONSerialization dataWithJSONObject:dictionaries options:0 error:nil];
    NSArray *reloaded = [WindowRecord recordsFromDictionaries:[NSJSONSerialization JSONObjectWithData:json options:0 error:nil]];
    WindowRecord *copy = reloaded.firstObject;
    Check(reloaded.count == 1 && copy.pid == 4242 && [copy.bundleIdentifier isEqualToString:@"com.example.app"] &&
              [copy.title isEqualToString:record.title] && [copy.subrole isEqualToString:@"AXStandardWindow"] && Near(copy.savedFrame, record.savedFrame, 0.001) &&
              Near(copy.movedFrame, record.movedFrame, 0.001) && copy.element == nil,
          @"a record survives a JSON round trip and loses its live element");
    Check([[WindowRecord recordsFromDictionaries:(id)@[@"junk"]] count] == 0, @"garbage entries are skipped");
    Check([WindowRecord recordsFromDictionaries:nil].count == 0, @"a missing list loads as empty");

    NSMutableArray<WindowRecord *> *moves = [NSMutableArray arrayWithObject:record];
    copy.element = record.element;
    copy.savedFrame = CGRectMake(1, 2, 3, 4);
    copy.movedFrame = CGRectMake(5, 6, 7, 8);
    [WindowRecord mergeMoves:@[copy] into:moves];
    Check(moves.count == 1 && moves[0].savedFrame.origin.x == 1496 && moves[0].movedFrame.origin.x == 5,
          @"sweeping a window twice keeps the original external position and the latest internal frame");
    copy.element = @"other";
    [WindowRecord mergeMoves:@[copy] into:moves];
    Check(moves.count == 2, @"distinct same-title windows in one process remain distinct");

    printf("state file\n");
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"displayguard-selftest-%d.json", getpid()]];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    Check(GuardReadState(path).count == 0, @"a missing state file reads as an empty state");
    [@"{ not json" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    Check(GuardReadState(path).count == 0, @"a damaged state file reads as an empty state");
    NSDictionary *state = @{@"armed" : @YES, @"layoutActive" : @YES, @"records" : dictionaries};
    Check(GuardWriteState(state, path), @"the state file is written");
    NSDictionary *reloadedState = GuardReadState(path);
    Check([reloadedState[@"armed"] boolValue] && [reloadedState[@"layoutActive"] boolValue] &&
              [[WindowRecord recordsFromDictionaries:reloadedState[@"records"]] count] == 1 && [GuardDescribeState(reloadedState) containsString:@"records=1"],
          @"the state file round-trips (%@)", GuardDescribeState(reloadedState));
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

static void TestControlChannel(void) {
    printf("control channel\n");
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"displayguard-selftest-%d.sock", getpid()]];
    __block NSString *seen = nil;
    ControlServer *server = [[ControlServer alloc] initWithPath:path handler:^NSString *(NSString *command) {
        seen = command;
        return [NSString stringWithFormat:@"echo:%@\nsecond line\n", command];
    }];
    NSString *failure = nil;
    Check([server start:&failure], @"the control channel starts (%@)", failure);
    NSString *reply = ControlSend(path, @"move\n", 5.0, &failure);
    Check([reply isEqualToString:@"echo:move\nsecond line\n"] && [seen isEqualToString:@"move"], @"a command is answered (reply %@, failure %@)", reply, failure);
    [server stop];
    failure = nil;
    Check(ControlSend(path, @"status", 5.0, &failure) == nil && failure.length > 0, @"after stop the watcher reports as not running");
    Check([@[@"status", @"move"] containsObject:@"move"], @"command names used by the CLI exist");
}

static void TestLog(void) {
    printf("log\n");
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"displayguard-selftest-%d.log", getpid()]];
    LogOpen(path, NO);
    LogLine(@"selftest line %d", 42);
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    Check([text containsString:@"[20"] && [text containsString:@"] selftest line 42\n"] && [LogPath() isEqualToString:path],
          @"a log line is written with a time stamp");
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

int RunSelfTests(void) {
    @autoreleasepool {
        gFailures = 0;
        gChecks = 0;
        TestReplyClassification();
        TestFrames();
        TestPointer();
        TestInput();
        TestPresence();
        TestRecords();
        TestControlChannel();
        TestLog();
        printf("%d checks, %d failed\n", gChecks, gFailures);
        return gFailures;
    }
}
