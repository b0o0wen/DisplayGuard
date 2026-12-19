// Exercise the production watcher, timers, geometry and commands without touching a real desktop.
#import "Watcher.h"

static int checks;
#define Expect(test) do { checks++; if (!(test)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #test); exit(1); } } while (0)

@interface Panel : Display
@property BOOL laptop;
@property (copy) NSString *name;
@property (copy) NSString *mode;
@end
@implementation Panel
- (BOOL)builtIn { return self.laptop; }
- (CGDirectDisplayID)displayID { return self.laptop ? 1 : 2; }
- (CGRect)bounds { return self.laptop ? CGRectMake(0,0,1496,967) : CGRectMake(1496,-198,1920,1080); }
- (NSString *)identity { return _name ?: @"test-LG"; }
- (NSString *)modeKey { return _mode ?: @"4k60"; }
@end

@interface Monitor : NSObject
@property BOOL noService, silent;
@property int input;
@property int frequency, hReads;
@property BOOL dropFirst, fluctuate, lostTiming;
@end
@implementation Monitor
- (BOOL)open { return !_noService; }
- (DDCReadResult)readVCP:(unsigned char)code attempts:(int)attempts {
    (void)attempts;
    if (code == 0xAC && !_silent) {
        ++_hReads;
        if (_lostTiming || (_dropFirst && _hReads == 1)) return (DDCReadResult){.status = DDCReadNoReply};
        int hz = _frequency + ((_fluctuate && _hReads == 2) ? 1500 : 0);
        return (DDCReadResult){.status = DDCReadOK, .maximum = hz >> 16, .current = hz & 0xffff};
    }
    return (DDCReadResult){ .status = _silent ? DDCReadNoReply : DDCReadOK, .current = code == 0xF4 ? _input : 0 };
}
@end

@interface TestPointer : PointerGuard
@property (atomic) CGPoint pos;
@property (atomic) BOOL pressed, stale;
@property (atomic) int moves;
@end
@implementation TestPointer
- (BOOL)readPosition:(CGPoint *)point { *point = self.pos; return YES; }
- (BOOL)dragging { return self.pressed; }
- (BOOL)canWarp:(PointerScreens)s { (void)s; return !self.stale; }
- (CGError)warp:(CGPoint)point { self.pos = point; self.moves++; return kCGErrorSuccess; }
@end

@interface TestEngine : WindowEngine
@property BOOL denied, empty, delayRestore, testSlowWindow;
@property int moves, returns;
@property TestPointer *cursor;
@end
@implementation TestEngine
- (BOOL)isTrusted { return !_denied; }
- (NSArray *)relocateFrom:(Display *)a to:(Display *)b dryRun:(BOOL)dry report:(WindowOpReport *)report {
    (void)a; (void)b;
    *report = (WindowOpReport){0};
    if (dry) return @[];
    _moves++;
    if (_testSlowWindow) {
        Expect(_cursor.active && _cursor.pos.x < 1496);
        _cursor.pos = CGPointMake(1502, 162);
        [NSThread sleepForTimeInterval:0.12];
        Expect(CGPointEqualToPoint(_cursor.pos, CGPointMake(1495,162)));
        _testSlowWindow = NO;
    }
    if (_empty) return @[];
    WindowRecord *record = [WindowRecord new];
    record.pid = 123;
    record.element = @"same";
    record.savedFrame = CGRectMake(1500,40,400,400);
    record.movedFrame = CGRectMake(100,40,400,400);
    report->moved = 1;
    return @[record];
}
- (NSArray *)restore:(NSArray *)records to:(Display *)target dryRun:(BOOL)dry report:(WindowOpReport *)report {
    (void)target; (void)dry;
    Expect(!_cursor.active);
    _returns++;
    *report = (WindowOpReport){.failed = _delayRestore ? 1 : 0, .moved = _delayRestore ? 0 : 1};
    return _delayRestore ? records : @[];
}
@end

@interface Scenario : Watcher
@property Panel *lg, *mac;
@property Monitor *monitor;
@property BOOL locked, unpaired;
@property TestPointer *cursor;
@property TestEngine *windows;
@end
@implementation Scenario
- (instancetype)init {
    if ((self = [super init])) {
        _mac = [Panel new]; _mac.laptop = YES;
        _lg = [Panel new];
        _monitor = [Monitor new]; _monitor.input = 7;
        self.pointer = _cursor = [TestPointer new];
        self.engine = _windows = [TestEngine new];
        _windows.cursor = _cursor;
        _cursor.pos = CGPointMake(2456,342);
    }
    return self;
}
- (BOOL)pairExternal:(Display **)external builtIn:(Display **)builtIn {
    *external = _lg; *builtIn = _mac; return !_unpaired;
}
- (BOOL)sessionLocked { return _locked; }
- (DDCSink *)sinkFor:(Display *)display { (void)display; return (DDCSink *)_monitor; }
- (void)saveState {} // never write real application state
- (void)poll:(int)count { for (int i=0; i<count; i++) [self tick]; }
@end

