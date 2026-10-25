// IOKit / IOHID / Mach 采样。符号全部 dlsym，失败只打日志，不 fatalError。

#import "ThermalReader.h"

#import <dlfcn.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>
#import <mach/mach.h>
#import <mach/mach_host.h>
#import <mach/processor_info.h>
#import <mach/vm_map.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <TargetConditionals.h>

SDNativeStatus const SDNativeStatusAvailable = @"available";
SDNativeStatus const SDNativeStatusUnavailable = @"unavailable";
SDNativeStatus const SDNativeStatusRestricted = @"restricted";

@implementation SDHIDSensor
@end

@implementation SDNativeReading
- (instancetype)init {
    self = [super init];
    if (self) {
        _batteryTemperatureStatus = SDNativeStatusUnavailable;
        _hidSensors = @[];
        _hidStatus = SDNativeStatusUnavailable;
        _voltageStatus = SDNativeStatusUnavailable;
        _currentStatus = SDNativeStatusUnavailable;
        _cpuStatus = SDNativeStatusUnavailable;
        _diagnosticLine = @"";
    }
    return self;
}
@end

#pragma mark - Function pointers (no IOKit headers)

typedef void *SDHIDClientRef;
typedef void *SDHIDServiceRef;
typedef void *SDHIDEventRef;
typedef double SDHIDFloat;
typedef uint32_t SDIOObject;
typedef int SDKernReturn;

typedef SDHIDClientRef (*SDHIDCreateFn)(CFAllocatorRef);
typedef int (*SDHIDSetMatchingFn)(SDHIDClientRef, CFDictionaryRef);
typedef CFArrayRef (*SDHIDCopyServicesFn)(SDHIDClientRef);
typedef SDHIDEventRef (*SDHIDCopyEventFn)(SDHIDServiceRef, int64_t, int32_t, int64_t);
typedef CFTypeRef (*SDHIDCopyPropertyFn)(SDHIDServiceRef, CFStringRef);
typedef SDHIDFloat (*SDHIDGetFloatFn)(SDHIDEventRef, uint32_t);

typedef CFTypeRef (*SDIOPSInfoFn)(void);
typedef CFArrayRef (*SDIOPSListFn)(CFTypeRef);
typedef CFDictionaryRef (*SDIOPSDescFn)(CFTypeRef, CFTypeRef);
typedef CFDictionaryRef (*SDIOPSAdapterFn)(void);

typedef CFMutableDictionaryRef (*SDIOServiceMatchingFn)(const char *);
typedef SDIOObject (*SDIOServiceGetMatchingServiceFn)(mach_port_t, CFDictionaryRef);
typedef CFTypeRef (*SDIORegistryCopyFn)(SDIOObject, CFStringRef, CFAllocatorRef, uint32_t);
typedef SDKernReturn (*SDIORegistryCreateCFPropertiesFn)(SDIOObject, CFMutableDictionaryRef *, CFAllocatorRef, uint32_t);
typedef SDKernReturn (*SDIOObjectReleaseFn)(SDIOObject);

enum {
    kSDIOHIDEventTypeTemperature = 15,
    kSDIOHIDEventTypePower = 25
};

static const uint32_t kSDIOHIDTemperatureField = ((uint32_t)kSDIOHIDEventTypeTemperature) << 16;
static const uint32_t kSDIOHIDPowerField = ((uint32_t)kSDIOHIDEventTypePower) << 16;

static void *SDSym(const char *name) {
    void *symbol = dlsym(RTLD_DEFAULT, name);
    if (!symbol) {
        void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_LOCAL);
        if (handle) {
            symbol = dlsym(handle, name);
        }
    }
    return symbol;
}

// 诊断日志镜像到 Documents/sensordeck-diag.log：NSLog 走统一日志会被脱敏成 <private>，
// devicectl --console 又需要设备解锁。写文件后用
// `devicectl device copy files --domain-type appDataContainer` 拉到 Mac 直接看。
// 512KB 滚动一次，个人应用够用。
static void SDLogFile(NSString *line) {
    static FILE *logFile = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        if (!docs) {
            return;
        }
        NSString *path = [docs stringByAppendingPathComponent:@"sensordeck-diag.log"];
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
        if ([attrs fileSize] > 512 * 1024) {
            NSString *oldPath = [path stringByAppendingString:@".old"];
            [[NSFileManager defaultManager] removeItemAtPath:oldPath error:nil];
            [[NSFileManager defaultManager] moveItemAtPath:path toPath:oldPath error:nil];
        }
        logFile = fopen(path.UTF8String, "a");
    });
    if (!logFile) {
        return;
    }
    fprintf(logFile, "%s  %s\n", [[NSDate date] description].UTF8String, line.UTF8String);
    fflush(logFile);
}

// 统一出口：Console 里看静态前缀（[SensorDeck]），文件里看全量数值。
static void SDLog(NSString *line) {
    NSLog(@"[SensorDeck] %@", line);
    SDLogFile(line);
}

#pragma mark - Status / unit helpers

static SDNativeStatus SDStatusFromAttempt(BOOL restricted, BOOL gotValue) {
    if (gotValue) {
        return SDNativeStatusAvailable;
    }
    return restricted ? SDNativeStatusRestricted : SDNativeStatusUnavailable;
}

static NSNumber *SDCelsiusFromBatteryRaw(double raw, NSString **outRule) {
    double celsius = raw;
    NSString *rule = @"as-is °C";
    if (raw > 200.0) {
        celsius = raw / 100.0;
        rule = @"raw / 100 (centi-°C)";
    }
    if (celsius < -40.0 || celsius > 120.0) {
        if (outRule) {
            *outRule = [NSString stringWithFormat:@"out of range raw=%g", raw];
        }
        return nil;
    }
    if (outRule) {
        *outRule = rule;
    }
    return @(celsius);
}

static NSNumber *SDNumberFromCF(CFTypeRef value) {
    if (!value || CFGetTypeID(value) != CFNumberGetTypeID()) {
        return nil;
    }
    double raw = 0;
    if (!CFNumberGetValue((CFNumberRef)value, kCFNumberDoubleType, &raw)) {
        return nil;
    }
    return @(raw);
}

static NSNumber *SDVoltsFromRaw(double raw) {
    double volts = raw;
    if (raw > 20.0 && raw < 30000.0) {
        volts = raw / 1000.0;
    }
    if (volts < 2.5 || volts > 25.0) {
        return nil;
    }
    return @(volts);
}

static NSNumber *SDAmpsFromRaw(double raw) {
    double amps = raw;
    if (fabs(raw) > 20.0) {
        amps = raw / 1000.0;
    }
    if (fabs(amps) > 10.0) {
        return nil;
    }
    return @(amps);
}

#pragma mark - HID client

static CFDictionaryRef SDHIDMatching(int page, int usage) {
    int pageValue = page;
    int usageValue = usage;
    CFStringRef keys[2] = { CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage") };
    CFNumberRef pageNumber = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &pageValue);
    CFNumberRef usageNumber = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &usageValue);
    CFTypeRef values[2] = { pageNumber, usageNumber };
    CFDictionaryRef dict = CFDictionaryCreate(
        kCFAllocatorDefault,
        (const void **)keys,
        (const void **)values,
        2,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    );
    CFRelease(pageNumber);
    CFRelease(usageNumber);
    return dict;
}

