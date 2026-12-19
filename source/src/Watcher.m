#import "Watcher.h"
#include <sys/file.h>
#include <fcntl.h>

static volatile sig_atomic_t gStop = 0;

static void HandleSignal(int number) {
    (void)number;
    gStop = 1;
}

static double NowMilliseconds(void) {
    return [NSDate timeIntervalSinceReferenceDate] * 1000.0;
}

static NSString *RectText(CGRect rect) {
    return [NSString stringWithFormat:@"(%.0f, %.0f, %.0f×%.0f)", CGRectGetMinX(rect), CGRectGetMinY(rect), CGRectGetWidth(rect), CGRectGetHeight(rect)];
}

static NSString *PresenceName(Presence presence) {
    switch (presence) {
        case PresencePresent:
            return @"外屏推断为本机输入";
        case PresenceAway:
            return @"外屏推断已切走";
        default:
            return @"未判定";
    }
}

@implementation Watcher

static const NSInteger kSilentThreshold = 4;          // consecutive silent probes before "switched away"
static const NSInteger kSilentThresholdCold = 8;      // same while the state is unknown: monitors are slow to answer right after waking up
static const NSInteger kGuardScanEveryTicks = 2;      // while away: how often to look for windows that appeared meanwhile
static const NSInteger kHeartbeatEveryTicks = 60;     // one status line per minute so the log shows a timeline
static const NSInteger kRestoreAttempts = 30;     // how often windows that stayed behind are asked to come back (about a minute or two)

- (instancetype)init {
    if ((self = [super init])) {
        _interval = 1.0;
        _pointer = [[PointerGuard alloc] init];
        _policy = [[DisplayPolicy alloc] init];
        _engine = [[WindowEngine alloc] init];
        _stateLock = [[NSLock alloc] init];
        _tracker = [[PresenceTracker alloc] initWithArmed:NO];
        _records = [NSMutableArray array];
        _lastProbe = @"尚未探测";
    }
    return self;
}

#pragma mark State file

- (void)loadState {
    NSDictionary *state = GuardReadState(StateFilePath());
    if (state.count == 0) return;
    self.displayKey = state[@"displayKey"];
    self.layoutKey = state[@"layoutKey"];
    self.profileKey = state[@"profileKey"];
    self.profile = state[@"profile"];
    self.tracker = [[PresenceTracker alloc] initWithArmed:self.displayKey.length && ([state[@"armed"] boolValue] || self.calibrated)];
    self.layoutActive = [state[@"layoutActive"] boolValue];
    [self.records addObjectsFromArray:[WindowRecord recordsFromDictionaries:state[@"records"]]];
    if (self.layoutActive && self.records.count) LogLine(@"恢复了上次的窗口布局记录（%lu 个窗口）", (unsigned long)self.records.count);
}