static void TestTiming(void) {
    // Stuck source registers, three-read sampling, one dropped packet, brief
    // loss of the pair during the input change, then a verified return.
    Scenario *s = [Scenario new];
    s.monitor.frequency = 135000;
    s.monitor.dropFirst = YES;
    [s handleCommand:@"learn-home"];
    Expect([s.learning[@"172"] intValue] == 135000 && s.monitor.hReads == 4);
    s.unpaired = YES;
    [s poll:2];
    s.unpaired = NO;
    s.monitor.frequency = 133500;
    Expect([[s handleCommand:@"learn-away"] containsString:@"第 3 步"]);
    Expect(!s.profile && !s.windows.moves);
    [s handleCommand:@"learn-back"];
    Expect(!s.profile);
    s.monitor.frequency = 135000;
    [s handleCommand:@"learn-back"];
    Expect([s.profile[@"code"] intValue] == 0xAC && [s.profile[@"other"] intValue] == 133500);
    [s tick];
    Expect(s.tracker.presence == PresenceUnknown);
    [s tick];
    Expect(s.tracker.presence == PresencePresent);

    s.monitor.frequency = 133500;
    [s tick];
    s.monitor.lostTiming = YES;
    [s tick];
    s.monitor.lostTiming = NO;
    [s tick];
    Expect(!s.windows.moves);
    [s tick];
    Expect(s.pointer.active && s.windows.moves == 1 && s.layoutActive);
    s.monitor.frequency = 135000;
    [s tick];
    s.monitor.lostTiming = YES;
    [s tick];
    Expect(s.pointer.active && !s.windows.returns);
    s.monitor.lostTiming = NO;
    [s tick];
    Expect(s.pointer.active && !s.windows.returns);
    [s tick];
    Expect(!s.pointer.active && s.windows.returns == 1);

    s.lg.mode = @"4k50";
    s.monitor.frequency = 133500;
    [s poll:6];
    Expect(s.tracker.presence == PresenceUnknown && !s.pointer.active);
    s.lg.mode = nil;
    [s poll:2];
    Expect(s.pointer.active);
    s.monitor.frequency = 150000;
    [s poll:4];
    Expect(!s.pointer.active && s.layoutActive && s.windows.returns == 1);
    s.monitor.silent = YES;
    [s poll:10];
    Expect(!s.pointer.active && s.layoutActive && s.windows.returns == 1);
    s.monitor.silent = NO;
    s.monitor.frequency = 135000;
    [s tick];
    Expect(s.layoutActive);
    [s tick];
    Expect(!s.layoutActive && s.windows.returns == 2);
    // Changing displays invalidates the active profile until the original returns.
    s.lg.name = @"other";
    s.monitor.frequency = 133500;
    [s poll:4];
    Expect(!s.pointer.active);
    s.lg.name = nil;
    [s poll:2];
    Expect(s.pointer.active);
    [s handleCommand:@"restore"];
    [s poll:4];
    Expect(!s.pointer.active);

    s = [Scenario new];
    s.monitor.frequency = 135000;
    s.monitor.fluctuate = YES;
    [s handleCommand:@"learn-home"];
    Expect(!s.learning[@"172"]);
    s.monitor.frequency = 0;
    [s handleCommand:@"learn-home"];
    Expect(!s.learning[@"172"]);
    s.monitor.frequency = 135000;
    [s handleCommand:@"learn-home"];
    s.monitor.frequency = 133500;
    s.learningStarted = [NSDate dateWithTimeIntervalSinceNow:-301];
    [s handleCommand:@"learn-away"];
    Expect(!s.learningAway.count && !s.profile.count);
    [s handleCommand:@"learn-home"];
    s.lg.name = @"different";
    [s tick];
    Expect(!s.learning && !s.learningAway);
}

