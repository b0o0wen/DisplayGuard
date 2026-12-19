// DisplayGuard command-line entry point and read-only diagnostics.
#import "Watcher.h"

int RunSelfTests(void);

#pragma mark - doctor

static NSString *Doctor(void) {
    NSMutableString *text = [NSMutableString string];
    NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
    [text appendFormat:@"系统: macOS %ld.%ld.%ld (%@)\n", (long)os.majorVersion, (long)os.minorVersion, (long)os.patchVersion,
#if defined(__arm64__)
                      @"Apple Silicon"];
#else
                      @"Intel"];
#endif
    NSArray<Display *> *displays = Display.activeDisplays;
    BOOL awake = displays.count > 0;
    if (!awake) displays = Display.onlineDisplays;
    if (displays.count == 0) [text appendString:@"显示器: 没有连接\n"];
    for (Display *display in displays) {
        [text appendFormat:@"显示器: %u %@ %@%@\n", display.displayID, display.builtIn ? @"内置" : @"外接",
                          NSStringFromRect(NSRectFromCGRect(display.bounds)), awake ? @"" : @"，睡眠中"];
    }
    NSArray<DDCSink *> *sinks = DDCSink.externalSinks;
    if (sinks.count == 0) [text appendString:@"显示器控制通道: 没有找到外接显示器\n"];
    for (DDCSink *sink in sinks) {
        NSString *name = sink.edidReadable ? [NSString stringWithFormat:@"“%@”", sink.productName] : @"（EDID 读不到）";
        BOOL opened = [sink open];
        DDCReadResult luminance = opened ? [sink readVCP:0x10 attempts:3] : (DDCReadResult){0};
        NSString *answer = !opened ? @"打不开通道" : (luminance.status == DDCReadOK
                                                        ? [NSString stringWithFormat:@"有应答（亮度 %d/%d，%.0f ms）", luminance.current, luminance.maximum, luminance.elapsedMS]
                                                        : @"无应答");
        [text appendFormat:@"显示器控制通道: %@ %@ → %@\n", name, sink.viaHDMIBridge ? @"，经 HDMI 桥接芯片" : @"", answer];
    }
    [text appendFormat:@"登录自启: %@\n", InstallIsInstalled() ? @"已安装" : @"未安装（运行 setup 安装）"];

    NSString *failure = nil;
    NSString *status = ControlSend(SocketPath(), @"status", 5.0, &failure);
    if (status.length) {
        [text appendFormat:@"后台进程:\n%@", status];
        if ([status containsString:@"未授权"]) {
            [text appendString:@"提示: 开关已经打开却仍显示未授权，通常是列表里留着旧版本的授权记录。"
                              "请在辅助功能列表中移除旧的 DisplayGuard，再添加 ~/Applications/DisplayGuard.app。\n"];
        }
    } else {
        [text appendFormat:@"后台进程: 没有运行（%@）\n", failure ?: @""];
    }
    return text;
}

#pragma mark - Read-only preflight

static NSDictionary *Sample(Watcher *watcher, NSString **displayKey) {
    Display *external = nil, *internal = nil;
    if ([watcher sessionLocked] || ![watcher pairExternal:&external builtIn:&internal] ||
        (*displayKey && ![*displayKey isEqual:external.identity])) {
        puts("请保持开盖、解锁和一块相同的扩展屏。画面稳定后重试。");
        return nil;
    }
    NSString *key = external.identity;
    NSString *mode = external.modeKey;
    NSDictionary *values = StableInputValues([watcher sinkFor:external], mode);
    if (![watcher pairExternal:&external builtIn:&internal] || ![key isEqual:external.identity] ||
        (mode && ![mode isEqual:external.modeKey])) {
        puts("采样过程中显示器配置有变化，已放弃本次读数。");
        return nil;
    }
    *displayKey = key;
    puts(InputSampleText(values).UTF8String);
    if (!values.count) puts("读不到稳定值。请检查显示器的 DDC/CI 开关。");
    return values.count ? values : nil;
}

static BOOL Confirm(const char *prompt) {
    printf("\n%s\n按回车继续，输入 q 再回车取消  ", prompt);
    fflush(stdout);
    char line[32] = {0};
    return fgets(line, sizeof(line), stdin) && line[0] == '\n';
}

static NSDictionary *CalibrateSetup(void) {
    Watcher *watcher = [Watcher new];
    NSString *display = nil;
    puts("先验证显示器能否区分两个输入。验证期间不安装、不更改授权。");
    if (!Confirm("1/3  请把这个终端窗口放在内置屏。让外屏显示 Mac，如已收回，请先在菜单栏点「恢复外屏布局」。")) return nil;
    if ([GuardReadState(StateFilePath())[@"layoutActive"] boolValue]) {
        puts("还有待恢复的窗口。请先恢复布局，稍后再试。");
        return nil;
    }
    NSDictionary *home = Sample(watcher, &display);
    if (!home || !Confirm("2/3  把外屏切到另一台设备。等画面稳定 5 秒再继续。")) return nil;
    NSDictionary *away = Sample(watcher, &display);
    if (!away) {
        puts("请把外屏切回 Mac。");
        return nil;
    }
    if (!Confirm("3/3  把外屏切回 Mac。等画面稳定 5 秒再继续。")) return nil;
    NSDictionary *back = Sample(watcher, &display);
    NSDictionary *profile = VerifiedInputProfile(home, away, back);
    if (!profile) {
        puts("未找到在切走时改变、切回时恢复的稳定读数。保留原版，请使用菜单栏手动收回和恢复。");
        return nil;
    }
    printf("已验证 0x%02X，Mac 为 %d，另一台设备为 %d。\n", [profile[@"code"] intValue],
           [profile[@"mac"] intValue], [profile[@"other"] intValue]);
    if (!Confirm("是否安装 DisplayGuard " DISPLAYGUARD_VERSION " 并保存校准？旧版会先备份。安装后请重新打开 DisplayGuard 的辅助功能权限。")) return nil;
    return @{@"display":display, @"profile":profile};
}

