@import Foundation;

#include <fcntl.h>

static NSFileHandle *sHandle = nil;
static NSString *sPath = nil;
static BOOL sToStdout = NO;
static NSLock *sLock;
static dispatch_once_t sOnce;
static const unsigned long long kMaxBytes = 1024 * 1024;   // 1 MB, then the file becomes "<name>.1"

static NSString *Timestamp(void) {
    NSDate *now = [NSDate date];
    NSDateComponents *c = [[NSCalendar currentCalendar] components:(NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay |
                                                                          NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond)
                                                        fromDate:now];
    double fraction = [now timeIntervalSinceReferenceDate];
    fraction -= floor(fraction);
    return [NSString stringWithFormat:@"%04ld-%02ld-%02ld %02ld:%02ld:%02ld.%03d", (long)c.year, (long)c.month, (long)c.day,
                                      (long)c.hour, (long)c.minute, (long)c.second, (int)lround(fraction * 1000)];
}

void LogOpen(NSString *path, BOOL toStdout) {
    dispatch_once(&sOnce, ^{
        sLock = [[NSLock alloc] init];
    });
    [sLock lock];
    sPath = [path copy];
    sToStdout = toStdout;
    NSFileManager *fileManager = [NSFileManager defaultManager];
    [fileManager createDirectoryAtPath:[path stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    if (sHandle) [sHandle closeFile];
    // O_APPEND: every write goes to the end of the file, so two processes sharing a log never overwrite each other.
    int descriptor = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    sHandle = descriptor >= 0 ? [[NSFileHandle alloc] initWithFileDescriptor:descriptor closeOnDealloc:YES] : nil;
    [sLock unlock];
}

void LogLine(NSString *format, ...) {
    dispatch_once(&sOnce, ^{
        sLock = [[NSLock alloc] init];
    });
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", Timestamp(), message];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];

    [sLock lock];
    if (sHandle) {
        unsigned long long size = [[[NSFileManager defaultManager] attributesOfItemAtPath:sPath error:nil] fileSize];
        if (size > kMaxBytes) {
            [sHandle closeFile];
            NSFileManager *fileManager = [NSFileManager defaultManager];
            [fileManager removeItemAtPath:[sPath stringByAppendingString:@".1"] error:nil];
            [fileManager moveItemAtPath:sPath toPath:[sPath stringByAppendingString:@".1"] error:nil];
            sHandle = [[NSFileHandle alloc] initWithFileDescriptor:open(sPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644)
                                                    closeOnDealloc:YES];
        }
        [sHandle writeData:data];
    }
    if (sToStdout) {
        fputs([line UTF8String], stdout);
        fflush(stdout);
    }
    [sLock unlock];
}

NSString *LogPath(void) {
    return sPath;
}
