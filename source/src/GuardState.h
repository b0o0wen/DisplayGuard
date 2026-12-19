// Pure state of the guard: how probe results become a presence, and the list of moved windows.
@import Foundation;
@import CoreGraphics;

typedef NS_ENUM(NSInteger, Presence) {
    PresenceUnknown = 0,   // no usable evidence yet (just started, displays just woke, display changed)
    PresencePresent,       // evidence for the Mac input
    PresenceAway,          // sustained loss of replies, or a different calibrated input
};

// Turns DDC/CI probe results into a presence, with debouncing.
//
// Silence only counts once the monitor has answered at least once ("armed"). On a Mac where DDC/CI
// never worked at all that keeps the guard from mistaking a dead channel for a switched input.
@interface PresenceTracker : NSObject

@property (nonatomic, readonly) Presence presence;
@property (nonatomic, readonly) NSInteger silentStreak;
@property (nonatomic, readonly, getter=isArmed) BOOL armed;

- (instancetype)initWithArmed:(BOOL)armed;

// Drops the current evidence: the next probes decide again from scratch. Stays armed.
- (void)reset;

- (void)noteAnswering;
- (void)noteMacInput;
- (void)noteInconclusive;

// Moves to PresenceAway once `threshold` consecutive probes were silent.
- (void)noteSilentWithThreshold:(NSInteger)threshold;

@end

// Manual choices are transient and never reconstructed from a stale window count.
// An explicit release must work even while the monitor is still silent.
@interface DisplayPolicy : NSObject
@property (nonatomic, readonly) BOOL manual;
@property (nonatomic, readonly) BOOL released;
- (void)collect;
- (void)releaseUntilPresent;
- (void)reset;
- (BOOL)useBuiltInFor:(Presence)presence;
@end

// A window the engine moved off the external display, and where to put it back.
@interface WindowRecord : NSObject

@property (nonatomic) pid_t pid;
@property (nonatomic, copy) NSString *bundleIdentifier;   // may be empty
@property (nonatomic, copy) NSString *title;              // may be empty
@property (nonatomic, copy) NSString *subrole;
@property (nonatomic) CGRect savedFrame;                  // where it was on the external display
@property (nonatomic) CGRect movedFrame;                  // where the engine put it on the built-in display
@property (nonatomic, strong) id element;                 // AXUIElementRef while this process lives; never persisted

- (NSDictionary *)dictionary;
- (instancetype)initWithDictionary:(NSDictionary *)dictionary;

+ (NSArray<NSDictionary *> *)dictionariesFromRecords:(NSArray<WindowRecord *> *)records;
+ (NSArray<WindowRecord *> *)recordsFromDictionaries:(NSArray<NSDictionary *> *)dictionaries;
+ (void)mergeMoves:(NSArray<WindowRecord *> *)moves into:(NSMutableArray<WindowRecord *> *)records;

@end

#pragma mark State file (survives a restart of the watcher)

// The saved state; an empty dictionary when the file does not exist or is damaged.
NSDictionary *GuardReadState(NSString *path);

// Writes the state atomically. NO when the file could not be written.
BOOL GuardWriteState(NSDictionary *state, NSString *path);

// Text describing a saved state, for logs.
NSString *GuardDescribeState(NSDictionary *state);
