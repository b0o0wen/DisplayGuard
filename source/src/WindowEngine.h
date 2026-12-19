// Moves other apps' windows between displays through the Accessibility API.
//
// Needs the "Accessibility" privacy permission for this process; without it every call fails and
// `trusted` reads NO. Full-screen windows cannot be repositioned (macOS pins them to their Space),
// so they are left where they are by default.
@import Foundation;
@import CoreGraphics;

@class Display;
@class WindowRecord;

typedef struct {
    NSInteger moved;              // windows relocated (dry run: windows that would be)
    NSInteger failed;             // windows that could not be moved, or no longer exist
    NSInteger skippedMinimized;   // on the source display, left alone
    NSInteger skippedFullScreen;  // on the source display, left alone
    NSInteger unreadable;         // frame or role could not be read
    NSInteger unreachable;        // apps that did not answer at all; their windows were not even looked at
} WindowOpReport;

@interface WindowEngine : NSObject

@property (nonatomic, readonly, getter=isTrusted) BOOL trusted;
@property (nonatomic) BOOL skipFullScreen;   // default YES

// Moves every normal window that is on `source` to `target` and returns records for the windows moved.
- (NSArray<WindowRecord *> *)relocateFrom:(Display *)source to:(Display *)target dryRun:(BOOL)dryRun report:(WindowOpReport *)report;

// Puts each record's window back to its saved frame (clamped to `target`). Returns the records that could not be restored.
- (NSArray<WindowRecord *> *)restore:(NSArray<WindowRecord *> *)records to:(Display *)target dryRun:(BOOL)dryRun report:(WindowOpReport *)report;

@end
