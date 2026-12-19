// Exercise the installer's calibration handoff without launching services or touching user preferences.
#import "Install.m"

static int checks;
#define Expect(test) do { checks++; if (!(test)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #test); exit(1); } } while (0)

int main(void) {
    @autoreleasepool {
        NSString *sandbox = DataDirectoryOverride();
        NSFileManager *files = NSFileManager.defaultManager;
        if (!sandbox.length || ![sandbox.lastPathComponent hasPrefix:@"calibration-test-"] ||
            [files contentsOfDirectoryAtPath:sandbox error:nil].count) return 2;
        NSDictionary *profile = @{@"code":@172, @"mac":@135000, @"other":@133500, @"mode":@"4k60"};
        NSDictionary *calibration = @{@"display":@"test-panel", @"profile":profile};
        Expect(SaveCalibration(calibration));
        NSDictionary *state = GuardReadState(StateFilePath());
        Expect([state[@"profileKey"] isEqual:@"test-panel"] && [state[@"profile"] isEqual:profile]);
        NSString *path = [SupportDirectory() stringByAppendingPathComponent:@"watcher.lock"];
        int fd = open(path.fileSystemRepresentation, O_RDWR | O_CLOEXEC);
        Expect(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0);
        Expect(!SaveCalibration(calibration));
        close(fd);
        NSDictionary *pending = @{@"records":@[@{}], @"layoutActive":@YES};
        Expect(GuardWriteState(pending, StateFilePath()));
        Expect(!SaveCalibration(calibration) && [pending isEqual:GuardReadState(StateFilePath())]);
        Expect([@"invalid" writeToFile:StateFilePath() atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        Expect(!SaveCalibration(calibration));
        Expect([@"invalid" isEqual:[NSString stringWithContentsOfFile:StateFilePath() encoding:NSUTF8StringEncoding error:nil]]);
        NSDictionary *old = @{@"records":@[], @"layoutActive":@NO, @"old":@"keep", @"profile":@{}};
        Expect(GuardWriteState(old, StateFilePath()));
        Expect(SaveCalibration(calibration));
        state = GuardReadState(StateFilePath());
        Expect([state[@"old"] isEqual:@"keep"] && [state[@"profile"] isEqual:profile] && ![state[@"records"] count]);
        printf("upgrade: %d checks, 0 failed\n", checks);
    }
    return 0;
}
