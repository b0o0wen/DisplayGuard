@import Foundation;

#import "Control.h"

#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>

static const NSUInteger kMaxCommandBytes = 256;

// Fills in the socket address for `path`. Fails when the path does not fit sun_path.
static BOOL SocketAddress(NSString *path, struct sockaddr_un *address) {
    memset(address, 0, sizeof(*address));
    address->sun_family = AF_UNIX;
    const char *bytes = path.fileSystemRepresentation;
    if (strlen(bytes) >= sizeof(address->sun_path)) return NO;
    strcpy(address->sun_path, bytes);
    return YES;
}

static void SetReceiveTimeout(int descriptor, NSTimeInterval timeout) {
    struct timeval value;
    value.tv_sec = (time_t)timeout;
    value.tv_usec = (suseconds_t)((timeout - floor(timeout)) * 1e6);
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &value, sizeof(value));
}

static NSString *ReadToString(int descriptor, NSUInteger limit) {
    NSMutableData *data = [NSMutableData data];
    char buffer[512];
    while (data.length < limit) {
        ssize_t count = read(descriptor, buffer, sizeof(buffer));
        if (count <= 0) break;
        [data appendBytes:buffer length:(NSUInteger)count];
        if (memchr(buffer, '\n', (size_t)count)) break;
    }
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) return @"";
    NSRange newline = [text rangeOfString:@"\n"];
    return newline.location == NSNotFound ? text : [text substringToIndex:newline.location];
}

#pragma mark - ControlServer

@interface ControlServer ()
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *(^handler)(NSString *command);
@property (nonatomic) dispatch_source_t source;
@property (nonatomic) dispatch_queue_t queue;
@property (nonatomic) int descriptor;
@end

@implementation ControlServer

- (instancetype)initWithPath:(NSString *)path handler:(NSString *(^)(NSString *command))handler {
    if ((self = [super init])) {
        _path = [path copy];
        _handler = [handler copy];
        _descriptor = -1;
    }
    return self;
}

- (BOOL)start:(NSString **)failure {
    struct sockaddr_un address;
    if (!SocketAddress(_path, &address)) {
        if (failure) *failure = @"socket path too long";
        return NO;
    }
    [[NSFileManager defaultManager] createDirectoryAtPath:[_path stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];

    int descriptor = socket(AF_UNIX, SOCK_STREAM, 0);
    if (descriptor < 0) {
        if (failure) *failure = @"cannot create a socket";
        return NO;
    }
    unlink(address.sun_path);   // a leftover from a previous run
    if (bind(descriptor, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(descriptor, 8) != 0) {
        if (failure) *failure = [NSString stringWithFormat:@"cannot listen on %@ (%s)", _path, strerror(errno)];
        close(descriptor);
        return NO;
    }
    chmod(address.sun_path, 0600);
    fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL, 0) | O_NONBLOCK);
    _descriptor = descriptor;
    _queue = dispatch_queue_create("local.displayguard.control", DISPATCH_QUEUE_SERIAL);
    _source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, descriptor, 0, _queue);
    dispatch_source_set_event_handler(_source, ^{
        while (YES) {
            int client = accept(descriptor, NULL, NULL);
            if (client < 0) break;
            fcntl(client, F_SETFL, fcntl(client, F_GETFL, 0) & ~O_NONBLOCK);
            SetReceiveTimeout(client, 2.0);
            @autoreleasepool {
                NSString *reply = _handler ? _handler(ReadToString(client, kMaxCommandBytes)) : @"";
                NSString *text = reply.length ? ([reply hasSuffix:@"\n"] ? reply : [reply stringByAppendingString:@"\n"]) : @"\n";
                const char *bytes = text.UTF8String;
                size_t remaining = strlen(bytes);
                while (remaining > 0) {
                    ssize_t sent = write(client, bytes, remaining);
                    if (sent <= 0) break;
                    bytes += sent;
                    remaining -= (size_t)sent;
                }
            }
            close(client);
        }
    });
    dispatch_resume(_source);
    return YES;
}

- (void)stop {
    if (_source) {
        dispatch_source_cancel(_source);
        _source = nil;
    }
    if (_descriptor >= 0) {
        close(_descriptor);
        _descriptor = -1;
        unlink(_path.fileSystemRepresentation);
    }
}

@end

#pragma mark - Client

NSString *ControlSend(NSString *path, NSString *command, NSTimeInterval timeout, NSString **failure) {
    struct sockaddr_un address;
    if (!SocketAddress(path, &address)) {
        if (failure) *failure = @"socket path too long";
        return nil;
    }
    int descriptor = socket(AF_UNIX, SOCK_STREAM, 0);
    if (descriptor < 0 || connect(descriptor, (struct sockaddr *)&address, sizeof(address)) != 0) {
        if (failure) *failure = @"watcher is not running";
        if (descriptor >= 0) close(descriptor);
        return nil;
    }
    SetReceiveTimeout(descriptor, timeout);
    NSString *request = [command stringByAppendingString:@"\n"];
    const char *bytes = request.UTF8String;
    size_t remaining = strlen(bytes);
    while (remaining > 0) {
        ssize_t sent = write(descriptor, bytes, remaining);
        if (sent <= 0) break;
        bytes += sent;
        remaining -= (size_t)sent;
    }
    shutdown(descriptor, SHUT_WR);

    NSMutableData *data = [NSMutableData data];
    char buffer[4096];
    while (YES) {
        ssize_t count = read(descriptor, buffer, sizeof(buffer));
        if (count <= 0) break;
        [data appendBytes:buffer length:(NSUInteger)count];
    }
    close(descriptor);
    if (data.length == 0) {
        if (failure) *failure = @"watcher did not answer in time";
        return nil;
    }
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
}
