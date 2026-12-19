// Tiny line-based control channel over a Unix domain socket: the CLI sends a command, the watcher answers.
@import Foundation;

// Serves `path` on a serial queue. handler receives one command line and returns the reply (may be multi-line).
@interface ControlServer : NSObject

- (instancetype)initWithPath:(NSString *)path handler:(NSString *(^)(NSString *command))handler;

// NO when the socket cannot be created (path too long, directory missing, already served by another process).
- (BOOL)start:(NSString **)failure;

- (void)stop;

@end

// Sends one command to the watcher and returns its reply. nil when the watcher is not running or does not answer in time;
// `failure` then says why.
NSString *ControlSend(NSString *path, NSString *command, NSTimeInterval timeout, NSString **failure);