static NSString *SDHIDName(SDHIDCopyPropertyFn copyProperty, SDHIDServiceRef service, NSInteger index) {
    NSArray<NSString *> *keys = @[ @"Product", @"ProductName", @"IOName", @"HIDName" ];
    for (NSString *key in keys) {
        CFTypeRef value = copyProperty(service, (__bridge CFStringRef)key);
        if (!value) {
            continue;
        }
        NSString *text = nil;
        if (CFGetTypeID(value) == CFStringGetTypeID()) {
            text = [(__bridge NSString *)value copy];
        }
        CFRelease(value);
        if (text.length > 0) {
            return text;
        }
    }
    return [NSString stringWithFormat:@"HID %ld", (long)index];
}

static BOOL SDHIDResolve(
    SDHIDCreateFn *createFn,
    SDHIDSetMatchingFn *matchFn,
    SDHIDCopyServicesFn *servicesFn,
    SDHIDCopyEventFn *eventFn,
    SDHIDCopyPropertyFn *propertyFn,
    SDHIDGetFloatFn *floatFn,
    SDHIDClientRef *client,
    NSMutableString *diag,
    BOOL *restricted
) {
    *createFn = (SDHIDCreateFn)SDSym("IOHIDEventSystemClientCreate");
    *matchFn = (SDHIDSetMatchingFn)SDSym("IOHIDEventSystemClientSetMatching");
    *servicesFn = (SDHIDCopyServicesFn)SDSym("IOHIDEventSystemClientCopyServices");
    *eventFn = (SDHIDCopyEventFn)SDSym("IOHIDServiceClientCopyEvent");
    *propertyFn = (SDHIDCopyPropertyFn)SDSym("IOHIDServiceClientCopyProperty");
    *floatFn = (SDHIDGetFloatFn)SDSym("IOHIDEventGetFloatValue");
    if (!*createFn || !*matchFn || !*servicesFn || !*eventFn || !*floatFn || !*propertyFn) {
        *restricted = YES;
        [diag appendString:@"HID symbols missing; "];
        return NO;
    }
    static SDHIDClientRef cached;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cached = (*createFn)(kCFAllocatorDefault);
    });
    if (!cached) {
        *restricted = YES;
        [diag appendString:@"IOHIDEventSystemClientCreate returned nil; "];
        return NO;
    }
    *client = cached;
    return YES;
}

static NSArray<NSDictionary *> *SDHIDReadSamples(
    int page,
    int usage,
    int64_t eventType,
    uint32_t field,
    NSMutableString *diag,
    BOOL *restricted
) {
    SDHIDCreateFn createFn = NULL;
    SDHIDSetMatchingFn matchFn = NULL;
    SDHIDCopyServicesFn servicesFn = NULL;
    SDHIDCopyEventFn eventFn = NULL;
    SDHIDCopyPropertyFn propertyFn = NULL;
    SDHIDGetFloatFn floatFn = NULL;
    SDHIDClientRef client = NULL;
    if (!SDHIDResolve(&createFn, &matchFn, &servicesFn, &eventFn, &propertyFn, &floatFn, &client, diag, restricted)) {
        return @[];
    }

    CFDictionaryRef matching = SDHIDMatching(page, usage);
    matchFn(client, matching);
    CFRelease(matching);

    CFArrayRef services = servicesFn(client);
    if (!services) {
        return @[];
    }

    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    CFIndex count = CFArrayGetCount(services);
    for (CFIndex i = 0; i < count; i++) {
        SDHIDServiceRef service = (SDHIDServiceRef)CFArrayGetValueAtIndex(services, i);
        SDHIDEventRef event = eventFn(service, eventType, 0, 0);
        if (!event) {
            continue;
        }
        double value = floatFn(event, field);
        CFRelease(event);
        if (isnan(value)) {
            continue;
        }
        NSString *name = SDHIDName(propertyFn, service, rows.count);
        NSString *dedupe = [NSString stringWithFormat:@"%@:%g", name, value];
        if ([seen containsObject:dedupe]) {
            continue;
        }
        [seen addObject:dedupe];
        [rows addObject:@{ @"name": name, @"value": @(value) }];
    }
    CFRelease(services);
    return [rows copy];
}

#pragma mark - Name ranking
// gas gauge battery is Apple's HID product name for the fuel-gauge pack thermistor.
// Confirmed: HidSensors on iPhone lists it first; exelban/stats maps it to "Battery".
// PMU tbat is an older alias. PMU tcal / Charger TQ* are not the pack.

static NSInteger SDRankBatteryTemp(NSString *name) {
    NSString *n = name.lowercaseString;
    if ([n isEqualToString:@"gas gauge battery"]) {
        return 0;
    }
    if ([n containsString:@"gas gauge"]) {
        return 1;
    }
    if ([n isEqualToString:@"pmu tbat"] || [n isEqualToString:@"tbat"]) {
        return 2;
    }
    if ([n containsString:@"tbat"] && ![n containsString:@"tcal"]) {
        return 3;
    }
    return NSNotFound;
}

static BOOL SDNameIsALS(NSString *name) {
    return [name.lowercaseString containsString:@"als"];
}

static BOOL SDNameIsWatt(NSString *name) {
    NSString *n = name.lowercaseString;
    if (SDNameIsALS(name)) {
        return NO;
    }
    return [n containsString:@"wq"] || [n containsString:@"wp"] || [n containsString:@"watt"];
}

static BOOL SDNameIsVoltage(NSString *name) {
    NSString *n = name.lowercaseString;
    if (SDNameIsALS(name) || SDNameIsWatt(name)) {
        return NO;
    }
    return [n containsString:@"vq"] || [n containsString:@"vp"] || [n containsString:@"vb"]
        || [n containsString:@"vbus"] || [n containsString:@"vbat"]
        || [n containsString:@"charger v"];
}

static BOOL SDNameIsCurrent(NSString *name) {
    NSString *n = name.lowercaseString;
    if (SDNameIsALS(name) || SDNameIsWatt(name)) {
        return NO;
    }
    return [n containsString:@"iq"] || [n containsString:@"ip"] || [n containsString:@"ibat"]
        || [n containsString:@"ich"] || [n containsString:@"charger i"];
}

// 从 "Charger VQ1u" / "Charger IQ0B" / "PMU VP0u" 里取出电轨标识 "Q1" / "Q0" / "P0"。
// V/I/W 只是量纲前缀，后面的 Q<n> / P<n> 才标识是哪一条电轨。
// 这台机器上 Q0 是电池侧（~4V），Q1 是输入侧（~9.8V），
// 只有同一条轨上的 V 和 I 相乘才对应真实电路。
static NSString *SDRailID(NSString *name) {
    if (![name isKindOfClass:[NSString class]]) {
        return nil;
    }
    NSString *upper = name.uppercaseString;
    for (NSUInteger i = 0; i + 2 < upper.length; i++) {
        unichar dimension = [upper characterAtIndex:i];
        if (dimension != 'V' && dimension != 'I' && dimension != 'W') {
            continue;
        }
        unichar group = [upper characterAtIndex:i + 1];
        unichar index = [upper characterAtIndex:i + 2];
        if ((group == 'Q' || group == 'P') && index >= '0' && index <= '9') {
            return [NSString stringWithFormat:@"%C%C", group, index];
        }
    }
    return nil;
}

