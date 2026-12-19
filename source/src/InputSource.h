// Optional two-point calibration, scoped to the macOS display UUID. Never sends SET VCP.
#import "DDC.h"

typedef NS_ENUM(NSInteger, InputEvidence) {
    InputUnavailable,    // missing local channel, or value that was never calibrated
    InputResponding,     // no calibration: inference, not an input ID
    InputSilent,
    InputMac,            // calibrated, explicit value
    InputOther,
};
NSDictionary *StableInputValues(DDCSink *sink, NSString *mode);
NSDictionary *SelectInputProfile(NSDictionary *home, NSDictionary *away);
NSDictionary *VerifiedInputProfile(NSDictionary *home, NSDictionary *away, NSDictionary *back);
NSString *InputSampleText(NSDictionary *sample);
InputEvidence ProbeInput(DDCSink *sink, NSDictionary *profile, NSString *mode, NSString **details);
