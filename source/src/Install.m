@import AppKit;

#import "Control.h"
#import "Install.h"

#include <CommonCrypto/CommonDigest.h>
#include <sys/file.h>
#include <fcntl.h>
#import "GuardState.h"

static NSString *const kExecutableRelativePath = @"Contents/MacOS/DisplayGuard";

// Tests point DISPLAYGUARD_DATA_DIR at a scratch folder so a trial run leaves the user's Library alone.
// The login item does not set it, so normal runs always use the default locations.
static NSString *DataDirectoryOverride(void) {
    NSString *path = NSProcessInfo.processInfo.environment[@"DISPLAYGUARD_DATA_DIR"];
    return path.length ? path.stringByStandardizingPath : nil;
}

NSString *SupportDirectory(void) {
    NSString *override = DataDirectoryOverride();
    return override ?: [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/DisplayGuard"];
}

NSString *StateFilePath(void) {
    return [SupportDirectory() stringByAppendingPathComponent:@"state.json"];
}

// A Unix socket name is limited to 103 bytes; a long user name can push the preferred location past that,
// in which case the per-user temp folder (always short and private) is used.
NSString *SocketPath(void) {
    NSString *preferred = [SupportDirectory() stringByAppendingPathComponent:@"control.sock"];
    if (strlen(preferred.fileSystemRepresentation) < 104) return preferred;
    return [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"displayguard-%d.sock", getuid()]];
}

NSString *LogFilePath(void) {
    NSString *override = DataDirectoryOverride();
    return override ? [override stringByAppendingPathComponent:@"displayguard.log"]
                    : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/DisplayGuard/displayguard.log"];
}

NSString *PermissionRequestPath(void) {
    return [SupportDirectory() stringByAppendingPathComponent:@"request-accessibility"];
}

NSString *LaunchAgentLabel(void) {
    return @"local.displayguard.watch";
}

NSString *LaunchAgentPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"Library/LaunchAgents/%@.plist", LaunchAgentLabel()]];
}

NSString *InstalledAppBundlePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Applications/DisplayGuard.app"];
}

static NSString *RunTool(NSString *tool, NSArray<NSString *> *arguments, int *status) {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:tool];
    task.arguments = arguments;
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        if (status) *status = -1;
        return error.localizedDescription;
    }
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (status) *status = task.terminationStatus;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
}

BOOL InstallIsInstalled(void) {
    return [NSFileManager.defaultManager fileExistsAtPath:LaunchAgentPath()];
}

// Prepare and verify a complete replacement before touching the current app.
// Keep an archive, not a second registered app with the same bundle identifier.
static BOOL StageUpgrade(NSString *source, NSString *target, NSString **notes) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *parent = target.stringByDeletingLastPathComponent;
    BOOL exists = [files fileExistsAtPath:target];
    if (exists && ![[NSBundle bundleWithPath:target].bundleIdentifier isEqualToString:@"local.displayguard"]) {
        *notes = @"目标位置不是 DisplayGuard，已取消安装。";
        return NO;
    }
    NSError *error = nil;
    if (![files createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:&error]) {
        *notes = error.localizedDescription;
        return NO;
    }
    NSString *staged = [parent stringByAppendingPathComponent:[NSString stringWithFormat:@".DG-%@.app", NSUUID.UUID.UUIDString]];
    if (![files copyItemAtPath:source toPath:staged error:&error]) {
        *notes = error.localizedDescription;
        return NO;
    }
    int status = -1;
    RunTool(@"/usr/bin/codesign", @[@"--verify", @"--strict", staged], &status);
    if (status != 0) {
        [files removeItemAtPath:staged error:nil];
        *notes = @"新应用签名校验失败，未更改原应用。";
        return NO;
    }
    if (exists) {
        NSString *backups = [SupportDirectory() stringByAppendingPathComponent:@"Backups"];
        [files createDirectoryAtPath:backups withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *archive = [backups stringByAppendingPathComponent:[NSString stringWithFormat:@"DisplayGuard-%lld.zip", (long long)NSDate.date.timeIntervalSince1970]];
        RunTool(@"/usr/bin/ditto", @[@"-c", @"-k", @"--keepParent", target, archive], &status);
        if (status != 0) {
            [files removeItemAtPath:staged error:nil];
            *notes = @"备份旧版本失败，原应用未改动。";
            return NO;
        }
        BOOL ok = [files replaceItemAtURL:[NSURL fileURLWithPath:target] withItemAtURL:[NSURL fileURLWithPath:staged]
                             backupItemName:nil options:NSFileManagerItemReplacementUsingNewMetadataOnly resultingItemURL:nil error:&error];
        if (ok) return YES;
    } else if ([files moveItemAtPath:staged toPath:target error:&error]) {
        return YES;
    }
    [files removeItemAtPath:staged error:nil];
    *notes = error.localizedDescription ?: @"替换应用失败。";
    return NO;
}