// Modern iPhone HID names look like "Charger VQ0u" / "Charger IQ0u" / "PMU VP0u",
// not the older "vbat" / "vbus" strings.
static NSDictionary *SDPickChargerVoltage(NSArray<NSDictionary *> *rows) {
    NSDictionary *best = nil;
    double bestScore = -1;
    for (NSDictionary *row in rows) {
        NSString *name = row[@"name"];
        if (![name isKindOfClass:[NSString class]] || !SDNameIsVoltage(name)) {
            continue;
        }
        NSNumber *voltsNumber = SDVoltsFromRaw([row[@"value"] doubleValue]);
        if (!voltsNumber) {
            continue;
        }
        double volts = voltsNumber.doubleValue;
        NSString *n = name.lowercaseString;
        double score = 1;
        if ([n containsString:@"vbus"] || [n containsString:@"vq0u"]) {
            score += 50;
        }
        if ([n containsString:@"charger"] && volts >= 4.3 && volts <= 5.6) {
            score += 40;
        }
        if ((volts >= 8.7 && volts <= 10.2) || (volts >= 14.5 && volts <= 16.2) || (volts >= 19.0 && volts <= 21.5)) {
            score += 35;
        }
        if ([n containsString:@"charger"]) {
            score += 10;
        }
        if ([n containsString:@"vbat"] || [n containsString:@"vp0"]) {
            score += 12;
        }
        if (score > bestScore) {
            bestScore = score;
            best = row;
        }
    }
    return best;
}

static NSDictionary *SDPickPackVoltage(NSArray<NSDictionary *> *rows) {
    NSDictionary *best = nil;
    double bestScore = -1;
    for (NSDictionary *row in rows) {
        NSString *name = row[@"name"];
        if (![name isKindOfClass:[NSString class]]) {
            continue;
        }
        NSString *n = name.lowercaseString;
        if (SDNameIsALS(name) || SDNameIsWatt(name)) {
            continue;
        }
        NSNumber *voltsNumber = SDVoltsFromRaw([row[@"value"] doubleValue]);
        if (!voltsNumber) {
            continue;
        }
        double volts = voltsNumber.doubleValue;
        if (volts < 3.0 || volts > 4.55) {
            continue;
        }
        double score = 1;
        if ([n containsString:@"vbat"] || [n containsString:@"vp0"] || [n containsString:@"pmu vp"]) {
            score += 40;
        }
        if ([n containsString:@"pmu"]) {
            score += 10;
        }
        if (score > bestScore) {
            bestScore = score;
            best = row;
        }
    }
    return best;
}

static NSDictionary *SDPickChargerCurrent(NSArray<NSDictionary *> *rows) {
    NSDictionary *best = nil;
    double bestScore = -1;
    for (NSDictionary *row in rows) {
        NSString *name = row[@"name"];
        if (![name isKindOfClass:[NSString class]] || !SDNameIsCurrent(name)) {
            continue;
        }
        NSNumber *ampsNumber = SDAmpsFromRaw([row[@"value"] doubleValue]);
        if (!ampsNumber) {
            continue;
        }
        double amps = fabs(ampsNumber.doubleValue);
        if (amps > 6.5) {
            continue;
        }
        // 名字加分只给"确实在动"的那一路。
        // 这台机器上 "Charger IQ0u" 常年读 0，真正带电流的是 "Charger IQ0B"；
        // 无条件给 iq0u 加 20 分会让死的那路赢，A/W 就永远是 0.00。
        //
        // 反过来也不能直接把小电流整行丢掉：涓流充电真的会掉到 20mA 以下，
        // 丢掉会让 A 和 W 一起闪没（power = V × I）。所以是"不加分"而不是"跳过"，
        // 活跃的那一路即使这一秒读到 0.005 仍然靠自己的量级赢过其他归零的行。
        double nameScore = 0;
        if (amps >= 0.02) {
            NSString *n = name.lowercaseString;
            if ([n containsString:@"iq0u"]) {
                nameScore += 20;
            }
            if ([n containsString:@"charger"]) {
                nameScore += 10;
            }
            if ([n containsString:@"ibat"]) {
                nameScore += 15;
            }
        }
        double score = nameScore + amps;
        if (score > bestScore) {
            bestScore = score;
            best = row;
        }
    }
    return best;
}

static NSDictionary *SDPickWattSensor(NSArray<NSDictionary *> *rows) {
    NSDictionary *best = nil;
    double bestScore = -1;
    for (NSDictionary *row in rows) {
        NSString *name = row[@"name"];
        if (![name isKindOfClass:[NSString class]] || !SDNameIsWatt(name)) {
            continue;
        }
        double watts = [row[@"value"] doubleValue];
        if (watts < 0.05 || watts > 45.0) {
            continue;
        }
        NSString *n = name.lowercaseString;
        double score = 1;
        if ([n containsString:@"wq0u"]) {
            score += 20;
        }
        if ([n containsString:@"charger"]) {
            score += 10;
        }
        if (score > bestScore) {
            bestScore = score;
            best = row;
        }
    }
    return best;
}

// 传感器集合会随充电方式变（有线 / MagSafe / Qi 暴露的轨不一样，数量也会 27↔28 跳），
// 所以不是"只打一次"，而是"名字集合变了就再打一次"。值一直在变，只看名字，否则 1Hz 刷屏。
static void SDLogHIDOnce(NSString *kind, NSArray<NSDictionary *> *rows) {
    static NSMutableDictionary<NSString *, NSString *> *signatures;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        signatures = [NSMutableDictionary dictionary];
    });
    if (rows.count == 0) {
        return;
    }
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSDictionary *row in rows) {
        NSString *name = row[@"name"];
        if ([name isKindOfClass:[NSString class]]) {
            [names addObject:name];
        }
    }
    NSString *signature = [[names sortedArrayUsingSelector:@selector(compare:)]
        componentsJoinedByString:@"|"];
    if ([signatures[kind] isEqualToString:signature]) {
        return;
    }
    signatures[kind] = signature;

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSUInteger limit = MIN((NSUInteger)24, rows.count);
    for (NSUInteger i = 0; i < limit; i++) {
        NSDictionary *row = rows[i];
        [parts addObject:[NSString stringWithFormat:@"%@=%g", row[@"name"], [row[@"value"] doubleValue]]];
    }
    SDLog([NSString stringWithFormat:@"HID %@ (%lu): %@",
           kind, (unsigned long)rows.count, [parts componentsJoinedByString:@", "]]);
}

#pragma mark - IORegistry power service

static mach_port_t SDMainPort(void) {
    mach_port_t *mainPort = (mach_port_t *)SDSym("kIOMainPortDefault");
    if (!mainPort) {
        mainPort = (mach_port_t *)SDSym("kIOMasterPortDefault");
    }
    return mainPort ? *mainPort : 0;
}

