@import AppKit;
@import ApplicationServices;

#import "Control.h"
#import "DDC.h"
#import "Displays.h"
#import "GuardState.h"
#import "Install.h"
#import "Log.h"
#import "WindowEngine.h"
#import "Pointer.h"
#import "MenuBar.h"
#import "InputSource.h"
// The background process: polls the monitor over DDC/CI and keeps the windows where the user can see them.
@interface Watcher : NSObject

@property (nonatomic) NSTimeInterval interval;
@property (nonatomic) BOOL dryRun;
@property (nonatomic) BOOL verbose;
@property (nonatomic, strong) PointerGuard *pointer;
@property (nonatomic, strong) DisplayPolicy *policy;
@property (nonatomic, strong) GuardMenu *menu;
@property (nonatomic, copy) NSString *displayKey;
@property (nonatomic, copy) NSString *layoutKey;
@property (nonatomic, copy) NSString *profileKey;
@property (nonatomic, copy) NSDictionary *profile;
@property (nonatomic, copy) NSDictionary *learning;
@property (nonatomic, copy) NSDictionary *learningAway;
@property (nonatomic, strong) NSDate *learningStarted;
@property (nonatomic) BOOL collecting;
@property (nonatomic) BOOL warnedPermission;
@property (nonatomic, strong) WindowEngine *engine;
@property (nonatomic, strong) ControlServer *controlServer;
@property (nonatomic, strong) NSLock *stateLock;       // serializes the probe and control queues
@property (nonatomic, strong) PresenceTracker *tracker;
@property (nonatomic, strong) NSMutableArray<WindowRecord *> *records;
@property (nonatomic) BOOL layoutActive;               // records hold windows that are currently on the built-in display
@property (nonatomic) BOOL displaysAsleep;
@property (nonatomic) BOOL paused;
@property (nonatomic) NSInteger tickCount;
@property (nonatomic) double probeMilliseconds;   // time spent inside probes, summed
@property (nonatomic) BOOL warnedUnarmed;
@property (nonatomic) NSInteger restoreAttempts;   // how many times the windows behind were asked to come back
@property (nonatomic) BOOL restorePending;        // a restore left windows behind: ask again on later probes
@property (nonatomic) BOOL screenLocked;          // last observed lock state of the screen
@property (nonatomic) double sweepFailureLoggedMS;   // when a sweep last reported a window it could not move
@property (nonatomic, copy) NSString *lastProbe;

- (void)tick;
- (BOOL)sessionLocked;
- (BOOL)pairExternal:(Display **)external builtIn:(Display **)builtIn;
- (DDCSink *)sinkFor:(Display *)external;
- (NSString *)handleCommand:(NSString *)command;
- (int)runWithDuration:(NSTimeInterval)duration;
- (int)runInMenuBar:(NSTimeInterval)duration;

@end