- (void)saveState {
    if (self.dryRun) return;
    [NSFileManager.defaultManager createDirectoryAtPath:[StateFilePath() stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    NSDictionary *state = @{
        @"armed" : @(self.tracker.isArmed),
        @"displayKey" : self.displayKey ?: @"",
        @"layoutKey" : self.layoutKey ?: @"",
        @"profileKey" : self.profileKey ?: @"",
        @"profile" : self.profile ?: @{},
        @"layoutActive" : @(self.layoutActive),
        @"saved" : [NSDate date].description,
        @"records" : self.layoutActive ? [WindowRecord dictionariesFromRecords:self.records] : @[],
    };
    if (!GuardWriteState(state, StateFilePath())) LogLine(@"无法保存状态文件 %@", StateFilePath());
}

#pragma mark - Lookups

// Never act on a mirrored pair, a closed laptop, or an ambiguous multi-monitor setup.
- (BOOL)pairExternal:(Display **)outExternal builtIn:(Display **)outBuiltIn {
    NSArray<Display *> *active = Display.activeDisplays;
    if (active.count != 2 || active[0].builtIn == active[1].builtIn) return NO;
    Display *external = active[0].builtIn ? active[1] : active[0];
    Display *builtIn = active[0].builtIn ? active[0] : active[1];
    if (!PointerScreensValid(PointerPair(external, builtIn)) ||
        CGDisplayIsAsleep(builtIn.displayID) || CGDisplayIsAsleep(external.displayID) ||
        CGDisplayIsInMirrorSet(external.displayID) || CGDisplayIsInMirrorSet(builtIn.displayID)) return NO;
    *outExternal = external;
    *outBuiltIn = builtIn;
    return YES;
}

- (DDCSink *)sinkFor:(Display *)external {
    NSArray<DDCSink *> *sinks = DDCSink.externalSinks;
    for (DDCSink *candidate in sinks) {
        if (!candidate.edidReadable && sinks.count != 1) continue;
        if ([external matchesSink:candidate amongExternals:@[external]]) return candidate;
    }
    return nil;
}

- (BOOL)sessionLocked { return SessionUnavailable(); }

- (void)selectExternal:(Display *)external {
    NSString *key = external.identity;
    if ([self.displayKey isEqual:key]) return;
    [self.pointer stop];
    [self.policy reset];
    self.collecting = NO;
    self.learning = self.learningAway = nil;
    self.displayKey = key;
    self.tracker = [[PresenceTracker alloc] initWithArmed:self.calibrated];
    self.warnedUnarmed = NO;
}

- (BOOL)layoutMatches {
    return !self.layoutActive || !self.layoutKey.length || [self.layoutKey isEqual:self.displayKey];
}

- (BOOL)calibrated {
    return self.profile.count && [self.profileKey isEqual:self.displayKey];
}

#pragma mark Window operations (stateLock held)

// Returns the number of windows moved, or -1 when the windows could not even be listed.
- (NSInteger)moveWindowsFrom:(Display *)source to:(Display *)target reason:(NSString *)reason {
    if (!target) {
        LogLine(@"内置显示器没有点亮，窗口不迁移");
        return 0;
    }
    if (![self layoutMatches]) return -1;
    if (!self.engine.trusted) {
        if (self.warnedPermission) return -1;
        self.warnedPermission = YES;
        LogLine(self.dryRun ? @"[试运行] 没有辅助功能权限，列不出窗口；正式运行时会把外接显示器上的普通窗口移到内置显示器"
                            : @"没有辅助功能权限，窗口没有迁移：请运行 setup 并在「系统设置 → 隐私与安全性 → 辅助功能」里打开 DisplayGuard");
        return -1;
    }
    self.warnedPermission = NO;
    WindowOpReport report;
    NSArray<WindowRecord *> *moved = [self.engine relocateFrom:source to:target dryRun:self.dryRun report:&report];
    if (!self.dryRun) {
        [WindowRecord mergeMoves:moved into:self.records];
        if (moved.count) self.layoutKey = self.displayKey;
        self.layoutActive = self.records.count > 0;
        self.restorePending = NO;
        self.restoreAttempts = 0;
        if (moved.count) [self saveState];
    }
    // The periodic sweep while the monitor is away has nothing to say most of the time: a window that cannot be
    // moved is mentioned once in a while, not every two seconds.
    BOOL sweep = [reason isEqualToString:@"补迁新窗口"];
    BOOL failuresNew = sweep && report.moved == 0 && report.failed > 0 && NowMilliseconds() - self.sweepFailureLoggedMS > 60000;
    if (failuresNew) self.sweepFailureLoggedMS = NowMilliseconds();
    if (!(sweep && report.moved == 0 && !failuresNew)) {
        LogLine(@"%@：%@%ld 个窗口移到内置显示器（失败 %ld，最小化的未动 %ld，全屏的未动 %ld）", reason, self.dryRun ? @"[试运行] " : @"",
                (long)report.moved, (long)report.failed, (long)report.skippedMinimized, (long)report.skippedFullScreen);
    }
    if (report.unreachable > 0 && !sweep) LogLine(@"有 %ld 个应用没有应答，它们的窗口这次没有处理；显示器切走期间会再试", (long)report.unreachable);
    return report.moved;
}

- (void)restoreWindowsTo:(Display *)target reason:(NSString *)reason {
    if (!target) {
        LogLine(@"外接显示器不可用，窗口布局记录保留");
        return;
    }
    if (![self layoutMatches]) return;
    if (!self.engine.trusted) {
        LogLine(self.dryRun ? @"[试运行] 没有辅助功能权限，列不出窗口；正式运行时会把窗口移回外接显示器原来的位置"
                            : @"没有辅助功能权限，窗口没有移回：请运行 setup 并在「系统设置 → 隐私与安全性 → 辅助功能」里打开 DisplayGuard");
        if (!self.dryRun) return;
    }
    WindowOpReport report;
    self.restoreAttempts++;
    NSArray *pending = [self.engine restore:self.records to:target dryRun:self.dryRun report:&report];
    BOOL retry = [reason isEqualToString:@"重试移回"];
    BOOL giveUp = self.restoreAttempts >= kRestoreAttempts;
    // Retries repeat every few seconds; only the ones that change something are worth a line.
    if (!retry || report.moved > 0 || self.restoreAttempts <= 1 || giveUp) {
        LogLine(@"%@：%@%ld 个窗口回到外接显示器（失败 %ld）", reason, self.dryRun ? @"[试运行] " : @"", (long)report.moved, (long)report.failed);
    }
    if (!self.dryRun) {
        // Windows that stayed behind keep their records for another attempt; once the attempts are used up they are let go.
        if (giveUp && pending.count) LogLine(@"%ld 个窗口多次都没能移回，不再重试", (long)pending.count);
        self.records = giveUp ? [NSMutableArray array] : [pending mutableCopy];
        self.layoutActive = self.records.count > 0;
        self.restorePending = self.layoutActive;
        if (!self.layoutActive) self.layoutKey = nil;
        [self saveState];
    }
}

#pragma mark One poll

- (void)releasePointer {
    if (self.pointer.active) [self.pointer stop];
    self.collecting = NO;
}

- (void)applyEvidence:(InputEvidence)result external:(Display *)external builtIn:(Display *)builtIn {
    Presence before = self.tracker.presence;
    switch (result) {
        case InputMac:
            [self.tracker noteMacInput];
            break;
        case InputResponding:
            [self.tracker noteAnswering];
            break;
        case InputOther:
            // An explicit, user-calibrated non-Mac source is not a flaky bus.
            [self.tracker noteSilentWithThreshold:2];
            break;
        case InputSilent:
            [self.tracker noteSilentWithThreshold:before == PresenceUnknown ? kSilentThresholdCold : kSilentThreshold];
            break;
        case InputUnavailable:
            // Never count a local open failure as a valid response, or assume
            // that a disappeared channel constitutes a user-initiated switch.
            [self.tracker noteInconclusive];
            break;
    }
    Presence after = self.tracker.presence;
    self.tickCount++;
    if (before != after) {
        LogLine(@"%@（%@）", PresenceName(after), self.lastProbe);
        [self saveState];
        if (after == PresencePresent) self.warnedUnarmed = NO;
    } else if (after == PresenceUnknown && self.tracker.silentStreak >= kSilentThresholdCold && !self.warnedUnarmed) {
        self.warnedUnarmed = YES;
        LogLine(@"这块显示器从未应答，暂不自动迁移。可在菜单栏手动收回。");
    } else if (self.tickCount % kHeartbeatEveryTicks == 0) {
        LogLine(@"心跳 · %@ · %@ · 鼠标%@", self.lastProbe, PresenceName(after), self.pointer.status);
    }

    BOOL locked = [self sessionLocked];
    if (locked != self.screenLocked) {
        self.screenLocked = locked;
        LogLine(locked ? @"屏幕已锁定，暂停窗口和鼠标操作" : @"屏幕已解锁");
    }
    if (locked || self.paused || ![self layoutMatches]) {
        [self releasePointer];
        return;
    }

    BOOL collect = [self.policy useBuiltInFor:after];
    if (collect) {
        // Do this before AX, even if the external desktop contains zero movable windows.
        if (!self.dryRun) [self.pointer start:PointerPair(external, builtIn)];
        if ((!self.collecting || self.tickCount % kGuardScanEveryTicks == 0) &&
            (result != InputUnavailable || self.policy.manual)) {
            [self moveWindowsFrom:external to:builtIn reason:self.collecting ? @"补迁新窗口" : @"切走"];
        }
        self.collecting = YES;
    } else {
        [self releasePointer];
        if (((after == PresencePresent && result != InputUnavailable) || self.policy.released) && self.layoutActive && self.engine.trusted &&
            (!self.restorePending || self.tickCount % kGuardScanEveryTicks == 0)) {
            [self restoreWindowsTo:external reason:self.restorePending ? @"重试移回" : @"切回"];
        }
    }
}

- (void)tickLocked {
    if (self.paused) return;
    Display *external = nil, *builtIn = nil;
    if (![self pairExternal:&external builtIn:&builtIn]) {
        if (!self.displaysAsleep) LogLine(@"未检测到一内一外两块独立亮屏，放开鼠标并暂停迁移");
        self.displaysAsleep = YES;
        self.lastProbe = @"等待内置屏和单块扩展屏同时点亮";
        [self releasePointer];
        [self.policy reset];
        [self.tracker reset];
        // LG briefly disappears during an input switch. selectExternal: still
        // discards the first sample if a different display comes back.
        return;
    }
    self.displaysAsleep = NO;
    [self selectExternal:external];
    DDCSink *sink = [self sinkFor:external];
    NSString *details;
    InputEvidence result = ProbeInput(sink, self.calibrated ? self.profile : nil, external.modeKey, &details);
    self.lastProbe = details;
    [self applyEvidence:result external:external builtIn:builtIn];
}

- (NSString *)summary {
    if (self.paused) return @"已暂停自动迁移";
    if (self.screenLocked) return @"等待解锁";
    if (self.displaysAsleep) return self.lastProbe;
    if (![self layoutMatches]) return @"上次布局属于另一块外屏";
    if (!self.engine.trusted) return @"移动窗口需要辅助功能权限";
    if (self.policy.manual) return @"已手动收回 · 恢复外屏可解除";
    if (self.policy.released) return @"已手动恢复 · 等待本机输入";
    if (self.restorePending) return @"正在重试恢复窗口";
    if (!self.calibrated && self.tracker.presence == PresencePresent) return @"有应答 · 未确认输入源";
    if (self.calibrated && self.tracker.presence == PresenceUnknown) return @"等待校准值连续匹配";
    return PresenceName(self.tracker.presence);
}

- (void)refreshMenu {
    if (!self.menu) return;
    NSString *summary = [self summary], *pointer = self.pointer.status;
    BOOL paused = self.paused, trusted = self.engine.trusted;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.menu update:summary pointer:pointer paused:paused trusted:trusted];
    });
}