static SDIOObject SDOpenPowerService(NSMutableString *diag, BOOL *restricted) {
    SDIOServiceMatchingFn matchingFn = (SDIOServiceMatchingFn)SDSym("IOServiceMatching");
    SDIOServiceGetMatchingServiceFn getFn = (SDIOServiceGetMatchingServiceFn)SDSym("IOServiceGetMatchingService");
    if (!matchingFn || !getFn) {
        *restricted = YES;
        [diag appendString:@"IOService matching symbols missing; "];
        return 0;
    }
    mach_port_t port = SDMainPort();
    NSArray<NSString *> *names = @[ @"AppleSmartBattery", @"IOPMPowerSource" ];
    for (NSString *name in names) {
        CFMutableDictionaryRef matching = matchingFn(name.UTF8String);
        if (!matching) {
            continue;
        }
        SDIOObject service = getFn(port, matching);
        if (service != 0) {
            [diag appendFormat:@"power service=%@; ", name];
            return service;
        }
    }
    [diag appendString:@"AppleSmartBattery/IOPMPowerSource missing; "];
    return 0;
}

static void SDDumpPowerKeysOnce(SDIOObject service) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SDIORegistryCreateCFPropertiesFn propsFn =
            (SDIORegistryCreateCFPropertiesFn)SDSym("IORegistryEntryCreateCFProperties");
        if (!propsFn || service == 0) {
            SDLog(@"power key dump skipped");
            return;
        }
        CFMutableDictionaryRef props = NULL;
        if (propsFn(service, &props, kCFAllocatorDefault, 0) != 0 || !props) {
            SDLog(@"IORegistryEntryCreateCFProperties failed");
            return;
        }
        NSDictionary *dict = (__bridge NSDictionary *)props;
        NSArray *keys = [[dict allKeys] sortedArrayUsingSelector:@selector(compare:)];
        SDLog([NSString stringWithFormat:@"power keys (%lu): %@", (unsigned long)keys.count, keys]);
        NSArray *interesting = @[
            @"Temperature", @"Voltage", @"Amperage", @"InstantAmperage",
            @"AdapterDetails", @"Current", @"IsCharging", @"AppleRawCurrentCapacity",
            @"WirelessCharging", @"ExternalConnected", @"CurrentCapacity", @"MaxCapacity"
        ];
        for (NSString *key in interesting) {
            id value = dict[key];
            if (value) {
                SDLog([NSString stringWithFormat:@"power.%@ = %@", key, value]);
            }
        }
        CFRelease(props);
    });
}

static NSNumber *SDCopyServiceNumber(SDIOObject service, NSString *key) {
    SDIORegistryCopyFn copyFn = (SDIORegistryCopyFn)SDSym("IORegistryEntryCreateCFProperty");
    if (!copyFn || service == 0) {
        return nil;
    }
    CFTypeRef value = copyFn(service, (__bridge CFStringRef)key, kCFAllocatorDefault, 0);
    if (!value) {
        return nil;
    }
    NSNumber *number = SDNumberFromCF(value);
    CFRelease(value);
    return number;
}

#pragma mark - IOPS

static NSDictionary *SDReadIOPSDescription(NSMutableString *diag, BOOL *restricted) {
    SDIOPSInfoFn infoFn = (SDIOPSInfoFn)SDSym("IOPSCopyPowerSourcesInfo");
    SDIOPSListFn listFn = (SDIOPSListFn)SDSym("IOPSCopyPowerSourcesList");
    SDIOPSDescFn descFn = (SDIOPSDescFn)SDSym("IOPSGetPowerSourceDescription");
    if (!infoFn || !listFn || !descFn) {
        *restricted = YES;
        [diag appendString:@"IOPS symbols missing; "];
        return nil;
    }
    CFTypeRef blob = infoFn();
    if (!blob) {
        *restricted = YES;
        [diag appendString:@"IOPSCopyPowerSourcesInfo nil; "];
        return nil;
    }
    NSDictionary *result = nil;
    CFArrayRef list = listFn(blob);
    if (list) {
        CFIndex count = CFArrayGetCount(list);
        // 完整 dump 一次所有 power source：IOPS 的 capacity 实测也是 raw 口径
        // （75 vs 状态栏 77），显示电量的真实来源得看完整字段。
        static dispatch_once_t dumpOnce;
        dispatch_once(&dumpOnce, ^{
            for (CFIndex i = 0; i < count; i++) {
                CFDictionaryRef descForDump = descFn(blob, CFArrayGetValueAtIndex(list, i));
                if (descForDump) {
                    SDLog([NSString stringWithFormat:@"IOPS source[%ld]: %@",
                           (long)i, (__bridge NSDictionary *)descForDump]);
                }
            }
        });
        for (CFIndex i = 0; i < count; i++) {
            CFDictionaryRef desc = descFn(blob, CFArrayGetValueAtIndex(list, i));
            if (!desc) {
                continue;
            }
            result = [(__bridge NSDictionary *)desc copy];
            if (result) {
                break;
            }
        }
        CFRelease(list);
    }
    CFRelease(blob);
    return result;
}

static NSNumber *SDReadAdapterWatts(NSMutableString *diag, BOOL *outDetailsPresent) {
    *outDetailsPresent = NO;
    SDIOPSAdapterFn adapterFn = (SDIOPSAdapterFn)SDSym("IOPSCopyExternalPowerAdapterDetails");
    if (!adapterFn) {
        return nil;
    }
    CFDictionaryRef details = adapterFn();
    if (!details) {
        return nil;
    }
    *outDetailsPresent = YES;
    NSNumber *watts = SDNumberFromCF(CFDictionaryGetValue(details, CFSTR("Watts")));
    if (watts) {
        [diag appendFormat:@"adapter Watts=%g; ", watts.doubleValue];
    }
    CFRelease(details);
    return watts;
}

#pragma mark - System-displayed battery percent & charging path

// BatteryCenter 是控制中心电池 UI 背后的私有框架：
//   BCBatteryDevice.percentCharge —— 用户实际看到的百分比（状态栏口径）
//   BCBatteryDevice.chargingType  —— 1=wired, 2=wireless（以真机日志为准）
// 个人自用 App，功能优先：私有框架直接 objc_getClass 摸，拿不到就退到下一级证据。
static id SDMsgSendObject(id target, SEL selector) {
    id (*fn)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    return fn(target, selector);
}

// IOPS / IORegistry 字典取数统一入口：非数值返回 NAN，范围由调用方判。
static double SDDoubleFromObject(id value) {
    if ([value isKindOfClass:[NSNumber class]]) {
        return ((NSNumber *)value).doubleValue;
    }
    return NAN;
}

static long SDMsgSendLong(id target, SEL selector) {
    long (*fn)(id, SEL) = (long (*)(id, SEL))objc_msgSend;
    return fn(target, selector);
}

static double SDMsgSendDouble(id target, SEL selector) {
    double (*fn)(id, SEL) = (double (*)(id, SEL))objc_msgSend;
    return fn(target, selector);
}

