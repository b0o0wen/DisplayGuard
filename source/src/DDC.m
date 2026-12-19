@import Foundation;
@import IOKit;

#include "IOAV.h"
#include "DDC.h"

static const uint32_t kChipDefault = 0x37;    // DDC/CI data address (0x6E >> 1)
static const uint32_t kChipMCDP29XX = 0xB7;   // the MCDP29xx bridge of the built-in HDMI port routes DDC through this address
static const uint32_t kEDIDChip = 0x50;
static const uint32_t kInputAddr = 0x51;

@interface DDCSink ()
@property (nonatomic) uint64_t registryID;
@property (nonatomic) BOOL viaHDMIBridge;
@property (nonatomic) BOOL edidReadable;
@property (nonatomic, copy) NSString *productName;
@property (nonatomic) uint16_t vendorID;
@property (nonatomic) uint16_t productID;
@property (nonatomic) uint32_t serialNumber;
@property (nonatomic) io_service_t proxy;   // owned: released in dealloc
@property (nonatomic, strong) id service;   // IOAVServiceRef, owned
@end

static NSString *RegistryProperty(io_registry_entry_t entry, NSString *key) {
    CFTypeRef value = IORegistryEntryCreateCFProperty(entry, (__bridge CFStringRef)key, kCFAllocatorDefault, 0);
    if (!value) return nil;
    NSString *text = [NSString stringWithFormat:@"%@", (__bridge id)value];
    CFRelease(value);
    return text;
}

// Product name from an EDID base block (descriptor tag 0xFC), empty when it has none.
static NSString *EDIDProductName(const unsigned char *edid) {
    for (int d = 54; d <= 108; d += 18) {
        if (edid[d] != 0 || edid[d + 1] != 0 || edid[d + 2] != 0 || edid[d + 3] != 0xFC) continue;
        char name[14] = {0};
        int length = 0;
        for (int k = 5; k < 18 && edid[d + k] != 0x0A && length < 13; k++) name[length++] = (char)edid[d + k];
        while (length > 0 && name[length - 1] == ' ') length--;
        name[length] = '\0';
        return [NSString stringWithUTF8String:name];
    }
    return @"";
}

DDCReadStatus DDCClassifyReply(const unsigned char raw[12], unsigned char code, int *current, int *maximum) {
    if (current) *current = 0;
    if (maximum) *maximum = 0;
    // "Get VCP Feature Reply": 6E 88 02 <result> <vcp> <type> <max hi> <max lo> <cur hi> <cur lo> <checksum>.
    // Some displays put the I2C sub-address where the length byte belongs; both are accepted.
    BOOL headerOK = raw[0] == 0x6E && (raw[1] == 0x88 || raw[1] == kInputAddr) && raw[2] == 0x02 && raw[4] == code;
    unsigned char checksum = 0x50 ^ 0x6E ^ 0x88;
    for (int i = 2; i < 10; i++) checksum ^= raw[i];
    if (!headerOK || checksum != raw[10]) return DDCReadNoReply;
    if (raw[3] == 0x01) return DDCReadUnsupported;
    if (raw[3] != 0x00) return DDCReadNoReply;
    if (maximum) *maximum = (raw[6] << 8) | raw[7];
    if (current) *current = (raw[8] << 8) | raw[9];
    return DDCReadOK;
}

@implementation DDCSink

- (instancetype)initWithProxy:(io_service_t)proxy {
    if ((self = [super init])) {
        _proxy = proxy;   // takes ownership of the registry entry returned by IOIteratorNext
        IORegistryEntryGetRegistryEntryID(proxy, &_registryID);
        io_registry_entry_t parent = MACH_PORT_NULL;
        if (IORegistryEntryGetParentEntry(proxy, kIOServicePlane, &parent) == KERN_SUCCESS) {
            _viaHDMIBridge = [RegistryProperty(parent, @"EPICProviderClass") isEqualToString:@"AppleDCPMCDP29XX"];
            IOObjectRelease(parent);
        }
        _productName = @"";

        // Read the EDID once to learn who is on the other end.
        IOAVServiceRef service = IOAVServiceCreateWithService(kCFAllocatorDefault, proxy);
        if (service) {
            unsigned char edid[128];
            memset(edid, 0, sizeof(edid));
            IOReturn error = IOAVServiceReadI2C(service, kEDIDChip, 0x00, edid, sizeof(edid));
            int sum = 0;
            for (int i = 0; i < 128; i++) sum += edid[i];
            static const unsigned char header[] = {0x00,0xff,0xff,0xff,0xff,0xff,0xff,0x00};
            _edidReadable = error == kIOReturnSuccess && !memcmp(edid, header, sizeof(header)) && (sum & 0xFF) == 0;
            if (_edidReadable) {
                _vendorID = (uint16_t)((edid[8] << 8) | edid[9]);
                _productID = (uint16_t)(edid[10] | (edid[11] << 8));
                _serialNumber = (uint32_t)edid[12] | ((uint32_t)edid[13] << 8) | ((uint32_t)edid[14] << 16) | ((uint32_t)edid[15] << 24);
                _productName = EDIDProductName(edid);
            }
            CFRelease(service);
        }
    }
    return self;
}