- (void)tick {
    [self.stateLock lock];
    @autoreleasepool {
        double started = [NSDate timeIntervalSinceReferenceDate];
        [self tickLocked];
        [self refreshMenu];
        self.probeMilliseconds += ([NSDate timeIntervalSinceReferenceDate] - started) * 1000.0;
    }
    [self.stateLock unlock];
}

#pragma mark Commands from the CLI

- (NSString *)statusText {
    return [NSString stringWithFormat:
             @"DisplayGuard %s · pid %d%@\n"
             @"辅助功能: %@\n"
             @"控制通道: %@\n"
             @"判定: %@\n"
             @"鼠标: %@\n"
             @"窗口布局: %@\n"
             @"自动迁移: %@\n",
             DISPLAYGUARD_VERSION, getpid(), self.dryRun ? @" · 试运行" : @"",
             self.engine.trusted ? @"已授权" : @"未授权（不能移动窗口）", self.lastProbe,
             self.summary, self.pointer.status,
             self.layoutActive ? [NSString stringWithFormat:@"已记录 %lu 个窗口的位置", (unsigned long)self.records.count] : @"无",
             self.paused ? @"已暂停" : @"开启"];
}

- (NSString *)calibrate:(NSString *)verb external:(Display *)external {
    if (self.dryRun) return @"试运行不会更改校准。\n";
    if ([verb isEqualToString:@"forget"]) {
        self.learning = self.learningAway = self.profile = nil;
        self.profileKey = nil;
        [self.tracker reset];
        [self saveState];
        return @"已清除校准，按显示器是否应答推断。\n";
    }
    if ([verb isEqualToString:@"learn-home"]) {
        self.learningAway = nil;
        self.learning = StableInputValues([self sinkFor:external], external.modeKey);
        self.learningStarted = [NSDate date];
        return self.learning.count ? @"已记住 Mac 输入。请把外屏切到另一台设备，再从内屏菜单栏选择第 2 步。\n" :
                                     @"读不到稳定的输入值。仍可按显示器是否应答推断，或手动收回。\n";
    }
    if (!self.learning.count || self.learningStarted.timeIntervalSinceNow < -300)
        return @"请先在外屏显示 Mac 时执行第 1 步，并在 5 分钟内完成校准。\n";
    BOOL back = [verb isEqualToString:@"learn-back"];
    if (back && !self.learningAway.count) return @"请先把外屏切到另一台设备，执行第 2 步。\n";
    if (!back) self.learningAway = nil;
    NSDictionary *sample = StableInputValues([self sinkFor:external], external.modeKey);
    if (!sample.count) return @"没有稳定读数。等画面稳定后再试，或使用菜单栏手动收回。\n";
    NSDictionary *profile = back ? VerifiedInputProfile(self.learning, self.learningAway, sample) :
                                   SelectInputProfile(self.learning, sample);
    if (!profile) return [NSString stringWithFormat:@"输入编号与画面时序无法稳定区分，保留原设置。可用菜单栏手动收回。\nMac  %@\n当前  %@\n",
                         InputSampleText(self.learning), InputSampleText(sample)];
    if (!back && profile[@"mode"]) {
        self.learningAway = sample;
        return @"发现画面时序不同。请切回 Mac，等画面稳定 5 秒后执行第 3 步复核。";
    }
    self.profile = profile;
    self.profileKey = self.displayKey;
    self.learning = self.learningAway = nil;
    // Completing calibration explicitly starts a new automatic cycle.
    [self.policy reset];
    self.tracker = [[PresenceTracker alloc] initWithArmed:YES];
    [self saveState];
    return [NSString stringWithFormat:@"已校准 0x%02X，Mac 输入值为 %@，另一台设备为 %@。\n",
            [profile[@"code"] intValue], profile[@"mac"], profile[@"other"]];
}

