@import Foundation;

#import "GuardState.h"

static NSArray<NSNumber *> *RectArray(CGRect rect) {
    return @[@(CGRectGetMinX(rect)), @(CGRectGetMinY(rect)), @(CGRectGetWidth(rect)), @(CGRectGetHeight(rect))];
}

static CGRect RectFromArray(NSArray *array) {
    if (array.count != 4) return CGRectZero;
    return CGRectMake([array[0] doubleValue], [array[1] doubleValue], [array[2] doubleValue], [array[3] doubleValue]);
}

@implementation PresenceTracker {
    NSInteger _answers;
    NSInteger _missing;
}

- (instancetype)initWithArmed:(BOOL)armed {
    if ((self = [super init])) {
        _armed = armed;
    }
    return self;
}

- (void)reset {
    _presence = PresenceUnknown;
    _silentStreak = 0;
    _answers = 0;
    _missing = 0;
}

- (void)noteAnswering {
    if (_presence == PresenceUnknown) _presence = PresencePresent;
    [self noteMacInput];
}

- (void)noteMacInput {
    _missing = 0;
    _armed = YES;
    _silentStreak = 0;
    if (_presence != PresencePresent && ++_answers < 2) return;
    _presence = PresencePresent;
}

- (void)noteInconclusive {
    _answers = _silentStreak = 0;
    // Let one dropped transfer interrupt the vote, without releasing a held cursor.
    // A sustained failure releases it, never sending windows to an unknown screen.
    if (++_missing >= 4) [self reset];
}

- (void)noteSilentWithThreshold:(NSInteger)threshold {
    _missing = 0;
    _answers = 0;
    _silentStreak++;
    if (_armed && _silentStreak >= MAX(threshold, 1)) _presence = PresenceAway;
}

@end

@implementation DisplayPolicy
- (void)collect { _manual = YES; _released = NO; }
- (void)releaseUntilPresent { _manual = NO; _released = YES; }
- (void)reset { _manual = NO; _released = NO; }
- (BOOL)useBuiltInFor:(Presence)presence {
    if (presence == PresenceAway) _manual = NO; // actual switch owns the next automatic return
    if (presence == PresencePresent) _released = NO;
    return _manual || (presence == PresenceAway && !_released);
}
@end

@implementation WindowRecord

- (instancetype)init {
    if ((self = [super init])) {
        _bundleIdentifier = @"";
        _title = @"";
        _subrole = @"";
    }
    return self;
}

- (NSDictionary *)dictionary {
    return @{
        @"pid" : @(_pid),
        @"bundle" : _bundleIdentifier,
        @"title" : _title,
        @"subrole" : _subrole,
        @"saved" : RectArray(_savedFrame),
        @"moved" : RectArray(_movedFrame),
    };
}

- (instancetype)initWithDictionary:(NSDictionary *)dictionary {
    if ((self = [self init])) {
        _pid = (pid_t)[dictionary[@"pid"] intValue];
        _bundleIdentifier = [dictionary[@"bundle"] copy] ?: @"";
        _title = [dictionary[@"title"] copy] ?: @"";
        _subrole = [dictionary[@"subrole"] copy] ?: @"";
        _savedFrame = RectFromArray(dictionary[@"saved"]);
        _movedFrame = RectFromArray(dictionary[@"moved"]);
    }
    return self;
}

+ (NSArray<NSDictionary *> *)dictionariesFromRecords:(NSArray<WindowRecord *> *)records {
    NSMutableArray *dictionaries = [NSMutableArray array];
    for (WindowRecord *record in records) [dictionaries addObject:record.dictionary];
    return dictionaries;
}

+ (NSArray<WindowRecord *> *)recordsFromDictionaries:(NSArray<NSDictionary *> *)dictionaries {
    NSMutableArray *records = [NSMutableArray array];
    for (NSDictionary *dictionary in dictionaries) {
        if ([dictionary isKindOfClass:NSDictionary.class]) [records addObject:[[WindowRecord alloc] initWithDictionary:dictionary]];
    }
    return records;
}

+ (void)mergeMoves:(NSArray<WindowRecord *> *)moves into:(NSMutableArray<WindowRecord *> *)records {
    for (WindowRecord *move in moves) {
        WindowRecord *original = nil;
        for (WindowRecord *old in records) {
            if (old.pid == move.pid && move.element && [old.element isEqual:move.element]) {
                original = old;
                break;
            }
        }
        if (original) {
            original.movedFrame = move.movedFrame;
            original.title = move.title;
        } else {
            [records addObject:move];
        }
    }
}

NSDictionary *GuardReadState(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return @{};
    id state = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [state isKindOfClass:NSDictionary.class] ? state : @{};
}

BOOL GuardWriteState(NSDictionary *state, NSString *path) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:state options:NSJSONWritingPrettyPrinted error:nil];
    if (!data || ![data writeToFile:path atomically:YES]) return NO;
    return [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions:@0600} ofItemAtPath:path error:nil];
}

NSString *GuardDescribeState(NSDictionary *state) {
    return [NSString stringWithFormat:@"armed=%d layoutActive=%d records=%lu", [state[@"armed"] boolValue], [state[@"layoutActive"] boolValue],
                                      (unsigned long)[state[@"records"] count]];
}

@end
