// DDC/CI access to the external displays the display coprocessor (DCP) can reach over I2C.
@import Foundation;
@import CoreGraphics;

typedef NS_ENUM(NSInteger, DDCReadStatus) {
    DDCReadOK = 0,        // the monitor answered with a valid "Get VCP Feature" reply
    DDCReadUnsupported,   // the monitor answered "unsupported VCP code" (so it is listening)
    DDCReadIOError,       // the I2C transfer itself failed
    DDCReadNoReply,       // transfer "succeeded" but no valid reply came back: dropped reply or a monitor on another input
};

typedef struct {
    DDCReadStatus status;
    int current;
    int maximum;
    int attempts;             // exchanges sent to get this result
    double elapsedMS;         // of the whole read
    unsigned char raw[12];    // last reply bytes as received
} DDCReadResult;

// Classifies the bytes read back for a "Get VCP Feature" request (pure function, unit tested).
DDCReadStatus DDCClassifyReply(const unsigned char raw[12], unsigned char code, int *current, int *maximum);

// One external display sink: EDID identity plus a DDC/CI channel. Create through +externalSinks.
@interface DDCSink : NSObject

@property (nonatomic, readonly) uint64_t registryID;
@property (nonatomic, readonly) BOOL viaHDMIBridge;   // built-in HDMI port of M1 Pro/Max Macs (MCDP29xx bridge)
@property (nonatomic, readonly) BOOL edidReadable;
@property (nonatomic, readonly, copy) NSString *productName;
// Same encoding as CGDisplayVendorNumber / CGDisplayModelNumber / CGDisplaySerialNumber; zero when the EDID was unreadable.
@property (nonatomic, readonly) uint16_t vendorID;
@property (nonatomic, readonly) uint16_t productID;
@property (nonatomic, readonly) uint32_t serialNumber;

// External sinks currently in the IORegistry, in registry order. Reads each sink's EDID once.
+ (NSArray<DDCSink *> *)externalSinks;

// Opens the I2C service. Returns NO when the kernel refuses it; reads then report DDCReadIOError.
- (BOOL)open;
- (BOOL)isOpen;

// Sends "Get VCP Feature" up to `attempts` times until a valid reply arrives. Read-only for the monitor.
- (DDCReadResult)readVCP:(unsigned char)code attempts:(int)attempts;

// Convenience: is the monitor listening at all (valid reply or "unsupported")?
- (BOOL)isListening;

- (instancetype)init NS_UNAVAILABLE;

@end