- (NSString *)handleCommand:(NSString *)command {
    NSString *verb = [command stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    if ([verb isEqualToString:@"status"] || [verb isEqualToString:@"ping"]) return self.statusText;
    if ([verb isEqualToString:@"toggle"]) verb = self.collecting || self.layoutActive ? @"restore" : @"move";
    if ([verb isEqualToString:@"pause"] || [verb isEqualToString:@"resume"]) {
        self.paused = [verb isEqualToString:@"pause"];
        [self releasePointer];
        [self.policy reset];
        [self.tracker reset];
        LogLine(self.paused ? @"自动迁移已暂停，鼠标已放开" : @"自动迁移已恢复");
        return self.paused ? @"已暂停自动迁移，鼠标可自由移动\n" : @"已恢复自动迁移\n";
    }
    if ([verb isEqualToString:@"restore"]) {
        // Release first: a missing AX grant, disconnected screen or empty layout
        // must never keep the user trapped inside one desktop.
        [self releasePointer];
        if (self.tracker.presence == PresencePresent) [self.policy reset];
        else [self.policy releaseUntilPresent];
        if (!self.layoutActive) return @"鼠标可自由移动，没有待恢复的窗口\n";
    }
    if ([self sessionLocked]) return @"屏幕处于锁定状态，解锁后再试。\n";
    Display *external = nil, *builtIn = nil;
    if (![self pairExternal:&external builtIn:&builtIn]) return @"需要点亮内置屏和一块扩展屏，镜像、合盖或多外屏时不迁移。\n";
    [self selectExternal:external];
    if ([verb isEqualToString:@"cursor"]) {
        return self.dryRun ? @"试运行不会移动鼠标\n" : [[self.pointer recall:PointerPair(external, builtIn)] stringByAppendingString:@"\n"];
    }
    if ([@[@"learn-home", @"learn-away", @"learn-back", @"forget"] containsObject:verb]) return [self calibrate:verb external:external];
    if (![self layoutMatches]) return @"布局属于另一块显示器，已保留，请接回原屏后再恢复。\n";
    if ([verb isEqualToString:@"move"]) {
        if (!self.dryRun) {
            if (self.paused) {
                [self.pointer recall:PointerPair(external, builtIn)];
            } else {
                [self.policy collect];
                [self.pointer start:PointerPair(external, builtIn)];
                self.collecting = YES;
            }
        }
        NSInteger moved = [self moveWindowsFrom:external to:builtIn reason:@"手动"];
        if (moved < 0) return [NSString stringWithFormat:@"没有辅助功能权限，窗口未迁移。鼠标%@。\n", self.pointer.status];
        return [NSString stringWithFormat:@"%@%ld 个窗口移到内置屏，鼠标%@。\n", self.dryRun ? @"[试运行] " : @"", (long)moved, self.pointer.status];
    }
    if ([verb isEqualToString:@"restore"]) {
        if (!self.engine.trusted) return @"鼠标已放开。没有辅助功能权限，窗口记录已保留。\n";
        self.restoreAttempts = 0;
        [self restoreWindowsTo:external reason:@"手动"];
        return self.restorePending ? [NSString stringWithFormat:@"鼠标已放开，还有 %ld 个窗口未恢复。\n", (long)self.records.count] : @"已恢复窗口布局，鼠标可自由移动\n";
    }
    if ([verb isEqualToString:@"list"]) {
        if (!self.engine.trusted) return @"没有辅助功能权限，列不出窗口\n";
        WindowOpReport report;
        NSArray<WindowRecord *> *records = [self.engine relocateFrom:external to:builtIn dryRun:YES report:&report];
        NSMutableString *text = [NSMutableString string];
        for (WindowRecord *record in records) {
            [text appendFormat:@"%@  “%@”  %@  →  %@\n", record.bundleIdentifier, record.title, RectText(record.savedFrame), RectText(record.movedFrame)];
        }
        [text appendFormat:@"move 会迁移 %ld 个窗口；最小化的 %ld 个和全屏的 %ld 个不动\n", (long)records.count, (long)report.skippedMinimized,
                         (long)report.skippedFullScreen];
        if (report.unreachable > 0) [text appendFormat:@"另有 %ld 个应用没有应答，它们的窗口没有计入\n", (long)report.unreachable];
        return text;
    }
    return @"可用命令：status, list, move, restore, toggle, cursor, pause, resume, learn-home, learn-away, forget\n";
}

- (void)handleCommandLocked:(NSString *)command reply:(void (^)(NSString *reply))reply {
    // An in-flight AX resize may last seconds. Do not wait for it to free the pointer.
    if ([command isEqualToString:@"pause"] || [command isEqualToString:@"restore"]) [self.pointer stop];
    [self.stateLock lock];
    @autoreleasepool {
        reply([self handleCommand:command]);
        [self refreshMenu];
    }
    [self.stateLock unlock];
}

#pragma mark Accessibility permission

// Asks once (system dialog) when setup requested it; the dialog can only be shown by the process that needs the permission.
- (void)requestPermissionOnce {
    BOOL trusted = self.engine.trusted;
    if (![NSFileManager.defaultManager fileExistsAtPath:PermissionRequestPath()]) return;
    if (trusted) {
        [NSFileManager.defaultManager removeItemAtPath:PermissionRequestPath() error:nil];
        return;
    }
    LogLine(@"请求辅助功能权限（系统设置 → 隐私与安全性 → 辅助功能 → DisplayGuard）");
    NSDictionary *options = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES};
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options);
    [NSFileManager.defaultManager removeItemAtPath:PermissionRequestPath() error:nil];
}