static void SDBatteryCenterRead(NSNumber **outPercent, NSInteger *outChargingType, NSMutableString *diag) {
    if (outPercent) { *outPercent = nil; }
    if (outChargingType) { *outChargingType = -1; }

    // objc_getClass 找不到未加载框架里的类 —— 必须先 dlopen 私有框架（首次就
    // 栽在这：class missing 其实是没加载）。类名 macOS/iOS 有差异，两个都试。
    static Class controllerClass = nil;
    static BOOL frameworkLoaded = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *paths[] = {
            "/System/Library/PrivateFrameworks/BatteryCenter.framework/BatteryCenter",
            "/System/Library/PrivateFrameworks/BatteryCenter.framework",
        };
        for (int i = 0; i < 2 && !frameworkLoaded; i++) {
            frameworkLoaded = dlopen(paths[i], RTLD_LAZY | RTLD_LOCAL) != NULL;
        }
        if (!frameworkLoaded) {
            return;
        }
        for (NSString *className in @[@"BCBatteryCenterController", @"BCBatteryDeviceController"]) {
            Class candidate = objc_getClass(className.UTF8String);
            if (candidate) {
                controllerClass = candidate;
                SDLog([NSString stringWithFormat:@"BatteryCenter class: %@", className]);
                break;
            }
        }
    });
    if (!frameworkLoaded) {
        [diag appendString:@"BatteryCenter dylib missing; "];
        return;
    }
    if (!controllerClass) {
        [diag appendString:@"BatteryCenter class missing; "];
        return;
    }

    static id controller = nil;
    static dispatch_once_t controllerOnce;
    dispatch_once(&controllerOnce, ^{
        SEL selectors[] = {
            sel_registerName("sharedController"),
            sel_registerName("centerController"),
            sel_registerName("new"),
        };
        for (int i = 0; i < 3 && !controller; i++) {
            // 私有类的选择器必须先探存在再调：unrecognized selector 是 NSException，
            // 没人接就是 SIGABRT —— 实测 BCBatteryDeviceController 不认 sharedController，崩过一次。
            if (class_getClassMethod(controllerClass, selectors[i]) == NULL) {
                continue;
            }
            @try {
                id (*msgClass)(Class, SEL) = (id (*)(Class, SEL))objc_msgSend;
                controller = msgClass(controllerClass, selectors[i]);
            } @catch (NSException *exception) {
                SDLog([NSString stringWithFormat:@"BatteryCenter %@ threw %@",
                       NSStringFromSelector(selectors[i]), exception.name]);
            }
        }
        if (!controller) {
            SDLog(@"BatteryCenter controller unavailable");
        }
    });
    if (!controller) {
        [diag appendString:@"BatteryCenter controller nil; "];
        return;
    }

    // 属性名 macOS 是 batteries，iOS 可能叫 devices —— 两个都探。
    NSArray *batteries = nil;
    for (NSString *key in @[@"batteries", @"devices"]) {
        SEL listSelector = sel_registerName(key.UTF8String);
        if (class_getInstanceMethod(object_getClass(controller), listSelector) == NULL) {
            continue;
        }
        @try {
            batteries = SDMsgSendObject(controller, listSelector);
        } @catch (NSException *exception) {
            continue;
        }
        if ([batteries isKindOfClass:[NSArray class]]) {
            break;
        }
        batteries = nil;
    }
    if (batteries.count == 0) {
        [diag appendString:@"BatteryCenter batteries empty; "];
        return;
    }
    id device = batteries.firstObject;

    NSInteger chargingType = -1;
    double percent = NAN;
    SEL typeSelector = sel_registerName("chargingType");
    SEL percentSelector = sel_registerName("percentCharge");
    @try {
        if (class_getInstanceMethod(object_getClass(device), typeSelector) != NULL) {
            chargingType = SDMsgSendLong(device, typeSelector);
        }
        if (class_getInstanceMethod(object_getClass(device), percentSelector) != NULL) {
            percent = SDMsgSendDouble(device, percentSelector);
        }
    } @catch (NSException *exception) {
        [diag appendFormat:@"BatteryCenter read threw %@; ", exception.name];
        return;
    }
    if (chargingType < 0 && !isfinite(percent)) {
        [diag appendString:@"BatteryCenter no data; "];
        return;
    }

    if (outChargingType) { *outChargingType = chargingType; }
    if (outPercent && isfinite(percent) && percent >= 0 && percent <= 1) {
        *outPercent = @(percent);
    }
    // 值变化才打，避免 1Hz 刷屏。
    static NSInteger lastLoggedType = -2;
    static double lastLoggedPercent = -1;
    if (chargingType != lastLoggedType || fabs(percent - lastLoggedPercent) >= 0.005) {
        lastLoggedType = chargingType;
        lastLoggedPercent = percent;
        SDLog([NSString stringWithFormat:@"BatteryCenter percentCharge=%.0f%% chargingType=%ld",
               percent * 100, (long)chargingType]);
    }
}

// 系统状态栏的百分比来自 powerd 的滤波值，不是 UIDevice.batteryLevel 那个原始
// 电量计读数（两者充电时会差 1-2%）。优先级（每级都打日志，真机一对照就知道
// 哪条链和状态栏一致）：
//   1. BatteryCenter percentCharge（控制中心 UI 的直接数据源）
//   2. AppleSmartBattery CurrentCapacity/MaxCapacity（iOS 上就是 0-100 的滤波值）
//   3. IOPS Current/Max Capacity
//   4. nil → Swift 端回退 UIDevice.batteryLevel
static NSNumber *SDDisplayBatteryLevel(
    NSNumber *batteryCenterPercent,
    NSDictionary *iops,
    SDIOObject service,
    NSString **outSource,
    NSMutableString *diag
) {
    double bc = batteryCenterPercent.doubleValue;
    if (batteryCenterPercent && isfinite(bc) && bc >= 0 && bc <= 1) {
        if (outSource) { *outSource = @"BatteryCenter percentCharge"; }
        [diag appendFormat:@"battery display%%=%.0f (BatteryCenter); ", bc * 100];
        return @(bc);
    }
    if (service != 0) {
        NSNumber *currentNumber = SDCopyServiceNumber(service, @"CurrentCapacity");
        NSNumber *maxNumber = SDCopyServiceNumber(service, @"MaxCapacity");
        double rawCurrent = currentNumber.doubleValue;
        double rawMax = maxNumber.doubleValue;
        if (currentNumber && maxNumber && rawMax > 0 && rawCurrent >= 0 && rawCurrent <= rawMax) {
            if (outSource) { *outSource = @"AppleSmartBattery Current/MaxCapacity"; }
            [diag appendFormat:@"battery display%%=%.0f (ASB %.0f/%.0f); ",
                             (rawCurrent / rawMax) * 100, rawCurrent, rawMax];
            return @(MIN(rawCurrent / rawMax, 1.0));
        }
        [diag appendString:@"ASB Current/Max missing; "];
    }
    double current = SDDoubleFromObject(iops[@"Current Capacity"]);
    double max = SDDoubleFromObject(iops[@"Max Capacity"]);
    if (isfinite(current) && isfinite(max) && max > 0 && current >= 0 && current <= max) {
        if (outSource) { *outSource = @"IOPS Current/Max Capacity"; }
        [diag appendFormat:@"battery display%%=%.0f (IOPS %.0f/%.0f); ",
                         (current / max) * 100, current, max];
        return @(MIN(current / max, 1.0));
    }
    [diag appendString:@"battery display% missing; "];
    return nil;
}