// SHA-256 of a file as lowercase hex; nil when it cannot be read.
static NSString *FileSHA256(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (NSUInteger i = 0; i < sizeof(digest); i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

static BOOL LaunchctlSucceeds(NSArray<NSString *> *arguments) {
    int status = -1;
    RunTool(@"/bin/launchctl", arguments, &status);
    return status == 0;
}

// The Accessibility permission belongs to the app's signature, and every build is signed afresh. A new build
// therefore meets the record of the old one: the switch in System Settings shows "on" while the app stays denied
// ("Failed to match existing code requirement" in tccd's log). When the installed build differs from the one
// this was last run for, the app's own Accessibility record is dropped, so the new request starts cleanly.
// Returns YES when the build changed.
static BOOL ForgetStalePermissionRecord(NSString *executable) {
    NSString *recordPath = [SupportDirectory() stringByAppendingPathComponent:@"installed-build-sha256"];
    NSString *fingerprint = FileSHA256(executable) ?: @"";
    if ([fingerprint isEqualToString:[NSString stringWithContentsOfFile:recordPath encoding:NSUTF8StringEncoding error:nil]]) return NO;
    int status = -1;
    RunTool(@"/usr/bin/tccutil", @[@"reset", @"Accessibility", @"local.displayguard"], &status);
    if (status == 0) [fingerprint writeToFile:recordPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    return status == 0;
}

// Waits briefly for the watcher launchd just started, and returns its status text (nil when it did not come up).
static NSString *WaitForWatcherStatus(void) {
    for (int attempt = 0; attempt < 8; attempt++) {
        usleep(500000);
        NSString *status = ControlSend(SocketPath(), @"status", 2.0, NULL);
        if (status.length) return status;
    }
    return nil;
}

// Carry only the verified calibration into the new watcher, under its normal
// single-writer lock. Never replace a pending layout or an unreadable state file.
static BOOL SaveCalibration(NSDictionary *calibration) {
    NSString *path = [SupportDirectory() stringByAppendingPathComponent:@"watcher.lock"];
    int fd = open(path.fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (fd < 0) return NO;
    BOOL saved = NO;
    if (flock(fd, LOCK_EX | LOCK_NB) == 0) {
        NSMutableDictionary *state = [GuardReadState(StateFilePath()) mutableCopy];
        BOOL exists = [NSFileManager.defaultManager fileExistsAtPath:StateFilePath()];
        if ((!exists || state.count) && ![state[@"layoutActive"] boolValue] && ![state[@"records"] count]) {
            state[@"profileKey"] = calibration[@"display"];
            state[@"profile"] = calibration[@"profile"];
            saved = GuardWriteState(state, StateFilePath());
        }
    }
    close(fd);
    return saved;
}

BOOL InstallSetup(BOOL openSettings, BOOL requestPermission, NSDictionary *calibration, NSString **notesOut) {
    NSBundle *bundle = [NSBundle mainBundle];
    NSString *source = bundle.bundlePath.stringByStandardizingPath;
    NSString *identifier = bundle.bundleIdentifier;
    NSString *target = InstalledAppBundlePath().stringByStandardizingPath;
    if (![identifier isEqualToString:@"local.displayguard"] || source.length == 0 || ![source hasSuffix:@".app"]) {
        if (notesOut) *notesOut = @"请在 DisplayGuard.app 里面运行，例如：DisplayGuard.app/Contents/MacOS/DisplayGuard setup";
        return NO;
    }
    NSFileManager *fileManager = NSFileManager.defaultManager;
    if (DataDirectoryOverride()) {
        if (notesOut) *notesOut = @"试运行目录不能用于安装。";
        return NO;
    }
    if (![source isEqualToString:target]) {
        NSDictionary *previous = GuardReadState(StateFilePath());
        if ([previous[@"layoutActive"] boolValue]) {
            if (notesOut) *notesOut = @"仍有窗口等待恢复，请先切回 Mac 并恢复原布局，再升级。";
            return NO;
        }
        NSString *failure = nil;
        if (!StageUpgrade(source, target, &failure)) {
            if (notesOut) *notesOut = failure;
            return NO;
        }
    }
    [fileManager createDirectoryAtPath:SupportDirectory() withIntermediateDirectories:YES attributes:nil error:nil];
    [fileManager createDirectoryAtPath:[LogFilePath() stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];

    // 2. The login item.
    NSString *executable = [target stringByAppendingPathComponent:kExecutableRelativePath];
    NSString *logDirectory = [LogFilePath() stringByDeletingLastPathComponent];
    NSDictionary *agent = @{
        @"Label" : LaunchAgentLabel(),
        @"ProgramArguments" : @[executable, @"watch", @"--menu"],
        @"RunAtLoad" : @YES,
        @"KeepAlive" : @YES,
        @"ProcessType" : @"Interactive",
        @"StandardOutPath" : [logDirectory stringByAppendingPathComponent:@"launchd.out.log"],
        @"StandardErrorPath" : [logDirectory stringByAppendingPathComponent:@"launchd.err.log"],
    };
    // ~/Library/LaunchAgents does not exist until something puts a file there.
    [fileManager createDirectoryAtPath:[LaunchAgentPath() stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    if (![agent writeToFile:LaunchAgentPath() atomically:YES]) {
        if (notesOut) *notesOut = @"无法写入登录项，请检查 ~/Library/LaunchAgents 目录。";
        return NO;
    }
    if (requestPermission) [fileManager createFileAtPath:PermissionRequestPath() contents:nil attributes:nil];
    // Before the new build asks for the permission: the record of a previous build would make that request fail
    // while System Settings keeps showing an "on" switch (which is what happened to the first trial).
    BOOL staleRecordForgotten = requestPermission && ForgetStalePermissionRecord(executable);

    // 3. (Re)start the watcher under launchd so it is responsible for its own permissions.
    NSString *domain = [NSString stringWithFormat:@"gui/%d", getuid()];
    NSString *service = [NSString stringWithFormat:@"%@/%@", domain, LaunchAgentLabel()];
    // Stopping a launchd job takes a moment; loading it again before the old instance is gone fails.
    RunTool(@"/bin/launchctl", @[@"bootout", service], NULL);
    for (int waited = 0; waited < 30 && LaunchctlSucceeds(@[@"print", service]); waited++) usleep(100000);
    BOOL calibrated = calibration && SaveCalibration(calibration);
    int status = -1;
    NSString *output = @"";
    for (int attempt = 0; attempt < 3 && status != 0; attempt++) {
        if (attempt > 0) usleep(500000);
        output = RunTool(@"/bin/launchctl", @[@"bootstrap", domain, LaunchAgentPath()], &status);
        if (status != 0 && LaunchctlSucceeds(@[@"print", service])) output = RunTool(@"/bin/launchctl", @[@"kickstart", @"-k", service], &status);
    }
    NSMutableString *notes = [NSMutableString stringWithFormat:@"应用位置： %@\n登录项：   %@\n", target,
                                                  status == 0 ? @"已安装并启动（登录后自动在后台运行）" : [NSString stringWithFormat:@"启动失败：%@", output]];
    if (status == 0) {
        NSString *watcherStatus = WaitForWatcherStatus();
        [notes appendFormat:@"后台进程： %@\n", watcherStatus ? @"已启动" : @"没有应答，稍后运行 doctor 检查"];
        if (watcherStatus) [notes appendFormat:@"%@", watcherStatus];
        if (![watcherStatus hasPrefix:@"DisplayGuard " DISPLAYGUARD_VERSION]) status = -1;
    }
    if (calibration) {
        [notes appendString:calibrated ? @"已保存这块外屏的校准，后续切换会自动识别。\n" :
                           @"未能保存校准。请在菜单栏选择「校准输入源」重新操作。\n"];
        if (!calibrated) status = -1;
    }
    if (staleRecordForgotten) [notes appendString:@"辅助功能： 已清除旧版本的授权记录，新版本需要重新打开一次开关\n"];
    if (requestPermission) {
        if (openSettings) {
            [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
        }
        [notes appendString:@"\n接下来：\n"
                           "  1. 如果弹出“想要控制这台电脑”的提示，点“打开系统设置”；\n"
                           "  2. 在「隐私与安全性 → 辅助功能」里把 DisplayGuard 打开（有的系统上这一页叫“设备控制和数据访问”；\n"
                           "     列表里没有就点 + 选择上面的应用位置）；\n"
                           "  3. 后台进程发现授权后会自动重启一次，然后就可以移动窗口了。\n"];
    }
    if (notesOut) *notesOut = notes;
    return status == 0;
}

// Deletes a file or directory tree. Returns a failure text, or nil when it is gone (or never was there).
static NSString *RemoveTree(NSString *path) {
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) return nil;
    NSError *error = nil;
    if ([NSFileManager.defaultManager removeItemAtPath:path error:&error]) return nil;
    return [NSString stringWithFormat:@"无法删除 %@：%@\n", path, error.localizedDescription];
}

BOOL InstallUninstall(BOOL purge, NSString **notesOut) {
    if (DataDirectoryOverride()) {
        if (notesOut) *notesOut = @"试运行目录不能用于卸载。";
        return NO;
    }
    NSString *domain = [NSString stringWithFormat:@"gui/%d", getuid()];
    RunTool(@"/bin/launchctl", @[@"bootout", [NSString stringWithFormat:@"%@/%@", domain, LaunchAgentLabel()]], NULL);
    NSMutableString *notes = [NSMutableString string];
    if (InstallIsInstalled()) {
        NSString *failure = RemoveTree(LaunchAgentPath());
        if (failure) {
            if (notesOut) *notesOut = [NSString stringWithFormat:@"后台进程已停止，但无法删除登录项：%@", failure];
            return NO;
        }
        [notes appendString:@"已停止后台进程并删除登录项。"];
    } else {
        [notes appendString:@"登录项没有安装，无需卸载。"];
    }
    if (!purge) {
        [notes appendString:@"应用和已保存的窗口布局保留着（uninstall --purge 可一并删除）。"];
        if (notesOut) *notesOut = notes;
        return YES;
    }
    // Only the app this tool installed: its place, its bundle identifier.
    NSString *app = InstalledAppBundlePath();
    BOOL installedByUs = [[[NSBundle bundleWithPath:app] bundleIdentifier] ?: @"" isEqualToString:@"local.displayguard"];
    for (NSString *path in @[app, SupportDirectory(), [LogFilePath() stringByDeletingLastPathComponent]]) {
        if ([path isEqualToString:app] && !installedByUs) continue;
        NSString *failure = RemoveTree(path);
        if (failure) [notes appendString:failure];
    }
    [notes appendString:@"应用、已保存的窗口布局和日志也已删除。"];
    if (notesOut) *notesOut = notes;
    return YES;
}