// When launchd started an untrusted watcher and the user grants the permission later, a fresh process is the
// reliable way to make it take effect: exit and let launchd start again.
- (void)startTrustWatchdog {
    if (self.engine.trusted || [NSProcessInfo.processInfo.environment[@"XPC_SERVICE_NAME"] length] == 0) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:600];
        while (!gStop && [deadline timeIntervalSinceNow] > 0) {
            sleep(2);
            if (self.engine.trusted) {
                LogLine(@"辅助功能权限已生效，重新启动后台进程");
                gStop = 1; // let any in-flight operation finish and the watcher release its socket
                return;
            }
        }
    });
}

#pragma mark Main loop

// Two real watchers would race each other moving the same windows, so a second one is refused.
- (BOOL)anotherWatcherIsRunning {
    return ControlSend(SocketPath(), @"ping", self.dryRun ? 2.0 : 15.0, NULL) != nil;
}

// Serves status / move / restore / pause / resume.
- (void)startControlChannel {
    __weak Watcher *weakSelf = self;
    self.controlServer = [[ControlServer alloc] initWithPath:SocketPath() handler:^NSString *(NSString *command) {
        __block NSString *reply = nil;
        [weakSelf handleCommandLocked:command reply:^(NSString *text) {
            reply = text;
        }];
        return reply ?: @"";
    }];
    NSString *failure = nil;
    if (![self.controlServer start:&failure]) LogLine(@"控制通道不可用（%@）：status / move / restore 命令将没有应答", failure);
}