// 有线证据（全部来自实测会话，别再用"任何 ≥4.6V = 输入侧"——那条被证伪：
// 无线 Qi2 15W 时电池侧充电轨 VQ0u 正常爬到 4.43-4.62V，刚好跨过 4.6 阈值）：
//   a) Q1 电轨（或 vbus）≥4.0V —— 有线 PD 实测 9.8V、5V 适配器 ~4.8V；
//      无线时该轨读 ~0.005V（死），判别度巨大。
//   b) 任何电压行 >5.5V —— 有线 PD 15V 会话里 VQ0u 读过 14.8V；
//      无线整机不存在 >5V 的轨（Qi2 15W = ~4.5V × 3A 全在电池侧）。
// 返回 >0 即有线证据成立（取证据电压的最大值，仅用于日志）。
static double SDWiredRailEvidence(NSArray<NSDictionary *> *rows) {
    double evidenceVolts = 0;
    for (NSDictionary *row in rows) {
        NSString *name = row[@"name"];
        if (![name isKindOfClass:[NSString class]] || !SDNameIsVoltage(name)) {
            continue;
        }
        NSNumber *value = SDVoltsFromRaw([row[@"value"] doubleValue]);
        if (!value) {
            continue;
        }
        double volts = value.doubleValue;
        NSString *n = name.lowercaseString;
        NSString *rail = SDRailID(name);
        if (volts > 5.5) {
            evidenceVolts = MAX(evidenceVolts, volts);
        }
        if (([n containsString:@"vbus"] || [rail isEqualToString:@"Q1"]) && volts >= 4.0) {
            evidenceVolts = MAX(evidenceVolts, volts);
        }
    }
    return evidenceVolts;
}

// AppleSmartBattery 偶尔会发布 WirelessCharging；多数系统不发布，读不到就当 NO。
static BOOL SDWirelessChargingFlag(SDIOObject service) {
    if (service == 0) {
        return NO;
    }
    NSNumber *flag = SDCopyServiceNumber(service, @"WirelessCharging");
    return flag != nil && flag.boolValue;
}

static BOOL SDIOPSIsExternal(NSDictionary *iops) {
    id state = iops[@"Power Source State"];
    if ([state isKindOfClass:[NSString class]] && [(NSString *)state isEqualToString:@"AC Power"]) {
        return YES;
    }
    return SDDoubleFromObject(iops[@"Is Charging"]) == 1;
}

// 有线 / 无线分类。证据优先级（iOS 没有公开 API；实测见 AGENTS.md）：
//   1. BatteryCenter chargingType：1=wired, 2=wireless（控制中心同款数据源，权威）
//   2. AppleSmartBattery WirelessCharging=YES（多数系统不发布）
//   3. 输入侧电轨 ≥4.6V（电池组满电 ≤4.55V，≥4.6V 只可能是 USB/PD 输入侧）
//   4. 插着电且 HID 电气读数活着、连续 3 帧没有任何有线证据 → 无线
//      （实测无线充电时输入轨整条不存在；VQ1u 有线时也会单帧缺席，所以要 3 帧）
// 注意：IOPSCopyExternalPowerAdapterDetails 在 MagSafe/Qi2 无线时同样返回
// 15W —— "adapter 枚举 = 有线" 已被实测证伪，这里绝不能用它当有线证据。
static NSString *SDClassifyChargingPath(
    BOOL external,
    double wiredRailVolts,
    NSInteger batteryCenterChargingType,
    BOOL wirelessFlag,
    BOOL hidElectricalsAvailable,
    NSMutableString *diag
) {
    static NSString *latched = nil;
    static NSInteger noWiredEvidenceFrames = 0;
    static BOOL wasExternal = NO;

    if (!external) {
        wasExternal = NO;
        noWiredEvidenceFrames = 0;
        latched = nil;
        return nil;
    }
    if (!wasExternal) {
        // 新一次插入：清掉上一会话的记忆。
        noWiredEvidenceFrames = 0;
        latched = nil;
    }
    wasExternal = YES;

    NSString *path = nil;
    NSString *reason = nil;
    if (batteryCenterChargingType == 1) {
        path = @"wired";
        reason = @"BatteryCenter type=1";
        noWiredEvidenceFrames = 0;
    } else if (batteryCenterChargingType == 2) {
        path = @"wireless";
        reason = @"BatteryCenter type=2";
        noWiredEvidenceFrames = 0;
    } else if (wirelessFlag) {
        path = @"wireless";
        reason = @"AppleSmartBattery flag";
        noWiredEvidenceFrames = 0;
    } else if (wiredRailVolts > 0) {
        path = @"wired";
        reason = @"Q1/vbus ≥4V or rail >5.5V";
        noWiredEvidenceFrames = 0;
    } else if (hidElectricalsAvailable) {
        noWiredEvidenceFrames++;
        if (noWiredEvidenceFrames >= 3) {
            path = @"wireless";
            reason = @"no wired evidence 3+ frames";
        }
        // 不足 3 帧的缺席可能是瞬时丢失，保持 latched。
        if (!path) {
            path = latched;
        }
    } else {
        // HID 电气整体拿不到：缺席不构成证据，保持上次结果或 unknown。
        path = latched;
    }
    latched = path;
    [diag appendFormat:@"charging path=%@ (via %@; wired rail=%.2f V; wireless flag=%d); ",
                     path ?: @"unknown", reason ?: @"latched", wiredRailVolts, wirelessFlag];
    return path;
}

#pragma mark - Thermal list

static NSArray<SDHIDSensor *> *SDReadHIDThermal(NSMutableString *diag, BOOL *restricted) {
    NSArray<NSDictionary *> *rows = nil;
    int pages[2] = { 0xff00, 0xff05 };
    for (int i = 0; i < 2; i++) {
        rows = SDHIDReadSamples(pages[i], 5, kSDIOHIDEventTypeTemperature, kSDIOHIDTemperatureField, diag, restricted);
        if (rows.count > 0) {
            [diag appendFormat:@"HID thermal: %lu sensors (matching 0x%x/5); ",
             (unsigned long)rows.count, pages[i]];
            break;
        }
    }
    if (rows.count == 0) {
        [diag appendString:@"HID thermal returned 0 sensors; "];
        return @[];
    }

    NSMutableArray<SDHIDSensor *> *sensors = [NSMutableArray array];
    for (NSDictionary *row in rows) {
        double celsius = [row[@"value"] doubleValue];
        if (celsius < -40.0 || celsius > 120.0) {
            continue;
        }
        SDHIDSensor *sensor = [[SDHIDSensor alloc] init];
        sensor.name = row[@"name"];
        sensor.celsius = celsius;
        [sensors addObject:sensor];
    }
    return [sensors copy];
}