#pragma mark - main

static void Usage(void) {
    fputs(
        "DisplayGuard " DISPLAYGUARD_VERSION "：外屏切走后收回窗口与鼠标，切回后恢复窗口。\n"
        "\n"
        "用法: DisplayGuard <命令>\n"
        "\n"
        "  setup           安装到 ~/Applications 并设为登录自启（会请求辅助功能权限）\n"
        "    --calibrate   先实测一次切走与切回，验证通过并确认后才安装\n"
        "  sample          只读取当前输入编号和时序，不安装或操作窗口\n"
        "  uninstall       停止后台进程并取消登录自启（--purge 连应用、布局记录和日志一起删除）\n"
        "  doctor          检查环境、显示器控制通道、权限和后台进程状态\n"
        "  status          显示后台进程当前的状态\n"
        "  list            预演 move：列出会被迁移的窗口，不动任何窗口\n"
        "  move            现在就把外接屏上的窗口和鼠标收回内置屏\n"
        "  restore         放开鼠标，把窗口移回原位\n"
        "  toggle          收回或恢复，可绑到快捷指令\n"
        "  cursor          只找回鼠标一次，不改变窗口或自动状态\n"
        "  learn-home / learn-away / learn-back / forget   校准 Mac / 其他输入 / 复核时序 / 清除校准\n"
        "  pause/resume    暂停/恢复自动迁移\n"
        "  watch [选项]    在前台运行检测循环（登录自启用的就是它）\n"
        "                    --menu           显示菜单栏操作入口\n"
        "                    --dry-run        只检测、只打日志，不移动窗口和鼠标\n"
        "                    --duration <秒>  运行一段时间后退出\n"
        "                    --interval <毫秒> 探测间隔，默认 1000\n"
        "  selftest        运行内置自检\n",
        stdout);
}

int main(int argc, const char *argv[]) {
    (void)argv;
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
        NSString *command = argc > 1 ? arguments[1] : @"help";
        NSArray<NSString *> *options = arguments.count > 2 ? [arguments subarrayWithRange:NSMakeRange(2, arguments.count - 2)] : @[];

        if ([command isEqualToString:@"help"] || [command isEqualToString:@"--help"] || [command isEqualToString:@"-h"]) {
            Usage();
            return 0;
        }
        if ([command isEqualToString:@"selftest"]) return RunSelfTests() == 0 ? 0 : 1;
        if ([command isEqualToString:@"doctor"]) {
            fputs([[Doctor() stringByAppendingString:@"\n"] UTF8String], stdout);
            return 0;
        }
        if ([command isEqualToString:@"sample"]) {
            NSString *display = nil;
            return Sample([Watcher new], &display) ? 0 : 1;
        }
        if ([command isEqualToString:@"setup"] || [command isEqualToString:@"uninstall"]) {
            NSString *notes = nil;
            NSDictionary *calibration = nil;
            if ([command isEqualToString:@"setup"] && [options containsObject:@"--calibrate"]) {
                calibration = CalibrateSetup();
                if (!calibration) {
                    puts("未安装，未更改 DisplayGuard 或其权限。");
                    return 2;
                }
            }
            BOOL ok = [command isEqualToString:@"setup"]
                          ? InstallSetup(![options containsObject:@"--no-open"], ![options containsObject:@"--no-prompt"], calibration, &notes)
                          : InstallUninstall([options containsObject:@"--purge"], &notes);
            fputs([[notes ?: @"" stringByAppendingString:@"\n"] UTF8String], stdout);
            return ok ? 0 : 1;
        }
        if ([command isEqualToString:@"watch"]) {
            Watcher *watcher = [[Watcher alloc] init];
            BOOL menu = NO;
            NSTimeInterval duration = 0;
            for (NSUInteger i = 0; i < options.count; i++) {
                if ([options[i] isEqualToString:@"--menu"]) {
                    menu = YES;
                } else if ([options[i] isEqualToString:@"--dry-run"]) {
                    watcher.dryRun = YES;
                } else if ([options[i] isEqualToString:@"--verbose"]) {
                    watcher.verbose = YES;
                } else if ([options[i] isEqualToString:@"--duration"] && i + 1 < options.count) {
                    duration = [options[++i] doubleValue];
                } else if ([options[i] isEqualToString:@"--interval"] && i + 1 < options.count) {
                    watcher.interval = MAX([options[++i] doubleValue] / 1000.0, 0.2);
                } else {
                    Usage();
                    return 1;
                }
            }
            return menu ? [watcher runInMenuBar:duration] : [watcher runWithDuration:duration];
        }
        if ([@[@"status", @"list", @"move", @"restore", @"toggle", @"cursor", @"pause", @"resume", @"learn-home", @"learn-away", @"learn-back", @"forget"] containsObject:command]) {
            NSString *failure = nil;
            NSString *reply = ControlSend(SocketPath(), command, 30.0, &failure);
            if (!reply) {
                fputs([[NSString stringWithFormat:@"后台进程没有应答：%@。先运行 setup 安装并启动。\n", failure ?: @""] UTF8String], stdout);
                return 1;
            }
            fputs(reply.UTF8String, stdout);
            return 0;
        }
        Usage();
        return 1;
    }
}