int main(void) {
    @autoreleasepool {
        Scenario *s = [Scenario new];
        s.monitor.noService = YES;
        [s poll:15];
        Expect(!s.tracker.isArmed && !s.pointer.active);
        s.monitor.noService = NO;
        [s tick];
        s.monitor.silent = YES;
        [s poll:3];
        Expect(!s.pointer.active && !s.windows.moves);
        s.windows.testSlowWindow = YES;
        [s tick];
        Expect(s.pointer.active && s.windows.moves == 1 && s.records.count == 1);
        [s poll:6];
        Expect(s.records.count == 1 && s.cursor.moves == 2);
        s.monitor.silent = NO;
        [s tick];
        Expect(s.pointer.active && !s.windows.returns);
        s.windows.delayRestore = YES;
        [s tick];
        Expect(!s.pointer.active && s.restorePending && s.records.count == 1);
        s.windows.delayRestore = NO;
        [s poll:2];
        Expect(s.windows.returns == 2 && !s.records.count && !s.restorePending);
        s.cursor.pos = CGPointMake(1555,150);
        [NSThread sleepForTimeInterval:0.08];
        Expect(s.cursor.pos.x == 1555);

        s = [Scenario new];
        s.windows.empty = YES;
        [s tick];
        [s handleCommand:@"move"];
        Expect(CGPointEqualToPoint(s.cursor.pos, CGPointMake(748,484)));
        Expect(s.pointer.active && !s.records.count);
        [s poll:4];
        Expect(s.pointer.active);
        [s handleCommand:@"restore"];
        Expect(!s.pointer.active && !s.windows.returns);
        [s handleCommand:@"cursor"];
        Expect(s.cursor.moves == 1 && !s.pointer.active);
        s.cursor.pos = CGPointMake(1800,10);
        [s handleCommand:@"cursor"];
        Expect(s.cursor.moves == 2 && !s.pointer.active);
        [s handleCommand:@"toggle"];
        Expect(s.pointer.active);
        [s handleCommand:@"toggle"];
        Expect(!s.pointer.active);
        s.monitor.silent = YES;
        [s poll:5];
        Expect(s.pointer.active);
        [s handleCommand:@"restore"];
        [s poll:6];
        Expect(!s.pointer.active);
        s.monitor.silent = NO;
        [s poll:2];
        s.monitor.silent = YES;
        [s poll:4];
        Expect(s.pointer.active);
        [s handleCommand:@"pause"];
        [s poll:3];
        Expect(!s.pointer.active);
        [s handleCommand:@"resume"];
        [s poll:7];
        Expect(!s.pointer.active);
        [s tick];
        Expect(s.pointer.active);
        s.locked = YES;
        [s tick];
        Expect(!s.pointer.active);
        s.locked = NO;
        [s tick];
        Expect(s.pointer.active);
        s.unpaired = YES;
        [s tick];
        Expect(!s.pointer.active && s.tracker.presence == PresenceUnknown);
        s.unpaired = NO;
        s.lg.name = @"unrelated";
        [s poll:10];
        Expect(!s.tracker.isArmed && !s.pointer.active);

        s = [Scenario new];
        s.cursor.pressed = YES;
        [s handleCommand:@"move"];
        Expect(s.pointer.active && s.cursor.moves == 0);
        s.cursor.stale = YES;
        s.cursor.pressed = NO;
        [NSThread sleepForTimeInterval:0.09];
        Expect(!s.cursor.moves);
        s.cursor.stale = NO;
        [NSThread sleepForTimeInterval:0.09];
        Expect(s.cursor.moves == 1);
        [s handleCommand:@"restore"];
        s.dryRun = YES;
        [s tick];
        s.monitor.silent = YES;
        [s poll:6];
        [s handleCommand:@"move"];
        [s handleCommand:@"cursor"];
        Expect(!s.pointer.active && s.cursor.moves == 1 && s.windows.moves == 1);

        s = [Scenario new];
        s.windows.denied = YES;
        [s handleCommand:@"move"];
        Expect(s.cursor.moves == 1 && !s.windows.moves);
        [s handleCommand:@"restore"];
        Expect(!s.pointer.active);
        [s handleCommand:@"learn-home"];
        [s handleCommand:@"learn-away"];
        Expect(!s.profile);
        s.monitor.input = 8;
        [s handleCommand:@"learn-away"];
        Expect(s.profile.count && !s.pointer.active);
        [s poll:2];
        Expect(s.pointer.active);
        s.monitor.input = 7;
        [s poll:2];
        Expect(!s.pointer.active);
        s.monitor.input = 77;
        [s poll:10];
        Expect(!s.pointer.active && s.tracker.presence == PresenceUnknown);
        [s handleCommand:@"forget"];
        Expect(!s.profile);
        TestTiming();
        printf("workflow: %d checks, 0 failed\n", checks);
    }
    return 0;
}