- (int)runInMenuBar:(NSTimeInterval)duration {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    __weak Watcher *weakSelf = self;
    dispatch_queue_t commands = dispatch_queue_create("local.displayguard.menu", DISPATCH_QUEUE_SERIAL);
    self.menu = [[GuardMenu alloc] initWithHandler:^(NSString *verb) {
        if ([verb isEqualToString:@"pause"] || [verb isEqualToString:@"restore"]) [weakSelf.pointer stop];
        dispatch_async(commands, ^{
            [weakSelf handleCommandLocked:verb reply:^(NSString *message) {
                BOOL detailed = [verb isEqualToString:@"status"] || [verb hasPrefix:@"learn-"] ||
                                [verb isEqualToString:@"forget"] || [message containsString:@"权限"] ||
                                [message containsString:@"需要点亮"] || [message containsString:@"布局属于"];
                dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf.menu report:message detailed:detailed]; });
            }];
        });
    }];
    __block int result = 0;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            result = [self runWithDuration:duration];
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSApp stop:nil];
                [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint
                    modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
            });
        }
    });
    [NSApp run];
    return result;
}

// Returns the exit code: 0 normally, 3 when another watcher is already running (a dry run may continue
// next to it, but then without a command channel of its own).
- (int)runWithDuration:(NSTimeInterval)duration {
    signal(SIGINT, HandleSignal);
    signal(SIGTERM, HandleSignal);
    LogOpen(LogFilePath(), self.verbose);
    int lockFD = -1;
    if (!self.dryRun) {
        [NSFileManager.defaultManager createDirectoryAtPath:SupportDirectory() withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *path = [SupportDirectory() stringByAppendingPathComponent:@"watcher.lock"];
        lockFD = open(path.fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
        if (lockFD < 0 || flock(lockFD, LOCK_EX | LOCK_NB) != 0) {
            if (lockFD >= 0) close(lockFD);
            fputs("无法取得运行锁，已有服务运行或目录不可写。\n", stderr);
            return 3;
        }
    }
    BOOL shared = (self.dryRun && [NSFileManager.defaultManager fileExistsAtPath:SocketPath()]) || [self anotherWatcherIsRunning];
    if (shared && !self.dryRun) {
        fputs("DisplayGuard 已经在运行了，不要再启动第二个。\n", stdout);
        LogLine(@"已有另一个 DisplayGuard 在运行，本次不启动");
        close(lockFD);
        return 3;
    }
    [self loadState];
    LogLine(@"DisplayGuard %s 启动（pid %d）%@", DISPLAYGUARD_VERSION, getpid(), self.dryRun ? @"，试运行：不会移动窗口" : @"");
    if (!self.engine.trusted) LogLine(@"当前没有辅助功能权限：可以检测显示器，但不能移动窗口");
    if (shared) {
        LogLine(@"已有另一个 DisplayGuard 在运行：本次试运行不提供命令通道");
    } else {
        [self startControlChannel];
    }
    if (!self.dryRun) {
        [self requestPermissionOnce];
        [self startTrustWatchdog];
    }

    NSDate *deadline = duration > 0 ? [NSDate dateWithTimeIntervalSinceNow:duration] : nil;
    while (!gStop) {
        @autoreleasepool {
            NSDate *started = [NSDate date];
            [self tick];
            if (deadline && [deadline timeIntervalSinceNow] <= 0) break;
            // timeIntervalSinceNow is negative for a start time in the past.
            NSTimeInterval remaining = self.interval + [started timeIntervalSinceNow];
            if (deadline) remaining = MIN(remaining, [deadline timeIntervalSinceNow]);
            if (remaining > 0) [NSThread sleepForTimeInterval:remaining];
            if (deadline && [deadline timeIntervalSinceNow] <= 0) break;
        }
    }
    [self.controlServer stop];
    [self.pointer stop];
    if (lockFD >= 0) close(lockFD);
    LogLine(@"DisplayGuard 退出（共 %ld 次探测，平均每次 %.0f ms）", (long)self.tickCount, self.tickCount ? self.probeMilliseconds / self.tickCount : 0.0);
    return 0;
}

@end
