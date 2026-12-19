#import "MenuBar.h"
#import "Install.h"

@implementation GuardMenu {
    NSStatusItem *_item;
    NSMenuItem *_summary, *_pointer, *_pause, *_settings;
    void (^_handler)(NSString *);
}

- (NSMenuItem *)add:(NSString *)label command:(NSString *)command to:(NSMenu *)menu {
    NSMenuItem *item = [menu addItemWithTitle:label action:command ? @selector(chosen:) : NULL keyEquivalent:@""];
    item.target = self;
    item.representedObject = command;
    return item;
}

- (instancetype)initWithHandler:(void (^)(NSString *verb))handler {
    if ((self = [super init])) {
        _handler = [handler copy];
        _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
        NSImage *icon = [NSImage imageWithSystemSymbolName:@"display" accessibilityDescription:@"DisplayGuard"];
        if (icon) _item.button.image = icon;
        else _item.button.title = @"DG";
        _item.button.toolTip = @"DisplayGuard " DISPLAYGUARD_VERSION;
        NSMenu *menu = [[NSMenu alloc] initWithTitle:@"DisplayGuard"];
        _summary = [self add:@"正在检测外屏…" command:nil to:menu];
        _pointer = [self add:@"鼠标可自由移动" command:nil to:menu];
        [menu addItem:NSMenuItem.separatorItem];
        [self add:@"收回窗口和鼠标" command:@"move" to:menu];
        [self add:@"恢复外屏布局" command:@"restore" to:menu];
        [self add:@"只找回鼠标" command:@"cursor" to:menu];
        [menu addItem:NSMenuItem.separatorItem];
        _pause = [self add:@"暂停自动迁移" command:@"pause" to:menu];
        NSMenuItem *calibrate = [self add:@"校准输入源" command:nil to:menu];
        NSMenu *sub = [[NSMenu alloc] initWithTitle:@"校准输入源"];
        [self add:@"1. 正在显示 Mac，记住当前值" command:@"learn-home" to:sub];
        [self add:@"2. 已切到其他设备，比较当前值" command:@"learn-away" to:sub];
        [self add:@"3. 按提示切回 Mac，复核画面时序" command:@"learn-back" to:sub];
        [sub addItem:NSMenuItem.separatorItem];
        [self add:@"清除校准" command:@"forget" to:sub];
        calibrate.submenu = sub;
        _settings = [self add:@"打开辅助功能设置…" command:@"settings" to:menu];
        [self add:@"查看运行状态…" command:@"status" to:menu];
        _item.menu = menu;
    }
    return self;
}

- (void)chosen:(NSMenuItem *)sender {
    NSString *verb = sender.representedObject;
    if ([verb isEqualToString:@"settings"]) {
        [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
        return;
    }
    if ([verb isEqualToString:@"move"] || [verb isEqualToString:@"restore"]) _summary.title = @"正在整理窗口…";
    _handler(verb);
}

- (void)update:(NSString *)summary pointer:(NSString *)pointer paused:(BOOL)paused trusted:(BOOL)trusted {
    _summary.title = summary;
    _pointer.title = [@"鼠标 · " stringByAppendingString:pointer];
    _pause.title = paused ? @"恢复自动迁移" : @"暂停自动迁移并放开鼠标";
    _pause.representedObject = paused ? @"resume" : @"pause";
    _settings.hidden = trusted;
    _item.button.toolTip = [NSString stringWithFormat:@"DisplayGuard · %@ · %@", summary, pointer];
}

- (void)report:(NSString *)message detailed:(BOOL)detailed {
    if (!detailed) { _item.button.toolTip = message; return; }
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"DisplayGuard " DISPLAYGUARD_VERSION;
    alert.informativeText = message;
    [alert addButtonWithTitle:@"好"];
    [NSApp activateIgnoringOtherApps:YES];
    [alert runModal];
}
@end