static NSNumber *SDBatteryCelsiusFromHID(NSArray<SDHIDSensor *> *hid, NSString **outSource) {
    SDHIDSensor *best = nil;
    NSInteger bestRank = NSIntegerMax;
    for (SDHIDSensor *sensor in hid) {
        NSInteger rank = SDRankBatteryTemp(sensor.name);
        if (rank != NSNotFound && rank < bestRank) {
            bestRank = rank;
            best = sensor;
        }
    }
    if (!best) {
        return nil;
    }
    if (outSource) {
        *outSource = best.name;
    }
    return @(best.celsius);
}

#pragma mark - CPU usage (Mach, not temperature)

static NSNumber *SDReadCPUUsage(NSMutableString *diag, BOOL *restricted) {
    natural_t cpuCount = 0;
    processor_info_array_t infoArray = NULL;
    mach_msg_type_number_t infoCount = 0;
    kern_return_t kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &cpuCount, &infoArray, &infoCount);
    if (kr != KERN_SUCCESS || infoArray == NULL || cpuCount == 0) {
        *restricted = YES;
        [diag appendFormat:@"host_processor_info failed kr=%d; ", kr];
        return nil;
    }

    processor_cpu_load_info_t load = (processor_cpu_load_info_t)infoArray;
    static processor_cpu_load_info_t previous = NULL;
    static natural_t previousCount = 0;
    static BOOL hasPrevious = NO;

    NSNumber *result = nil;
    if (hasPrevious && previous && previousCount == cpuCount) {
        uint64_t usedDelta = 0;
        uint64_t totalDelta = 0;
        for (natural_t i = 0; i < cpuCount; i++) {
            uint64_t user = load[i].cpu_ticks[CPU_STATE_USER] - previous[i].cpu_ticks[CPU_STATE_USER];
            uint64_t system = load[i].cpu_ticks[CPU_STATE_SYSTEM] - previous[i].cpu_ticks[CPU_STATE_SYSTEM];
            uint64_t nice = load[i].cpu_ticks[CPU_STATE_NICE] - previous[i].cpu_ticks[CPU_STATE_NICE];
            uint64_t idle = load[i].cpu_ticks[CPU_STATE_IDLE] - previous[i].cpu_ticks[CPU_STATE_IDLE];
            usedDelta += user + system + nice;
            totalDelta += user + system + nice + idle;
        }
        if (totalDelta > 0) {
            double usage = (double)usedDelta / (double)totalDelta;
            if (usage < 0) {
                usage = 0;
            }
            if (usage > 1) {
                usage = 1;
            }
            result = @(usage);
        }
    }

    size_t bytes = sizeof(processor_cpu_load_info_data_t) * cpuCount;
    if (!previous || previousCount != cpuCount) {
        free(previous);
        previous = (processor_cpu_load_info_t)malloc(bytes);
        previousCount = cpuCount;
    }
    if (previous) {
        memcpy(previous, load, bytes);
        hasPrevious = YES;
    }

    vm_deallocate(mach_task_self(), (vm_address_t)infoArray, sizeof(integer_t) * infoCount);
    if (!result) {
        [diag appendString:@"CPU usage waiting for second sample; "];
    }
    return result;
}

#pragma mark - Public

@implementation ThermalReader

+ (SDNativeReading *)readOnce {
    SDNativeReading *reading = [[SDNativeReading alloc] init];
    NSMutableString *diag = [NSMutableString string];

#if TARGET_OS_SIMULATOR
    reading.diagnosticLine = @"simulator: native IOKit/HID skipped";
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSLog(@"[SensorDeck] %@", reading.diagnosticLine);
    });
    return reading;
