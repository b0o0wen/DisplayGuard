#import "InputSource.h"

// Prefer input selectors over signal timing. A monitor may report the same
// selector on every port, or report timing for the active picture instead.
static NSArray<NSNumber *> *Codes(void) { return @[@0x60, @0xF4, @0xAC, @0xAE]; }
static BOOL Timing(int code) { return code == 0xAC || code == 0xAE; }
static int Tolerance(int code) { return code == 0xAC ? 100 : code == 0xAE ? 5 : 0; }

static NSNumber *ReadValue(DDCSink *sink, int code) {
    DDCReadResult result = [sink readVCP:(unsigned char)code attempts:2];
    if (result.status != DDCReadOK) return nil;
    if (code == 0xAC) {
        // Horizontal frequency uses all four data bytes. 00 02 09 7c is
        // 133500 Hz, not 2428. Reject zero, sentinel and implausible values.
        uint32_t hz = ((uint32_t)result.maximum << 16) | (uint16_t)result.current;
        return hz >= 10000 && hz <= 1000000 ? @(hz) : nil;
    }
    // Keep 0xAE as an opaque timing fingerprint. Some panels report nonstandard units.
    if (result.current == 0xffff || (code == 0xAE && result.current < 1000)) return nil;
    return @(result.current);
}

static BOOL SameReading(NSNumber *a, NSNumber *b, int code) {
    return a && b && llabs(a.longLongValue - b.longLongValue) <= Tolerance(code);
}

NSDictionary *StableInputValues(DDCSink *sink, NSString *mode) {
    if (![sink open]) return @{};
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    NSMutableDictionary *counts = [NSMutableDictionary dictionary];
    // Interleave the samples to span several refreshes and reject transient values.
    // The previous watcher may still be polling the bus. One dropped exchange
    // gets another chance, but never discard a conflicting, valid reading.
    for (int pass = 0; pass < 4; ++pass) {
        for (NSNumber *code in Codes()) {
            NSString *key = code.stringValue;
            if (Timing(code.intValue) && !mode.length) continue;
            int count = [counts[key] intValue];
            if (count < 0 || count >= 3) continue;
            NSNumber *value = ReadValue(sink, code.intValue);
            if (!value) continue;
            if (!count) values[key] = value;
            counts[key] = SameReading(value, values[key], code.intValue) ? @(count + 1) : @(-1);
        }
    }
    for (NSString *key in values.allKeys) {
        if ([counts[key] intValue] != 3) [values removeObjectForKey:key];
    }
    if (values[@"172"] || values[@"174"]) values[@"mode"] = mode;
    return values;
}

NSString *InputSampleText(NSDictionary *sample) {
    return [NSString stringWithFormat:@"0x60=%@  0xF4=%@  行频=%@ Hz  0xAE=%@  模式=%@",
            sample[@"96"] ?: @"?", sample[@"244"] ?: @"?", sample[@"172"] ?: @"?",
            sample[@"174"] ?: @"?", sample[@"mode"] ?: @"?"];
}

NSDictionary *VerifiedInputProfile(NSDictionary *home, NSDictionary *away, NSDictionary *back) {
    for (NSNumber *code in Codes()) {
        NSNumber *a = home[code.stringValue], *b = away[code.stringValue];
        int c = code.intValue;
        if (!a || !b || !SameReading(a, back[code.stringValue], c)) continue;
        if (Timing(c)) {
            NSString *mode = home[@"mode"];
            if (!mode.length || ![mode isEqual:away[@"mode"]] || ![mode isEqual:back[@"mode"]]) continue;
            if (llabs(a.longLongValue - b.longLongValue) < (c == 0xAC ? 500 : 50)) continue;
            return @{@"code":code, @"mac":a, @"other":b, @"mode":mode};
        }
        if (a.intValue && b.intValue && ![a isEqual:b]) return @{@"code":code, @"mac":a, @"other":b};
    }
    return nil;
}

NSDictionary *SelectInputProfile(NSDictionary *home, NSDictionary *away) {
    return VerifiedInputProfile(home, away, home);
}

static BOOL Answered(DDCReadResult r) {
    return r.status == DDCReadOK || r.status == DDCReadUnsupported;
}

InputEvidence ProbeInput(DDCSink *sink, NSDictionary *profile, NSString *mode, NSString **details) {
    if (!sink || ![sink open]) {
        *details = @"DDC 通道不可用";
        return InputUnavailable;
    }
    if (profile.count) {
        int code = [profile[@"code"] intValue];
        if (![Codes() containsObject:@(code)] || !profile[@"mac"] || !profile[@"other"] ||
            (Timing(code) && (!mode.length || ![profile[@"mode"] isEqual:mode]))) {
            *details = @"显示模式已变或校准失效，请重新校准";
            return InputUnavailable;
        }
        NSNumber *value = ReadValue(sink, code);
        if (!value) {
            *details = [NSString stringWithFormat:@"读不到已校准的 0x%02X，暂不判断输入源", code];
            return InputUnavailable;
        }
        *details = [NSString stringWithFormat:@"已校准 0x%02X = %@%@", code, value, code == 0xAC ? @" Hz" : @""];
        if (SameReading(value, profile[@"mac"], code)) return InputMac;
        if (SameReading(value, profile[@"other"], code)) return InputOther;
        *details = [*details stringByAppendingString:@"（未识别的值）"];
        return InputUnavailable;
    }
    DDCReadResult r = [sink readVCP:0x10 attempts:3];
    if (!Answered(r)) r = [sink readVCP:0xD6 attempts:1];
    if (!Answered(r)) {
        *details = @"连续读取亮度和电源均无应答";
        return InputSilent;
    }
    *details = @"有应答（未校准，无法确认当前输入）";
    return InputResponding;
}
