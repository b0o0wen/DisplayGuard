@import AppKit;

@interface GuardMenu : NSObject
- (instancetype)initWithHandler:(void (^)(NSString *verb))handler;
- (void)update:(NSString *)summary pointer:(NSString *)pointer paused:(BOOL)paused trusted:(BOOL)trusted;
- (void)report:(NSString *)message detailed:(BOOL)detailed;
@end