#else
    BOOL powerRestricted = NO;
    SDIOObject powerService = SDOpenPowerService(diag, &powerRestricted);
    if (powerService != 0) {
        SDDumpPowerKeysOnce(powerService);
    }

    NSNumber *battery = nil;
    NSString *batterySource = nil;
    if (powerService != 0) {
        NSNumber *rawTemp = SDCopyServiceNumber(powerService, @"Temperature");
        if (!rawTemp) {
            rawTemp = SDCopyServiceNumber(powerService, @"AppleRawBatteryTemperature");
        }
        if (rawTemp) {
            NSString *rule = nil;
            battery = SDCelsiusFromBatteryRaw(rawTemp.doubleValue, &rule);
            if (battery) {
                batterySource = @"AppleSmartBattery";
                [diag appendFormat:@"battery °C=%.1f (raw=%g, %@) via AppleSmartBattery; ",
                 battery.doubleValue, rawTemp.doubleValue, rule];
            }
        }
    }

    BOOL iopsRestricted = NO;
    NSDictionary *iops = SDReadIOPSDescription(diag, &iopsRestricted);
    if (!battery && iops[@"Temperature"]) {
        NSString *rule = nil;
        battery = SDCelsiusFromBatteryRaw([iops[@"Temperature"] doubleValue], &rule);
        if (battery) {
            batterySource = @"IOPS";
            [diag appendFormat:@"battery °C=%.1f via IOPS; ", battery.doubleValue];
        }
    }

    BOOL hidRestricted = NO;
    NSArray<SDHIDSensor *> *hid = SDReadHIDThermal(diag, &hidRestricted);
    reading.hidSensors = hid;
    reading.hidStatus = SDStatusFromAttempt(hidRestricted, hid.count > 0);

    if (!battery) {
        NSString *hidSource = nil;
        battery = SDBatteryCelsiusFromHID(hid, &hidSource);
        if (battery) {
            batterySource = hidSource;
            [diag appendFormat:@"battery °C=%.1f via HID '%@'; ", battery.doubleValue, hidSource];
        }
    }
    reading.batteryCelsius = battery;
    reading.batteryTemperatureSource = batterySource;
    reading.batteryTemperatureStatus = SDStatusFromAttempt(powerRestricted && hidRestricted, battery != nil);

    BOOL electricalRestricted = powerRestricted;
    NSArray<NSDictionary *> *hidVolts = SDHIDReadSamples(
        0xff08, 3, kSDIOHIDEventTypePower, kSDIOHIDPowerField, diag, &electricalRestricted
    );
    NSArray<NSDictionary *> *hidAmps = SDHIDReadSamples(
        0xff08, 2, kSDIOHIDEventTypePower, kSDIOHIDPowerField, diag, &electricalRestricted
    );
    SDLogHIDOnce(@"voltage", hidVolts);
    SDLogHIDOnce(@"current", hidAmps);

    NSNumber *voltage = nil;
    NSString *voltageSource = nil;
    NSNumber *current = nil;
    NSString *currentSource = nil;

    NSNumber *registryVoltage = SDCopyServiceNumber(powerService, @"Voltage");
    if (registryVoltage) {
        voltage = SDVoltsFromRaw(registryVoltage.doubleValue);
        if (voltage) {
            voltageSource = @"AppleSmartBattery.Voltage";
        }
    }
    if (!voltage && iops[@"Voltage"]) {
        voltage = SDVoltsFromRaw([iops[@"Voltage"] doubleValue]);
        if (voltage) {
            voltageSource = @"IOPS.Voltage";
        }
    }

    NSNumber *registryCurrent = SDCopyServiceNumber(powerService, @"InstantAmperage");
    if (!registryCurrent) {
        registryCurrent = SDCopyServiceNumber(powerService, @"Amperage");
    }
    if (registryCurrent) {
        current = SDAmpsFromRaw(registryCurrent.doubleValue);
        if (current) {
            currentSource = @"AppleSmartBattery.InstantAmperage";
        }
    }
    if (!current && iops[@"Current"]) {
        current = SDAmpsFromRaw([iops[@"Current"] doubleValue]);
        if (current) {
            currentSource = @"IOPS.Current";
        }
    }

    NSDictionary *chargerV = SDPickChargerVoltage(hidVolts);
    NSDictionary *packV = SDPickPackVoltage(hidVolts);
    NSDictionary *chargerI = SDPickChargerCurrent(hidAmps);
    NSDictionary *wattRow = SDPickWattSensor(hidVolts);
    if (!wattRow) {
        wattRow = SDPickWattSensor(hidAmps);
    }

    if (!current && chargerI) {
        current = SDAmpsFromRaw([chargerI[@"value"] doubleValue]);
        currentSource = chargerI[@"name"];
    }

    // 先定电流，再在同一条电轨上找电压。
    // 不这么做的话，某一帧 VQ1u（输入侧 9.8V）缺席就会静默退回 PMU VP0u（电池组 4.1V），
    // 电压在两条轨之间来回跳，而 P=V*I 一会儿算输入功率一会儿是跨轨的无意义乘积。
    NSString *currentRail = currentSource ? SDRailID(currentSource) : nil;
    NSDictionary *railV = nil;
    double railVolts = -1;
    if (currentRail) {
        for (NSDictionary *row in hidVolts) {
            NSString *name = row[@"name"];
            if (![name isKindOfClass:[NSString class]] || !SDNameIsVoltage(name)) {
                continue;
            }
            NSString *rail = SDRailID(name);
            if (!rail || ![rail isEqualToString:currentRail]) {
                continue;
            }
            NSNumber *volts = SDVoltsFromRaw([row[@"value"] doubleValue]);
            if (volts && volts.doubleValue > railVolts) {
                railVolts = volts.doubleValue;
                railV = row;
            }
        }
    }

    BOOL voltagePairsWithCurrent = NO;
    if (!voltage && railV) {
        voltage = @(railVolts);
        voltageSource = railV[@"name"];
        voltagePairsWithCurrent = YES;
    }
    if (!voltage && chargerV) {
        voltage = SDVoltsFromRaw([chargerV[@"value"] doubleValue]);
        voltageSource = chargerV[@"name"];
    }
    if (!voltage && packV) {
        voltage = SDVoltsFromRaw([packV[@"value"] doubleValue]);
        voltageSource = packV[@"name"];
    }

    // 只有 V 和 I 在同一条电轨上才算功耗。跨轨相乘（例如输入侧电压 × 电池侧电流）
    // 得到的数看着很合理，但不对应任何真实电路，宁可显示 —。
    NSNumber *power = nil;
    if (voltage && current && voltagePairsWithCurrent) {
        power = @(voltage.doubleValue * current.doubleValue);
        [diag appendFormat:@"P=V*I on rail %@; ", currentRail];
    } else if (voltage && current) {
        [diag appendFormat:@"P skipped: V(%@) and I(%@) on different rails; ",
                           voltageSource, currentSource];
    }

    // WQ0u 不是瞬时功率：实测它每秒涨约 1.5 然后在 ~14 处回绕归零（锯齿波），
    // 是累积量或滚动寄存器。绝对不能拿它当瓦特显示，只留作诊断。
    if (wattRow) {
        [diag appendFormat:@"HID %@=%g (counter, not watts); ",
                           wattRow[@"name"], [wattRow[@"value"] doubleValue]];
    }
    if (packV && chargerV) {
        NSNumber *packVolts = SDVoltsFromRaw([packV[@"value"] doubleValue]);
        if (packVolts) {
            [diag appendFormat:@"pack %@=%.2f V; ", packV[@"name"], packVolts.doubleValue];
        }
    }

    reading.voltageVolts = voltage;
    reading.voltageSource = voltageSource;
    reading.voltageStatus = SDStatusFromAttempt(electricalRestricted, voltage != nil);
    reading.currentAmps = current;
    reading.currentSource = currentSource;
    reading.currentStatus = SDStatusFromAttempt(electricalRestricted, current != nil);
    reading.powerWatts = power;

    BOOL adapterDetailsPresent = NO;
    reading.adapterWatts = SDReadAdapterWatts(diag, &adapterDetailsPresent);

    // "是否插着电"的三路证据：IOPS 状态、适配器枚举、AppleSmartBattery ExternalConnected。
    // adapter details 只证明"插着电"，不证明"有线"（无线时同样枚举出 15W）。
    BOOL external = SDIOPSIsExternal(iops) || adapterDetailsPresent;
    if (!external && powerService != 0) {
        NSNumber *externalConnected = SDCopyServiceNumber(powerService, @"ExternalConnected");
        external = externalConnected != nil && externalConnected.boolValue;
    }

    NSNumber *batteryCenterPercent = nil;
    NSInteger batteryCenterChargingType = -1;
    SDBatteryCenterRead(&batteryCenterPercent, &batteryCenterChargingType, diag);

    NSString *batteryLevelSource = nil;
    reading.displayBatteryLevel = SDDisplayBatteryLevel(
        batteryCenterPercent, iops, powerService, &batteryLevelSource, diag
    );
    reading.displayBatteryLevelSource = batteryLevelSource;
    BOOL hidElectricalsAvailable = hidVolts.count > 0 || hidAmps.count > 0;
    reading.chargingPath = SDClassifyChargingPath(
        external,
        SDWiredRailEvidence(hidVolts),
        batteryCenterChargingType,
        SDWirelessChargingFlag(powerService),
        hidElectricalsAvailable,
        diag
    );

    if (voltage) {
        [diag appendFormat:@"V=%.2f (%@); ", voltage.doubleValue, voltageSource];
    } else {
        [diag appendString:@"voltage missing; "];
    }
    if (current) {
        [diag appendFormat:@"I=%.3f A (%@); ", current.doubleValue, currentSource];
    } else {
        [diag appendString:@"current missing; "];
    }
    if (power) {
        [diag appendFormat:@"P=%.2f W; ", power.doubleValue];
    }

    BOOL cpuRestricted = NO;
    NSNumber *cpu = SDReadCPUUsage(diag, &cpuRestricted);
    reading.cpuUsage = cpu;
    reading.cpuStatus = SDStatusFromAttempt(cpuRestricted, cpu != nil);

    if (powerService != 0) {
        SDIOObjectReleaseFn releaseFn = (SDIOObjectReleaseFn)SDSym("IOObjectRelease");
        if (releaseFn) {
            releaseFn(powerService);
        }
    }

    if (diag.length == 0) {
        [diag appendString:@"native read complete"];
    }
    reading.diagnosticLine = [diag copy];

    static NSString *lastLog;
    if (![lastLog isEqualToString:reading.diagnosticLine]) {
        lastLog = reading.diagnosticLine;
        SDLog(reading.diagnosticLine);
    }
    return reading;
#endif
}

@end
