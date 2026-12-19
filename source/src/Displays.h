// Displays macOS is currently driving. All frames use CoreGraphics coordinates (origin top-left of the main display).
@import Foundation;
@import CoreGraphics;

@class DDCSink;

@interface Display : NSObject

@property (nonatomic, readonly) CGDirectDisplayID displayID;
@property (nonatomic, readonly) BOOL builtIn;
@property (nonatomic, readonly, copy) NSString *identity;
// Stable across reconnects. Timing fingerprints must never follow a change of mode.
@property (nonatomic, readonly, copy) NSString *modeKey;
@property (nonatomic, readonly) CGRect bounds;         // whole display
@property (nonatomic, readonly) CGRect visibleBounds;  // without menu bar and Dock

// Displays that are on right now; empty while the displays are asleep or the session has no screens.
+ (NSArray<Display *> *)activeDisplays;

// Displays that are connected, asleep ones included; empty when the session has no screens.
+ (NSArray<Display *> *)onlineDisplays;

- (instancetype)initWithDisplayID:(CGDirectDisplayID)displayID;

// The display showing the sink's EDID (vendor, product, serial). Falls back to the only non-built-in
// display when the EDID could not be read. nil when macOS is not driving that sink.
- (BOOL)matchesSink:(DDCSink *)sink amongExternals:(NSArray<Display *> *)externals;

- (BOOL)containsPoint:(CGPoint)point;

// Whether a window frame belongs to this display: its top-left corner is on it, or more than half of its area is.
- (BOOL)hostsFrame:(CGRect)frame;

// The frame moved inside the receiver's visible area and shrunk to fit it.
- (CGRect)clampedFrame:(CGRect)frame;

@end

// The frame moved inside `visible` and shrunk to fit it (pure function, unit tested).
CGRect DisplayClampFrame(CGRect frame, CGRect visible);

// Maps a window frame from one display to another: a window that fills the source fills the target,
// any other window keeps its size (shrunk only when too big) and its relative position.
CGRect DisplayRemapFrame(CGRect window, CGRect source, CGRect targetVisible);