- (void)dealloc {
    if (_proxy != MACH_PORT_NULL) IOObjectRelease(_proxy);
}

+ (NSArray<DDCSink *> *)externalSinks {
    NSMutableArray<DDCSink *> *sinks = [NSMutableArray array];
    io_iterator_t iterator = MACH_PORT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator) != KERN_SUCCESS) return sinks;
    io_service_t proxy;
    while ((proxy = IOIteratorNext(iterator)) != MACH_PORT_NULL) {
        if (![RegistryProperty(proxy, @"Location") isEqualToString:@"External"]) {
            IOObjectRelease(proxy);
            continue;
        }
        [sinks addObject:[[DDCSink alloc] initWithProxy:proxy]];
    }
    IOObjectRelease(iterator);
    return sinks;
}

- (BOOL)open {
    if (_service) return YES;
    IOAVServiceRef service = IOAVServiceCreateWithService(kCFAllocatorDefault, _proxy);
    if (!service) return NO;
    _service = CFBridgingRelease(service);
    return YES;
}

- (BOOL)isOpen {
    return _service != nil;
}

// One exchange, following the recipe of the open-source m1ddc tool: the request is written twice,
// then after 50 ms up to 12 reply bytes are read back from the same chip address.
- (DDCReadResult)readVCPOnce:(unsigned char)code {
    DDCReadResult result;
    memset(&result, 0, sizeof(result));
    result.status = DDCReadIOError;
    if (!_service) return result;

    uint32_t chip = _viaHDMIBridge ? kChipMCDP29XX : kChipDefault;
    unsigned char request[4] = {0x82, 0x01, code, (unsigned char)(0x6E ^ kInputAddr ^ 0x82 ^ 0x01 ^ code)};
    double t0 = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6;
    IOReturn writeError = kIOReturnSuccess;
    for (int i = 0; i < 2; i++) {
        usleep(10000);
        writeError = IOAVServiceWriteI2C((__bridge IOAVServiceRef)_service, chip, kInputAddr, request, sizeof(request));
        if (writeError != kIOReturnSuccess) break;
    }
    IOReturn readError = writeError;
    if (readError == kIOReturnSuccess) {
        usleep(50000);
        readError = IOAVServiceReadI2C((__bridge IOAVServiceRef)_service, chip, kInputAddr, result.raw, (uint32_t)sizeof(result.raw));
    }
    result.elapsedMS = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6 - t0;
    if (readError != kIOReturnSuccess) {
        result.status = DDCReadIOError;
        return result;
    }
    result.status = DDCClassifyReply(result.raw, code, &result.current, &result.maximum);
    return result;
}

- (DDCReadResult)readVCP:(unsigned char)code attempts:(int)attempts {
    DDCReadResult result;
    memset(&result, 0, sizeof(result));
    result.status = DDCReadIOError;
    if (attempts < 1) attempts = 1;
    double t0 = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6;
    int attempt = 0;
    do {
        attempt++;
        if (attempt > 1) usleep(50000);
        result = [self readVCPOnce:code];
    } while (result.status == DDCReadNoReply && attempt < attempts);   // a dropped reply is worth asking again
    result.attempts = attempt;
    result.elapsedMS = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6 - t0;
    return result;
}

- (BOOL)isListening {
    if (![self open]) return NO;
    DDCReadStatus status = [self readVCP:0x10 attempts:2].status;
    return status == DDCReadOK || status == DDCReadUnsupported;
}

@end
