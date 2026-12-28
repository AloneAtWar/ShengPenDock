// SPDX-License-Identifier: BSD-2-Clause-Patent
// Clean-room native macOS Menu Bar app & CLI companion (v1.0.0) for Xiaomi
// Focus Pen 1st-Gen (M80p, VID 0x0022 PID 0x4D80) on Xiaomi Pad 6S Pro
// (UniXNU-sheng macOS 27.3).
//
// Modes:
//   ShengPenDock (default / .app launch)     Native macOS Menu Bar app (LSUIElement)
//   sheng-pen-dock --status | --once         Print dock, BLE HID, and kernel [pen] status
//   sheng-pen-dock --pair [--mac ...]        Headless CoreBluetooth pairing helper
//   sheng-pen-dock --daemon                  Headless auto-pair daemon
//   sheng-pen-dock --help                    Show usage

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/hid/IOHIDManager.h>
#import <IOKit/hid/IOHIDUsageTables.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/ps/IOPowerSources.h>
#import <UserNotifications/UserNotifications.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <math.h>
#import <objc/message.h>
#import <os/lock.h>
#import <signal.h>
#import <stdatomic.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <time.h>
#import <unistd.h>

#import "ShengPenDockCore.h"
#import "ShengPenSettingsCore.h"

static const uint32_t kPenVidXiaomi = 0x0022u;
static const uint32_t kPenPidM80p   = 0x4d80u;
static const uint32_t kPenPidP81c   = 0x4d81u;

// Fixed-width Scheme D menu bar slot (26 pt container hosting 22x18 pt @2x image)
static const CGFloat kStatusItemFixedLength = 26.0;

// v3.0.0 NSUserDefaults keys
static NSString *const kPrefProfileStoreV3      = @"ShengPenProfileStoreV3";
static NSString *const kPrefShowBatteryPercent  = @"ShowBatteryPercent";
static NSString *const kPrefEnableNotifications = @"EnableNotifications";
static NSString *const kPrefEnableFocusAirMouse = @"EnableFocusAirMouse";
static NSString *const kLaunchAgentLabel        = @"com.unixnu.sheng-pen-dock";

// Legacy v2.2.0 NSUserDefaults keys (read-only for seamless one-time migration)
static NSString *const kLegacyPrefScrollMode        = @"ScrollMode";
static NSString *const kLegacyPrefNaturalScroll     = @"NaturalScroll";
static NSString *const kLegacyPrefInertiaEnabled    = @"InertiaEnabled";
static NSString *const kLegacyPrefScrollSensitivity = @"ScrollSensitivity";
static NSString *const kLegacyPrefDragThresholdPx   = @"DragThresholdPx";
static NSString *const kLegacyPrefLowerKeyAction    = @"LowerKeyAction";
static NSString *const kLegacyPrefUpperKeyAction    = @"UpperKeyAction";
static NSString *const kLegacyPrefFocusKeyAction    = @"FocusKeyAction";
static NSString *const kLegacyPrefBypassBundles     = @"BypassBundles";

static int gInstanceLockFd = -1;

// ============================================================================
// Monotonic Clocks & Single-Instance flock Guard
// ============================================================================

static uint64_t monotonicNowMs(void) {
    return (uint64_t)(NSProcessInfo.processInfo.systemUptime * 1000.0);
}

static uint64_t monotonicNowNs(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static BOOL acquireSingleInstanceLock(void) {
    if (gInstanceLockFd >= 0) return YES;
    NSString *cachesDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches"];
    [[NSFileManager defaultManager] createDirectoryAtPath:cachesDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    NSString *lockPath = [cachesDir stringByAppendingPathComponent:@"com.unixnu.sheng-pen-dock.lock"];
    int fd = open(lockPath.fileSystemRepresentation, O_CREAT | O_RDWR, 0600);
    if (fd < 0) return YES;
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        close(fd);
        return NO;
    }
    char pidBuf[32];
    int len = snprintf(pidBuf, sizeof(pidBuf), "%d\n", (int)getpid());
    if (ftruncate(fd, 0) == 0 && len > 0) {
        ssize_t written = write(fd, pidBuf, (size_t)len);
        (void)written;
    }
    gInstanceLockFd = fd;
    return YES;
}

static void releaseSingleInstanceLock(void) {
    if (gInstanceLockFd >= 0) {
        flock(gInstanceLockFd, LOCK_UN);
        close(gInstanceLockFd);
        gInstanceLockFd = -1;
    }
}

// ============================================================================
// Profile Store JSON Persistence & One-Time v2.2.0 Migration
// ============================================================================

static NSString *utf8StringOrEmpty(const char *s) {
    if (!s || !s[0]) return @"";
    NSString *str = [NSString stringWithUTF8String:s];
    return str ?: @"";
}

static NSDictionary *serializeProfileToDict(const ShengPenProfile *p) {
    NSMutableArray *keysArr = [NSMutableArray arrayWithCapacity:3];
    for (int s = (int)SHENG_PEN_KEY_LOWER; s < (int)SHENG_PEN_KEY_SLOTS; ++s) {
        [keysArr addObject:@{
            @"slot": @(s),
            @"shortAction": @((NSInteger)p->keys[s].shortAction),
            @"shortTargetProfileId": utf8StringOrEmpty(p->keys[s].shortTargetProfileId),
            @"longAction": @((NSInteger)p->keys[s].longAction),
            @"longTargetProfileId": utf8StringOrEmpty(p->keys[s].longTargetProfileId)
        }];
    }
    return @{
        @"id": utf8StringOrEmpty(p->id),
        @"name": utf8StringOrEmpty(p->name),
        @"builtin": @(p->builtin != 0u),
        @"longPressMs": @(p->longPressMs),
        @"keys": keysArr,
        @"scrollMode": @((NSInteger)p->scrollMode),
        @"naturalScroll": @(p->naturalScroll != 0u),
        @"momentumEnabled": @(p->momentumEnabled != 0u),
        @"scrollSpeed": @(p->scrollSpeed),
        @"dragThresholdPx": @(p->dragThresholdPx),
        @"bypassBundles": utf8StringOrEmpty(p->bypassBundles),
        @"kernelFeel": @{
            @"syncEnabled": @(p->kernelFeel.syncEnabled != 0u),
            @"hoverMove": @(p->kernelFeel.hoverMove),
            @"liftDrop": @(p->kernelFeel.liftDrop),
            @"tapSlop": @(p->kernelFeel.tapSlop),
            @"pmax": @(p->kernelFeel.pmax)
        }
    };
}

static BOOL deserializeProfileFromDict(NSDictionary *dict, ShengPenProfile *outProfile) {
    if (![dict isKindOfClass:[NSDictionary class]] || !outProfile) return NO;
    NSString *pid = [dict[@"id"] isKindOfClass:[NSString class]] ? dict[@"id"] : nil;
    if (!pid || pid.length == 0) return NO;

    if ([pid isEqualToString:@SHENG_PEN_PROFILE_ID_DRAWING]) {
        sheng_pen_profile_init_drawing(outProfile);
    } else {
        sheng_pen_profile_init_tablet(outProfile);
    }

    sheng_pen_copy_str(outProfile->id, sizeof(outProfile->id), pid.UTF8String);
    if ([dict[@"name"] isKindOfClass:[NSString class]]) {
        sheng_pen_copy_str(outProfile->name, sizeof(outProfile->name), [(NSString *)dict[@"name"] UTF8String]);
    }
    if ([dict[@"builtin"] isKindOfClass:[NSNumber class]]) {
        outProfile->builtin = [(NSNumber *)dict[@"builtin"] boolValue] ? 1u : 0u;
    } else {
        outProfile->builtin = ([pid isEqualToString:@SHENG_PEN_PROFILE_ID_TABLET] ||
                               [pid isEqualToString:@SHENG_PEN_PROFILE_ID_DRAWING]) ? 1u : 0u;
    }
    if ([dict[@"longPressMs"] isKindOfClass:[NSNumber class]]) {
        outProfile->longPressMs = [(NSNumber *)dict[@"longPressMs"] unsignedIntValue];
    }

    NSArray *keysArr = [dict[@"keys"] isKindOfClass:[NSArray class]] ? dict[@"keys"] : nil;
    if (keysArr) {
        for (id item in keysArr) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *kd = (NSDictionary *)item;
            if (![kd[@"slot"] isKindOfClass:[NSNumber class]]) continue;
            int slot = [(NSNumber *)kd[@"slot"] intValue];
            if (slot <= (int)SHENG_PEN_KEY_NONE || slot >= (int)SHENG_PEN_KEY_SLOTS) continue;
            if ([kd[@"shortAction"] isKindOfClass:[NSNumber class]]) {
                outProfile->keys[slot].shortAction = sheng_pen_sanitize_action([(NSNumber *)kd[@"shortAction"] intValue]);
            }
            if ([kd[@"shortTargetProfileId"] isKindOfClass:[NSString class]]) {
                sheng_pen_copy_str(outProfile->keys[slot].shortTargetProfileId,
                                   sizeof(outProfile->keys[slot].shortTargetProfileId),
                                   [(NSString *)kd[@"shortTargetProfileId"] UTF8String]);
            }
            if ([kd[@"longAction"] isKindOfClass:[NSNumber class]]) {
                outProfile->keys[slot].longAction = sheng_pen_sanitize_action([(NSNumber *)kd[@"longAction"] intValue]);
            }
            if ([kd[@"longTargetProfileId"] isKindOfClass:[NSString class]]) {
                sheng_pen_copy_str(outProfile->keys[slot].longTargetProfileId,
                                   sizeof(outProfile->keys[slot].longTargetProfileId),
                                   [(NSString *)kd[@"longTargetProfileId"] UTF8String]);
            }
        }
    }

    if ([dict[@"scrollMode"] isKindOfClass:[NSNumber class]]) {
        outProfile->scrollMode = sheng_pen_sanitize_scroll_mode([(NSNumber *)dict[@"scrollMode"] intValue]);
    }
    if ([dict[@"naturalScroll"] isKindOfClass:[NSNumber class]]) {
        outProfile->naturalScroll = [(NSNumber *)dict[@"naturalScroll"] boolValue] ? 1u : 0u;
    }
    if ([dict[@"momentumEnabled"] isKindOfClass:[NSNumber class]]) {
        outProfile->momentumEnabled = [(NSNumber *)dict[@"momentumEnabled"] boolValue] ? 1u : 0u;
    }
    if ([dict[@"scrollSpeed"] isKindOfClass:[NSNumber class]]) {
        outProfile->scrollSpeed = [(NSNumber *)dict[@"scrollSpeed"] doubleValue];
    }
    if ([dict[@"dragThresholdPx"] isKindOfClass:[NSNumber class]]) {
        outProfile->dragThresholdPx = [(NSNumber *)dict[@"dragThresholdPx"] doubleValue];
    }
    if ([dict[@"bypassBundles"] isKindOfClass:[NSString class]]) {
        sheng_pen_copy_str(outProfile->bypassBundles, sizeof(outProfile->bypassBundles),
                           [(NSString *)dict[@"bypassBundles"] UTF8String]);
    }

    NSDictionary *kf = [dict[@"kernelFeel"] isKindOfClass:[NSDictionary class]] ? dict[@"kernelFeel"] : nil;
    if (kf) {
        if ([kf[@"syncEnabled"] isKindOfClass:[NSNumber class]]) {
            outProfile->kernelFeel.syncEnabled = [(NSNumber *)kf[@"syncEnabled"] boolValue] ? 1u : 0u;
        }
        if ([kf[@"hoverMove"] isKindOfClass:[NSNumber class]]) {
            outProfile->kernelFeel.hoverMove = [(NSNumber *)kf[@"hoverMove"] intValue];
        }
        if ([kf[@"liftDrop"] isKindOfClass:[NSNumber class]]) {
            outProfile->kernelFeel.liftDrop = [(NSNumber *)kf[@"liftDrop"] intValue];
        }
        if ([kf[@"tapSlop"] isKindOfClass:[NSNumber class]]) {
            outProfile->kernelFeel.tapSlop = [(NSNumber *)kf[@"tapSlop"] intValue];
        }
        if ([kf[@"pmax"] isKindOfClass:[NSNumber class]]) {
            outProfile->kernelFeel.pmax = [(NSNumber *)kf[@"pmax"] intValue];
        }
    }

    sheng_pen_profile_sanitize(outProfile);
    return YES;
}

static void saveProfileStoreToDefaults(const ShengPenProfileStore *store) {
    if (!store) return;
    ShengPenProfileStore clean = *store;
    sheng_pen_store_sanitize(&clean);

    NSMutableArray *profilesArr = [NSMutableArray arrayWithCapacity:clean.count];
    for (uint32_t i = 0u; i < clean.count; ++i) {
        [profilesArr addObject:serializeProfileToDict(&clean.profiles[i])];
    }
    NSDictionary *root = @{
        @"version": @(SHENG_PEN_STORE_VERSION),
        @"activeProfileId": utf8StringOrEmpty(clean.activeProfileId),
        @"enableFocusAirMouse": @(clean.enableFocusAirMouse != 0u),
        @"profiles": profilesArr
    };

    NSError *err = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:root options:0 error:&err];
    if (jsonData && !err) {
        NSString *jsonStr = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
        if (jsonStr) {
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            [ud setObject:jsonStr forKey:kPrefProfileStoreV3];
            [ud setBool:(clean.enableFocusAirMouse != 0u) forKey:kPrefEnableFocusAirMouse];
        }
    }
}

static BOOL hasAnyLegacyV2Defaults(NSUserDefaults *ud) {
    NSArray<NSString *> *legacyKeys = @[
        kLegacyPrefScrollMode,
        kLegacyPrefLowerKeyAction,
        kLegacyPrefUpperKeyAction,
        kLegacyPrefFocusKeyAction,
        kLegacyPrefScrollSensitivity,
        kLegacyPrefDragThresholdPx,
        kLegacyPrefBypassBundles
    ];
    for (NSString *k in legacyKeys) {
        if ([ud objectForKey:k] != nil) return YES;
    }
    return NO;
}

static void loadProfileStoreFromDefaults(ShengPenProfileStore *store) {
    if (!store) return;
    sheng_pen_store_init_default(store);
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];

    NSString *jsonStr = [ud stringForKey:kPrefProfileStoreV3];
    if (jsonStr && jsonStr.length > 0) {
        NSData *data = [jsonStr dataUsingEncoding:NSUTF8StringEncoding];
        NSError *err = nil;
        id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&err] : nil;
        if ([obj isKindOfClass:[NSDictionary class]] && !err) {
            NSDictionary *root = (NSDictionary *)obj;
            ShengPenProfileStore parsed;
            memset(&parsed, 0, sizeof(parsed));
            parsed.version = SHENG_PEN_STORE_VERSION;
            if ([root[@"activeProfileId"] isKindOfClass:[NSString class]]) {
                sheng_pen_copy_str(parsed.activeProfileId, sizeof(parsed.activeProfileId),
                                   [(NSString *)root[@"activeProfileId"] UTF8String]);
            }
            if ([root[@"enableFocusAirMouse"] isKindOfClass:[NSNumber class]]) {
                parsed.enableFocusAirMouse = [(NSNumber *)root[@"enableFocusAirMouse"] boolValue] ? 1u : 0u;
            } else if ([ud objectForKey:kPrefEnableFocusAirMouse] != nil) {
                parsed.enableFocusAirMouse = [ud boolForKey:kPrefEnableFocusAirMouse] ? 1u : 0u;
            }
            NSArray *profilesArr = [root[@"profiles"] isKindOfClass:[NSArray class]] ? root[@"profiles"] : nil;
            if (profilesArr) {
                for (id item in profilesArr) {
                    if (parsed.count >= SHENG_PEN_MAX_PROFILES) break;
                    ShengPenProfile p;
                    if (deserializeProfileFromDict(item, &p)) {
                        parsed.profiles[parsed.count++] = p;
                    }
                }
            }
            sheng_pen_store_sanitize(&parsed);
            *store = parsed;
            return;
        }
    }

    // One-time seamless migration from v2.2.0 legacy keys if present
    if (hasAnyLegacyV2Defaults(ud)) {
        ShengPenLegacyV2Config v2;
        memset(&v2, 0, sizeof(v2));
        v2.scrollMode        = ([ud objectForKey:kLegacyPrefScrollMode] != nil)
            ? (int)[ud integerForKey:kLegacyPrefScrollMode] : (int)SHENG_PEN_SCROLL_OFF;
        v2.naturalScroll     = ([ud objectForKey:kLegacyPrefNaturalScroll] != nil)
            ? ([ud boolForKey:kLegacyPrefNaturalScroll] ? 1 : 0) : 1;
        v2.inertiaEnabled    = ([ud objectForKey:kLegacyPrefInertiaEnabled] != nil)
            ? ([ud boolForKey:kLegacyPrefInertiaEnabled] ? 1 : 0) : 1;
        v2.scrollSensitivity = ([ud objectForKey:kLegacyPrefScrollSensitivity] != nil)
            ? [ud doubleForKey:kLegacyPrefScrollSensitivity] : SHENG_PEN_SENSITIVITY_DEFAULT;
        v2.dragThresholdPx   = ([ud objectForKey:kLegacyPrefDragThresholdPx] != nil)
            ? [ud doubleForKey:kLegacyPrefDragThresholdPx] : SHENG_PEN_DRAG_THRESHOLD_DEFAULT;
        v2.lowerKeyAction    = ([ud objectForKey:kLegacyPrefLowerKeyAction] != nil)
            ? (int)[ud integerForKey:kLegacyPrefLowerKeyAction] : (int)SHENG_V2_BTN_NATIVE;
        v2.upperKeyAction    = ([ud objectForKey:kLegacyPrefUpperKeyAction] != nil)
            ? (int)[ud integerForKey:kLegacyPrefUpperKeyAction] : (int)SHENG_V2_BTN_NATIVE;
        v2.focusKeyAction    = ([ud objectForKey:kLegacyPrefFocusKeyAction] != nil)
            ? (int)[ud integerForKey:kLegacyPrefFocusKeyAction] : (int)SHENG_V2_BTN_NATIVE;
        NSString *bundles = [ud stringForKey:kLegacyPrefBypassBundles];
        if (bundles) {
            sheng_pen_copy_str(v2.bypassBundles, sizeof(v2.bypassBundles), bundles.UTF8String);
        }
        sheng_pen_store_migrate_from_v2(store, &v2);
        saveProfileStoreToDefaults(store);
        return;
    }

    saveProfileStoreToDefaults(store);
}

// ============================================================================
// IOKit & sysctl Hardware Telemetry Readers (Zero Hardcoding, Leak-Free)
// ============================================================================

static uint32_t dictU32(NSDictionary *dict, NSString *key) {
    id val = dict[key];
    return [val isKindOfClass:[NSNumber class]] ? [val unsignedIntValue] : 0u;
}

static int32_t dictI32(NSDictionary *dict, NSString *key) {
    id val = dict[key];
    return [val isKindOfClass:[NSNumber class]] ? [val intValue] : 0;
}

static uint64_t dictU64(NSDictionary *dict, NSString *key) {
    id val = dict[key];
    return [val isKindOfClass:[NSNumber class]] ? [val unsignedLongLongValue] : 0ull;
}

static int32_t readBatteryPercentForEntry(io_registry_entry_t entry, NSDictionary *props) {
    id batt = props[@"BatteryPercent"];
    if ([batt isKindOfClass:[NSNumber class]]) {
        int32_t v = [batt intValue];
        if (v >= 0 && v <= 100) return v;
    }
    CFTypeRef childBatt = IORegistryEntrySearchCFProperty(
        entry, kIOServicePlane, CFSTR("BatteryPercent"), kCFAllocatorDefault,
        kIORegistryIterateRecursively);
    if (childBatt) {
        int32_t v = -1;
        if (CFGetTypeID(childBatt) == CFNumberGetTypeID()) {
            NSNumber *n = (__bridge NSNumber *)childBatt;
            int32_t candidate = n.intValue;
            if (candidate >= 0 && candidate <= 100) v = candidate;
        }
        CFRelease(childBatt);
        if (v >= 0) return v;
    }
    return -1;
}

static void populateDockTelemetry(ShengPenDockSnapshot *snap) {
    CFMutableDictionaryRef matching = IOServiceMatching("ShengBattery");
    if (!matching) return;

    io_iterator_t iter = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) != KERN_SUCCESS) {
        return;
    }

    io_service_t svc;
    while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        CFTypeRef prop = IORegistryEntryCreateCFProperty(svc, CFSTR("ShengPenState"), kCFAllocatorDefault, 0);
        IOObjectRelease(svc);
        if (prop) {
            if (CFGetTypeID(prop) == CFDictionaryGetTypeID()) {
                NSDictionary *dict = (__bridge NSDictionary *)prop;
                snap->dockFound    = 1u;
                snap->validMask    = dictU32(dict, @"ValidMask");
                snap->sequence     = dictU32(dict, @"Sequence");
                snap->sampleTimeMs = dictU64(dict, @"SampleTimeMs");
                snap->errors       = dictU32(dict, @"Errors");
                snap->lastResult   = dictI32(dict, @"LastResult");
                snap->macLow       = dictU32(dict, @"PenMacLow");
                snap->macHigh      = dictU32(dict, @"PenMacHigh");
                snap->hall3        = dictU32(dict, @"Hall3");
                snap->hall4        = dictU32(dict, @"Hall4");
                snap->txState      = dictU32(dict, @"TxState");
                snap->placeErr     = dictU32(dict, @"PlaceError");
                snap->ioutMa       = dictU32(dict, @"TxIout");
                snap->voutMv       = dictU32(dict, @"TxVout");
                if ((snap->validMask & SHENG_PEN_VALID_SOC) && dict[@"Soc"]) {
                    int32_t soc = dictI32(dict, @"Soc");
                    snap->soc = (soc >= 0 && soc <= 100) ? soc : -1;
                } else {
                    snap->soc = -1;
                }
                snap->macValid = (uint8_t)sheng_pen_dock_mac_from_words(
                    snap->validMask, snap->macLow, snap->macHigh, snap->macBytes, NULL);
            }
            CFRelease(prop);
            if (snap->dockFound) break;
        }
    }
    IOObjectRelease(iter);
}

typedef CFTypeRef (*ShengIOPSCopyPowerSourcesByTypeFn)(int type);
static const int kShengIOPSSourceAll            = 0;
static const int kShengIOPSSourceForAccessories = 4;

static int32_t readBatteryFromPowerSourcesBlob(CFTypeRef blob, NSString *targetProd) {
    if (!blob) return -1;
    CFArrayRef list = IOPSCopyPowerSourcesList(blob);
    if (!list) return -1;

    int32_t result = -1;
    CFIndex count = CFArrayGetCount(list);
    for (CFIndex i = 0; i < count; ++i) {
        CFTypeRef ps = CFArrayGetValueAtIndex(list, i);
        CFDictionaryRef descRef = IOPSGetPowerSourceDescription(blob, ps);
        if (!descRef) continue;
        NSDictionary *desc = (__bridge NSDictionary *)descRef;

        NSString *transport = [desc[@kIOPSTransportTypeKey] isKindOfClass:[NSString class]]
            ? desc[@kIOPSTransportTypeKey] : nil;
        NSString *type = [desc[@kIOPSTypeKey] isKindOfClass:[NSString class]]
            ? desc[@kIOPSTypeKey] : nil;
        if ((transport && [transport isEqualToString:@kIOPSInternalType]) ||
            (type && [type isEqualToString:@kIOPSInternalBatteryType])) {
            continue;
        }

        NSString *name = [desc[@kIOPSNameKey] isKindOfClass:[NSString class]]
            ? desc[@kIOPSNameKey] : nil;
        if (!name || name.length == 0) continue;

        BOOL matched = NO;
        if (targetProd && targetProd.length > 0 &&
            [name caseInsensitiveCompare:targetProd] == NSOrderedSame) {
            matched = YES;
        } else if ([name rangeOfString:@"Focus Pen" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            matched = YES;
        }
        if (!matched) continue;

        id curObj = desc[@kIOPSCurrentCapacityKey];
        if (![curObj isKindOfClass:[NSNumber class]]) continue;
        double cur = [curObj doubleValue];
        if (!isfinite(cur) || cur < 0.0) continue;
        id maxObj = desc[@kIOPSMaxCapacityKey];
        double maxCap = [maxObj isKindOfClass:[NSNumber class]] ? [maxObj doubleValue] : 100.0;
        if (!isfinite(maxCap) || maxCap <= 0.0) maxCap = 100.0;

        int32_t pct = (maxCap > 0.0 && maxCap != 100.0)
            ? (int32_t)llround((cur * 100.0) / maxCap)
            : (int32_t)llround(cur);
        if (pct < 0) pct = 0;
        if (pct > 100) pct = 100;
        result = pct;
        break;
    }

    CFRelease(list);
    return result;
}

static int32_t readBlePowerSourceBatteryPercent(const char *productName) {
    NSString *targetProd = (productName && productName[0])
        ? [NSString stringWithUTF8String:productName]
        : nil;

    // Resolve IOPSCopyPowerSourcesByType via dlsym without linking private headers
    static ShengIOPSCopyPowerSourcesByTypeFn sCopyByType = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sCopyByType = (ShengIOPSCopyPowerSourcesByTypeFn)dlsym(RTLD_DEFAULT, "IOPSCopyPowerSourcesByType");
    });

    if (sCopyByType) {
        CFTypeRef accBlob = sCopyByType(kShengIOPSSourceForAccessories);
        if (accBlob) {
            int32_t pct = readBatteryFromPowerSourcesBlob(accBlob, targetProd);
            CFRelease(accBlob);
            if (pct >= 0) return pct;
        }
        CFTypeRef allBlob = sCopyByType(kShengIOPSSourceAll);
        if (allBlob) {
            int32_t pct = readBatteryFromPowerSourcesBlob(allBlob, targetProd);
            CFRelease(allBlob);
            if (pct >= 0) return pct;
        }
    }

    CFTypeRef pubBlob = IOPSCopyPowerSourcesInfo();
    if (!pubBlob) return -1;
    int32_t pct = readBatteryFromPowerSourcesBlob(pubBlob, targetProd);
    CFRelease(pubBlob);
    return pct;
}

static void populateBleHidTelemetry(ShengPenDockSnapshot *snap) {
    CFMutableDictionaryRef matching = IOServiceMatching("IOHIDUserDevice");
    if (matching) {
        io_iterator_t iter = IO_OBJECT_NULL;
        if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS) {
            io_service_t svc;
            while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
                CFMutableDictionaryRef props = NULL;
                if (IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
                    NSDictionary *dict = (__bridge NSDictionary *)props;
                    uint32_t vid = dictU32(dict, @"VendorID");
                    uint32_t pid = dictU32(dict, @"ProductID");
                    NSString *prod = [dict[@"Product"] isKindOfClass:[NSString class]] ? dict[@"Product"] : nil;
                    NSString *tr   = [dict[@"Transport"] isKindOfClass:[NSString class]] ? dict[@"Transport"] : nil;

                    BOOL exactId = (vid == kPenVidXiaomi && (pid == kPenPidM80p || pid == kPenPidP81c));
                    BOOL fallbackName = (!exactId && tr && [tr isEqualToString:@"Bluetooth Low Energy"] && prod &&
                                         [prod rangeOfString:@"Focus Pen" options:NSCaseInsensitiveSearch].location != NSNotFound);
                    if (exactId || fallbackName) {
                        if (!snap->bleConnected) {
                            snap->bleConnected = 1u;
                            snap->bleVid = vid;
                            snap->blePid = pid;
                            if (prod) strlcpy(snap->bleProduct, prod.UTF8String, sizeof(snap->bleProduct));
                            if (tr) strlcpy(snap->bleTransport, tr.UTF8String, sizeof(snap->bleTransport));
                            id ser = dict[@"SerialNumber"];
                            if ([ser isKindOfClass:[NSString class]]) {
                                strlcpy(snap->bleSerial, [(NSString *)ser UTF8String], sizeof(snap->bleSerial));
                            }
                        }
                        int32_t batt = readBatteryPercentForEntry(svc, dict);
                        if (batt >= 0) {
                            snap->bleBattery = batt;
                            CFRelease(props);
                            IOObjectRelease(svc);
                            break;
                        }
                    }
                    CFRelease(props);
                }
                IOObjectRelease(svc);
            }
            IOObjectRelease(iter);
        }
    }

    if (snap->bleConnected && snap->bleBattery < 0) {
        int32_t psBatt = readBlePowerSourceBatteryPercent(snap->bleProduct);
        if (psBatt >= 0) {
            snap->bleBattery = psBatt;
        }
    }
}

static void populateKernelDiag(ShengPenDockSnapshot *snap) {
    static const size_t kMaxDiagBytes = 131072u;
    size_t len = 0;
    if (sysctlbyname("kern.unixnu_disp_diag", NULL, &len, NULL, 0) != 0 || len == 0 || len > kMaxDiagBytes) {
        return;
    }
    for (int attempt = 0; attempt < 2; ++attempt) {
        size_t pad = (attempt == 0) ? 4096u : 8192u;
        size_t cap = (len + pad <= kMaxDiagBytes) ? (len + pad) : kMaxDiagBytes;
        char *buf = (char *)calloc(1u, cap + 1u);
        if (!buf) return;
        size_t actual = cap;
        int rc = sysctlbyname("kern.unixnu_disp_diag", buf, &actual, NULL, 0);
        if (rc == 0) {
            if (actual > cap) actual = cap;
            buf[actual] = '\0';
            sheng_pen_dock_parse_kernel_diag(buf, &snap->diag);
            free(buf);
            return;
        }
        int err = errno;
        free(buf);
        if (err != ENOMEM) return;
        if (sysctlbyname("kern.unixnu_disp_diag", NULL, &len, NULL, 0) != 0 || len == 0 || len > kMaxDiagBytes) {
            return;
        }
    }
}

static ShengPenDockSnapshot captureSnapshot(BOOL btOn, BOOL pairing) {
    ShengPenDockSnapshot snap;
    memset(&snap, 0, sizeof(snap));
    snap.soc = -1;
    snap.bleBattery = -1;
    snap.btPoweredOn = btOn ? 1u : 0u;
    snap.pairingInProgress = pairing ? 1u : 0u;
    snap.nowMs = monotonicNowMs();

    populateDockTelemetry(&snap);
    populateBleHidTelemetry(&snap);
    populateKernelDiag(&snap);
    return snap;
}

static NSString *normalizeMacString(NSString *raw) {
    if (!raw) return nil;
    uint8_t bytes[6];
    if (!sheng_pen_dock_parse_mac(raw.UTF8String, bytes)) return nil;
    char fmt[18];
    sheng_pen_dock_format_mac(bytes, fmt);
    return [NSString stringWithUTF8String:fmt];
}

static void formatDockMacPair(const ShengPenDockSnapshot *s, NSString **outMsb, NSString **outLsb) {
    uint8_t msb[6], lsb[6];
    if (s && sheng_pen_dock_mac_from_words(s->validMask, s->macLow, s->macHigh, msb, lsb)) {
        char mStr[18], lStr[18];
        sheng_pen_dock_format_mac(msb, mStr);
        sheng_pen_dock_format_mac(lsb, lStr);
        if (outMsb) *outMsb = [NSString stringWithUTF8String:mStr];
        if (outLsb) *outLsb = [NSString stringWithUTF8String:lStr];
    } else {
        if (outMsb) *outMsb = nil;
        if (outLsb) *outLsb = nil;
    }
}

static void printStatus(void) {
    ShengPenDockSnapshot s = captureSnapshot(NO, NO);
    if (!s.dockFound) {
        printf("dock: unavailable (ShengPenState not published on ShengBattery; check touch-pen!=0)\n");
    } else {
        NSString *msb = nil, *lsb = nil;
        formatDockMacPair(&s, &msb, &lsb);
        printf("dock: seq=%u valid=0x%x sampleMs=%llu err=%u lastRes=%d\n",
               s.sequence, s.validMask, (unsigned long long)s.sampleTimeMs, s.errors, s.lastResult);
        printf("dock: hall3=%u hall4=%u soc=%d txState=%u placeErr=%u iout=%u vout=%u\n",
               s.hall3, s.hall4, s.soc, s.txState, s.placeErr, s.ioutMa, s.voutMv);
        printf("dock: macRaw=0x%04x:%08x macMsb=%s macLsb=%s\n",
               s.macHigh & 0xffffu, s.macLow,
               msb ? msb.UTF8String : "none",
               lsb ? lsb.UTF8String : "none");
    }

    if (s.bleConnected) {
        printf("hid: attached=1 vid=0x%04x pid=0x%04x batt=%d transport=\"%s\" product=\"%s\"\n",
               s.bleVid, s.blePid, s.bleBattery, s.bleTransport, s.bleProduct);
    } else {
        printf("hid: attached=0 (no 0022:4D80/4D81 IOHIDUserDevice)\n");
    }

    if (s.diag.present) {
        printf("kernel: mode=%u svc=%u ev=%u ble=%u/%u r5=%u r2=%u key=0x%x pmax=%u palm=%u\n",
               s.diag.mode, s.diag.svcActive, s.diag.svcEvents,
               s.diag.bleSeen, s.diag.bleAttached,
               s.diag.r5Count, s.diag.r2Count, s.diag.lastKey,
               s.diag.pMax, s.diag.palmDrops);
    }
    fflush(stdout);
}

// ============================================================================
// LaunchAgent Auto-Start Helper (Zero Sudo, Atomic Write)
// ============================================================================

static NSString *launchAgentPlistPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"Library/LaunchAgents/%@.plist", kLaunchAgentLabel]];
}

static BOOL isLaunchAgentEnabled(void) {
    return [[NSFileManager defaultManager] fileExistsAtPath:launchAgentPlistPath()];
}

static BOOL setLaunchAgentEnabled(BOOL enable) {
    NSString *plistPath = launchAgentPlistPath();
    if (!enable) {
        [[NSFileManager defaultManager] removeItemAtPath:plistPath error:nil];
        return !isLaunchAgentEnabled();
    }

    NSString *execPath = NSBundle.mainBundle.executablePath;
    if (!execPath || execPath.length == 0) {
        execPath = NSProcessInfo.processInfo.arguments.firstObject;
    }
    if (!execPath || execPath.length == 0) return NO;

    NSString *agentsDir = [plistPath stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:agentsDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];

    NSDictionary *plistDict = @{
        @"Label": kLaunchAgentLabel,
        @"ProgramArguments": @[execPath],
        @"RunAtLoad": @YES,
        @"KeepAlive": @NO,
        @"ProcessType": @"Interactive"
    };
    NSError *err = nil;
    NSData *xmlData = [NSPropertyListSerialization dataWithPropertyList:plistDict
                                                                 format:NSPropertyListXMLFormat_v1_0
                                                                options:0
                                                                  error:&err];
    if (!xmlData || err) return NO;

    NSString *tmpPath = [plistPath stringByAppendingString:@".tmp"];
    if (![xmlData writeToFile:tmpPath options:NSDataWritingAtomic error:&err]) {
        return NO;
    }
    if (rename(tmpPath.fileSystemRepresentation, plistPath.fileSystemRepresentation) != 0) {
        unlink(tmpPath.fileSystemRepresentation);
        return NO;
    }
    return YES;
}

// ============================================================================
// Scheme D Ultra-Compact Fixed-Width 22x18 pt @2x Retina Menu Bar Icon
// (Strictly identical 26 pt width whether showBatteryPercentage is ON or OFF)
// ============================================================================

static void drawMiniLightningBolt(NSRect rect, NSColor *color) {
    [color setFill];
    CGFloat x = rect.origin.x;
    CGFloat y = rect.origin.y;
    CGFloat w = rect.size.width;
    CGFloat h = rect.size.height;
    NSBezierPath *bolt = [NSBezierPath bezierPath];
    [bolt moveToPoint:NSMakePoint(x + w * 0.65, y)];
    [bolt lineToPoint:NSMakePoint(x + w * 0.08, y + h * 0.56)];
    [bolt lineToPoint:NSMakePoint(x + w * 0.48, y + h * 0.56)];
    [bolt lineToPoint:NSMakePoint(x + w * 0.30, y + h)];
    [bolt lineToPoint:NSMakePoint(x + w * 0.94, y + h * 0.42)];
    [bolt lineToPoint:NSMakePoint(x + w * 0.54, y + h * 0.42)];
    [bolt closePath];
    [bolt fill];
}

static BOOL isAppearanceDark(NSAppearance *appearance) {
    if (!appearance) return NO;
    NSAppearanceName best = [appearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameAqua,
        NSAppearanceNameDarkAqua
    ]];
    return [best isEqualToString:NSAppearanceNameDarkAqua];
}

static NSImage *makeSchemeDStatusIcon(ShengPenUiStatus status,
                                      int32_t bestBattery,
                                      BOOL showPercent) {
    const BOOL isDisconnected = (status == SHENG_PEN_UI_DISCONNECTED);
    const BOOL isCharging     = (status == SHENG_PEN_UI_CHARGING);
    const BOOL isMisaligned   = (status == SHENG_PEN_UI_MISALIGNED);
    const BOOL isLowBatt      = (!isDisconnected && !isCharging && !isMisaligned &&
                                 bestBattery >= 0 && bestBattery <= SHENG_PEN_LOW_BATT_TRIGGER);
    const BOOL useSemantic    = (isCharging || isLowBatt || isMisaligned);

    NSImage *img = [NSImage imageWithSize:NSMakeSize(22.0, 18.0)
                                  flipped:YES
                           drawingHandler:^BOOL(NSRect dstRect) {
        (void)dstRect;
        // Resolve menu bar appearance dynamically inside drawingHandler (zero KVO):
        // - Normal states use template=YES so AppKit handles Light/Dark/Liquid Glass tinting natively.
        // - Semantic states (charging/low/misaligned) use currentDrawingAppearance so AppKit
        //   automatically redraws on real appearance changes without mutating btn.image.
        const BOOL isDark = useSemantic ? isAppearanceDark(NSAppearance.currentDrawingAppearance) : NO;

        NSColor *fgColor = nil;
        if (useSemantic) {
            fgColor = isDark ? [NSColor whiteColor] : [NSColor blackColor];
        } else if (isDisconnected) {
            fgColor = [[NSColor blackColor] colorWithAlphaComponent:0.45];
        } else {
            fgColor = [NSColor blackColor];
        }

        NSColor *accentColor = fgColor;
        if (isCharging) {
            accentColor = isDark
                ? [NSColor colorWithSRGBRed:0.20 green:0.84 blue:0.39 alpha:1.0]
                : [NSColor colorWithSRGBRed:0.12 green:0.65 blue:0.27 alpha:1.0];
        } else if (isLowBatt) {
            accentColor = isDark
                ? [NSColor colorWithSRGBRed:1.00 green:0.31 blue:0.27 alpha:1.0]
                : [NSColor colorWithSRGBRed:0.86 green:0.15 blue:0.15 alpha:1.0];
        } else if (isMisaligned) {
            accentColor = isDark
                ? [NSColor colorWithSRGBRed:1.00 green:0.68 blue:0.12 alpha:1.0]
                : [NSColor colorWithSRGBRed:0.85 green:0.47 blue:0.00 alpha:1.0];
        }

        if (showPercent) {
            // Top band (y: 1.5..6.5): crisp minimal horizontal stylus silhouette (~17 pt wide)
            [fgColor setStroke];
            [fgColor setFill];
            NSBezierPath *pen = [NSBezierPath bezierPath];
            [pen moveToPoint:NSMakePoint(2.5, 4.0)];   // sharp left nib
            [pen lineToPoint:NSMakePoint(5.6, 2.3)];
            [pen lineToPoint:NSMakePoint(18.0, 2.3)];
            [pen curveToPoint:NSMakePoint(18.0, 5.7)
                controlPoint1:NSMakePoint(19.6, 2.3)
                controlPoint2:NSMakePoint(19.6, 5.7)];
            [pen lineToPoint:NSMakePoint(5.6, 5.7)];
            [pen closePath];
            pen.lineWidth = 1.05;
            pen.lineJoinStyle = NSLineJoinStyleRound;
            if (isDisconnected) {
                [pen stroke];
            } else {
                [pen fill];
            }

            // Bottom band (y: 7.5..17.5): centered bold monospaced digit readout
            NSString *digits = (isDisconnected || bestBattery < 0)
                ? @"--"
                : [NSString stringWithFormat:@"%d", bestBattery];
            if (isMisaligned && bestBattery < 0) {
                digits = @"!";
            }

            const BOOL drawBolt = (isCharging && bestBattery >= 0);
            const BOOL threeChars = (digits.length >= 3);
            CGFloat fontSize = 8.5;
            CGFloat kern = 0.0;
            if (drawBolt) {
                fontSize = threeChars ? 6.5 : 7.6;
                kern     = threeChars ? -0.45 : -0.25;
            } else if (threeChars) {
                fontSize = 7.3;
                kern     = -0.35;
            }

            NSColor *textColor = (isCharging || isLowBatt || isMisaligned) ? accentColor : fgColor;
            NSFont *font = [NSFont monospacedDigitSystemFontOfSize:fontSize weight:NSFontWeightBold];
            NSDictionary *attrs = @{
                NSFontAttributeName: font,
                NSForegroundColorAttributeName: textColor,
                NSKernAttributeName: @(kern)
            };
            NSAttributedString *attr = [[NSAttributedString alloc] initWithString:digits attributes:attrs];
            NSSize textSz = [attr size];

            if (drawBolt) {
                const CGFloat boltW = 3.6;
                const CGFloat boltH = 7.0;
                const CGFloat gap   = 0.4;
                const CGFloat totalW = boltW + gap + textSz.width;
                const CGFloat startX = floor((22.0 - totalW) * 0.5);
                const CGFloat textY  = 7.5 + floor((10.0 - textSz.height) * 0.5);
                drawMiniLightningBolt(NSMakeRect(startX, 9.0, boltW, boltH), accentColor);
                [attr drawAtPoint:NSMakePoint(startX + boltW + gap, textY)];
            } else {
                const CGFloat startX = floor((22.0 - textSz.width) * 0.5);
                const CGFloat textY  = 7.5 + floor((10.0 - textSz.height) * 0.5);
                [attr drawAtPoint:NSMakePoint(startX, textY)];
            }
        } else {
            // Single Stylus + Micro Gauge in identical 22x18 pt canvas
            [fgColor setStroke];
            [fgColor setFill];

            [NSGraphicsContext saveGraphicsState];
            NSAffineTransform *xf = [NSAffineTransform transform];
            [xf translateXBy:10.8 yBy:7.2];
            [xf rotateByDegrees:45.0];
            [xf concat];

            // Diagonal stylus (~12x12 pt, bottom-left tip -> top-right cap in flipped coords)
            NSBezierPath *body = [NSBezierPath bezierPath];
            [body moveToPoint:NSMakePoint(-1.4, 2.8)];
            [body lineToPoint:NSMakePoint(0.0, 6.0)];   // bottom-left nib
            [body lineToPoint:NSMakePoint(1.4, 2.8)];
            [body lineToPoint:NSMakePoint(1.4, -4.4)];
            [body curveToPoint:NSMakePoint(-1.4, -4.4)
                 controlPoint1:NSMakePoint(1.4, -5.8)
                 controlPoint2:NSMakePoint(-1.4, -5.8)];
            [body closePath];
            body.lineWidth = 1.1;
            body.lineJoinStyle = NSLineJoinStyleRound;
            if (isDisconnected) {
                [body stroke];
            } else {
                [body fill];
            }
            [NSGraphicsContext restoreGraphicsState];

            if (isCharging) {
                drawMiniLightningBolt(NSMakeRect(16.2, 2.0, 4.2, 7.6), accentColor);
            } else if (isMisaligned) {
                [accentColor setStroke];
                [accentColor setFill];
                NSBezierPath *bar = [NSBezierPath bezierPath];
                [bar moveToPoint:NSMakePoint(18.2, 2.4)];
                [bar lineToPoint:NSMakePoint(18.2, 6.2)];
                bar.lineWidth = 1.6;
                bar.lineCapStyle = NSLineCapStyleRound;
                [bar stroke];
                [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(17.4, 7.4, 1.6, 1.6)] fill];
            } else if (status == SHENG_PEN_UI_PAIRING) {
                [fgColor setStroke];
                NSBezierPath *arc = [NSBezierPath bezierPath];
                [arc appendBezierPathWithArcWithCenter:NSMakePoint(17.5, 6.5)
                                                radius:2.4
                                            startAngle:-60.0
                                              endAngle:40.0];
                arc.lineWidth = 1.2;
                arc.lineCapStyle = NSLineCapStyleRound;
                [arc stroke];
            }

            // Bottom micro battery gauge bar (14.0 x 2.0 pt at y: 14.5..16.5)
            NSRect trackRect = NSMakeRect(4.0, 14.5, 14.0, 2.0);
            [[fgColor colorWithAlphaComponent:0.24] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:trackRect xRadius:1.0 yRadius:1.0] fill];

            if (!isDisconnected && bestBattery >= 0) {
                double frac = sheng_pen_clamp_d((double)bestBattery / 100.0, 0.0, 1.0);
                CGFloat fillW = (frac > 0.0) ? fmax(2.0, 14.0 * frac) : 0.0;
                if (fillW > 0.0) {
                    NSRect fillRect = NSMakeRect(4.0, 14.5, fillW, 2.0);
                    [(useSemantic ? accentColor : fgColor) setFill];
                    [[NSBezierPath bezierPathWithRoundedRect:fillRect xRadius:1.0 yRadius:1.0] fill];
                }
            }
        }
        return YES;
    }];
    [img setTemplate:!useSemantic];
    return img;
}

// ============================================================================
// CoreBluetooth Pairing Session (Shared by CLI --pair/--daemon & Menu Bar UI)
// ============================================================================

@protocol ShengPenBlePairDelegate <NSObject>
@optional
- (void)blePairingStateDidChange:(BOOL)btPoweredOn pairing:(BOOL)pairing;
- (void)blePairingDidFinish:(BOOL)succeeded message:(NSString *)message;
@end

@interface ShengPenBleManager : NSObject <CBCentralManagerDelegate, CBPeripheralDelegate>
@property (nonatomic, weak) id<ShengPenBlePairDelegate> delegate;
@property (nonatomic, strong) CBCentralManager *central;
@property (nonatomic, strong) CBPeripheral *activePeripheral;
@property (nonatomic, copy) NSString *targetMacPrimary;
@property (nonatomic, copy) NSString *targetMacAlt;
@property (nonatomic, assign) BOOL scanning;
@property (nonatomic, assign) BOOL pairingActive;
@property (nonatomic, assign) BOOL verboseLog;
@property (nonatomic, strong) NSTimer *pairTimeoutTimer;
@end

@implementation ShengPenBleManager

- (instancetype)initWithVerbose:(BOOL)verbose {
    self = [super init];
    if (self) {
        _verboseLog = verbose;
        _central = [[CBCentralManager alloc] initWithDelegate:self
                                                        queue:dispatch_get_main_queue()
                                                      options:@{CBCentralManagerOptionShowPowerAlertKey: @NO}];
        [self attachPairingAgentIfAvailable];
    }
    return self;
}

- (BOOL)isPoweredOn {
    return self.central.state == CBManagerStatePoweredOn;
}

- (void)logLine:(NSString *)msg {
    if (self.verboseLog) {
        printf("%s\n", msg.UTF8String);
        fflush(stdout);
    }
}

- (void)attachPairingAgentIfAvailable {
    SEL agentSel = NSSelectorFromString(@"sharedPairingAgent");
    if (![_central respondsToSelector:agentSel]) return;
    id (*getAgent)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    id agent = getAgent(_central, agentSel);
    SEL setDelSel = NSSelectorFromString(@"setDelegate:");
    if (agent && [agent respondsToSelector:setDelSel]) {
        void (*setDel)(id, SEL, id) = (void (*)(id, SEL, id))objc_msgSend;
        setDel(agent, setDelSel, self);
    }
}

- (NSString *)addressForPeripheral:(CBPeripheral *)peripheral {
    SEL addrSel = NSSelectorFromString(@"retrieveAddressForPeripheral:");
    if (![_central respondsToSelector:addrSel]) return nil;
    id (*getAddr)(id, SEL, id) = (id (*)(id, SEL, id))objc_msgSend;
    id raw = getAddr(_central, addrSel, peripheral);
    if ([raw isKindOfClass:[NSData class]]) {
        NSData *data = (NSData *)raw;
        if (data.length == 6) {
            const uint8_t *b = (const uint8_t *)data.bytes;
            return [NSString stringWithFormat:@"%02X:%02X:%02X:%02X:%02X:%02X",
                    b[0], b[1], b[2], b[3], b[4], b[5]];
        }
    } else if ([raw isKindOfClass:[NSString class]]) {
        return normalizeMacString((NSString *)raw);
    }
    return nil;
}

- (BOOL)matchesTargetMac:(NSString *)addr {
    if (!addr) return NO;
    if (self.targetMacPrimary && [addr isEqualToString:self.targetMacPrimary]) return YES;
    if (self.targetMacAlt && [addr isEqualToString:self.targetMacAlt]) return YES;
    return NO;
}

- (void)requestPairIfSupported:(CBPeripheral *)peripheral {
    SEL agentSel = NSSelectorFromString(@"sharedPairingAgent");
    if (![_central respondsToSelector:agentSel]) return;
    id (*getAgent)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    id agent = getAgent(_central, agentSel);
    SEL pairSel = NSSelectorFromString(@"pairPeer:");
    if (agent && [agent respondsToSelector:pairSel]) {
        [self logLine:[NSString stringWithFormat:@"dock-pair: requesting native BLE pairing for %@",
                       peripheral.identifier.UUIDString]];
        void (*pairPeer)(id, SEL, id) = (void (*)(id, SEL, id))objc_msgSend;
        pairPeer(agent, pairSel, peripheral);
    }
}

- (void)pairingAgent:(id)agent peerDidRequestPairing:(id)peer type:(NSInteger)type passkey:(NSNumber *)passkey {
    (void)passkey;
    BOOL match = (self.activePeripheral != nil && [peer isEqual:self.activePeripheral]);
    BOOL accept = (match && type == 0);
    [self logLine:[NSString stringWithFormat:@"dock-pair: pairing request type=%ld match=%d -> %s",
                   (long)type, match ? 1 : 0, accept ? "accept" : "reject"]];
    SEL respSel = NSSelectorFromString(@"respondToPairingRequest:type:accept:data:");
    if (agent && [agent respondsToSelector:respSel]) {
        void (*respond)(id, SEL, id, NSInteger, BOOL, id) =
            (void (*)(id, SEL, id, NSInteger, BOOL, id))objc_msgSend;
        respond(agent, respSel, peer, type, accept, nil);
    }
}

- (void)pairingAgent:(id)agent peerDidCompletePairing:(id)peer {
    (void)agent;
    (void)peer;
    [self logLine:@"dock-pair: pairing completed"];
}

- (void)pairingAgent:(id)agent peerDidFailToCompletePairing:(id)peer error:(NSError *)error {
    (void)agent;
    (void)peer;
    [self logLine:[NSString stringWithFormat:@"dock-pair: pairing failed: %@",
                   error ? error.localizedDescription : @"unknown"]];
    [self finishPairing:NO message:(error ? error.localizedDescription : @"pairing failed")];
}

- (void)stopScan {
    if (self.scanning) {
        [self.central stopScan];
        self.scanning = NO;
    }
}

- (void)cancelTimeout {
    [self.pairTimeoutTimer invalidate];
    self.pairTimeoutTimer = nil;
}

- (void)finishPairing:(BOOL)succeeded message:(NSString *)msg {
    [self stopScan];
    [self cancelTimeout];
    if (!succeeded && self.activePeripheral) {
        [self.central cancelPeripheralConnection:self.activePeripheral];
        self.activePeripheral = nil;
    }
    BOOL wasActive = self.pairingActive;
    self.pairingActive = NO;
    if (wasActive) {
        __weak ShengPenBleManager *weakSelf = self;
        NSString *msgCopy = [msg copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            ShengPenBleManager *strongSelf = weakSelf;
            if (!strongSelf) return;
            id<ShengPenBlePairDelegate> del = strongSelf.delegate;
            if ([del respondsToSelector:@selector(blePairingDidFinish:message:)]) {
                [del blePairingDidFinish:succeeded message:msgCopy];
            } else if ([del respondsToSelector:@selector(blePairingStateDidChange:pairing:)]) {
                [del blePairingStateDidChange:strongSelf.isPoweredOn pairing:NO];
            }
        });
    }
}

- (void)startPairingWithPrimaryMac:(NSString *)primaryMac
                            altMac:(NSString *)altMac
                        timeoutSec:(NSTimeInterval)timeoutSec {
    self.targetMacPrimary = primaryMac;
    self.targetMacAlt = altMac;
    if (!self.isPoweredOn) {
        [self finishPairing:NO message:@"Bluetooth is powered off"];
        return;
    }
    if (self.pairingActive) return;

    self.pairingActive = YES;
    self.activePeripheral = nil;

    [self cancelTimeout];
    if (timeoutSec > 0.0) {
        __weak ShengPenBleManager *weakSelf = self;
        self.pairTimeoutTimer = [NSTimer scheduledTimerWithTimeInterval:timeoutSec
                                                                repeats:NO
                                                                  block:^(NSTimer *t) {
            (void)t;
            [weakSelf finishPairing:NO message:@"timed out waiting for Focus Pen"];
        }];
        [[NSRunLoop mainRunLoop] addTimer:self.pairTimeoutTimer forMode:NSRunLoopCommonModes];
    }

    if (!self.scanning) {
        self.scanning = YES;
        [self logLine:[NSString stringWithFormat:@"dock-pair: scanning BLE for target MAC %@%@%@",
                       self.targetMacPrimary ?: @"<Focus Pen HID>",
                       self.targetMacAlt ? @" / " : @"",
                       self.targetMacAlt ?: @""]];
        [self.central scanForPeripheralsWithServices:nil
                                             options:@{CBCentralManagerScanOptionAllowDuplicatesKey: @YES}];
    }

    __weak ShengPenBleManager *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        ShengPenBleManager *strongSelf = weakSelf;
        if (!strongSelf) return;
        id<ShengPenBlePairDelegate> del = strongSelf.delegate;
        if ([del respondsToSelector:@selector(blePairingStateDidChange:pairing:)]) {
            [del blePairingStateDidChange:strongSelf.isPoweredOn pairing:strongSelf.pairingActive];
        }
    });
}

- (void)notifyHidAttached {
    if (self.pairingActive) {
        [self finishPairing:YES message:@"HID attached"];
    } else {
        [self stopScan];
    }
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    [self logLine:[NSString stringWithFormat:@"dock-pair: CoreBluetooth state=%ld", (long)central.state]];
    if (central.state != CBManagerStatePoweredOn && self.pairingActive) {
        [self finishPairing:NO message:@"Bluetooth turned off"];
        return;
    }
    __weak ShengPenBleManager *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        ShengPenBleManager *strongSelf = weakSelf;
        if (!strongSelf) return;
        id<ShengPenBlePairDelegate> del = strongSelf.delegate;
        if ([del respondsToSelector:@selector(blePairingStateDidChange:pairing:)]) {
            [del blePairingStateDidChange:strongSelf.isPoweredOn pairing:strongSelf.pairingActive];
        }
    });
}

- (void)centralManager:(CBCentralManager *)central
 didDiscoverPeripheral:(CBPeripheral *)peripheral
     advertisementData:(NSDictionary<NSString *, id> *)advertisementData
                  RSSI:(NSNumber *)RSSI {
    (void)central;
    if (!self.pairingActive || self.activePeripheral) return;

    NSString *addr = [self addressForPeripheral:peripheral];
    NSString *name = peripheral.name ?: advertisementData[CBAdvertisementDataLocalNameKey];
    BOOL macMatched = [self matchesTargetMac:addr];
    BOOL nameLooksFocusPen = (name &&
        ([name rangeOfString:@"Focus Pen" options:NSCaseInsensitiveSearch].location != NSNotFound ||
         [name rangeOfString:@"Xiaomi" options:NSCaseInsensitiveSearch].location != NSNotFound));

    if (self.targetMacPrimary) {
        if (!macMatched) {
            if (addr != nil || !nameLooksFocusPen) return;
            NSArray<CBUUID *> *svcs = advertisementData[CBAdvertisementDataServiceUUIDsKey];
            BOOL hasHid = NO;
            CBUUID *hidUuid = [CBUUID UUIDWithString:@"1812"];
            for (CBUUID *u in svcs) {
                if ([u isEqual:hidUuid]) { hasHid = YES; break; }
            }
            if (!hasHid) return;
        }
    } else {
        if (!nameLooksFocusPen) return;
        NSArray<CBUUID *> *svcs = advertisementData[CBAdvertisementDataServiceUUIDsKey];
        BOOL hasHid = NO;
        CBUUID *hidUuid = [CBUUID UUIDWithString:@"1812"];
        for (CBUUID *u in svcs) {
            if ([u isEqual:hidUuid]) { hasHid = YES; break; }
        }
        if (!hasHid) return;
    }

    [self logLine:[NSString stringWithFormat:@"dock-pair: matched peripheral uuid=%@ addr=%@ name=\"%@\" rssi=%d",
                   peripheral.identifier.UUIDString, addr ?: @"n/a", name ?: @"", RSSI ? RSSI.intValue : 0]];
    [self stopScan];
    self.activePeripheral = peripheral;
    peripheral.delegate = self;
    [self.central connectPeripheral:peripheral options:nil];
    [self requestPairIfSupported:peripheral];
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
    (void)central;
    [self logLine:[NSString stringWithFormat:@"dock-pair: connected to %@; discovering HID service 0x1812",
                   peripheral.identifier.UUIDString]];
    [peripheral discoverServices:@[[CBUUID UUIDWithString:@"1812"]]];
}

- (void)centralManager:(CBCentralManager *)central didFailToConnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    (void)central;
    (void)peripheral;
    [self logLine:[NSString stringWithFormat:@"dock-pair: connect failed: %@",
                   error ? error.localizedDescription : @"unknown"]];
    self.activePeripheral = nil;
    [self finishPairing:NO message:(error ? error.localizedDescription : @"connect failed")];
}

- (void)centralManager:(CBCentralManager *)central didDisconnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    (void)central;
    (void)peripheral;
    [self logLine:[NSString stringWithFormat:@"dock-pair: disconnected: %@",
                   error ? error.localizedDescription : @"clean"]];
    self.activePeripheral = nil;
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
    if (error) {
        [self logLine:[NSString stringWithFormat:@"dock-pair: service discovery error: %@", error.localizedDescription]];
        return;
    }
    for (CBService *svc in peripheral.services) {
        [peripheral discoverCharacteristics:nil forService:svc];
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverCharacteristicsForService:(CBService *)service error:(NSError *)error {
    (void)peripheral;
    if (error) return;
    [self logLine:[NSString stringWithFormat:@"dock-pair: discovered %lu characteristics on service %@",
                   (unsigned long)service.characteristics.count, service.UUID.UUIDString]];
}

@end

// ============================================================================
// Safe UserNotifications Wrapper (Never Crashes Outside .app Bundle)
// ============================================================================

static BOOL gNotificationsUnavailable = NO;

static BOOL hasValidAppBundleForNotifications(void) {
    if (gNotificationsUnavailable) return NO;
    NSString *bid = NSBundle.mainBundle.bundleIdentifier;
    return (bid != nil && bid.length > 0 && [NSBundle.mainBundle.bundlePath hasSuffix:@".app"]);
}

static void requestNotificationPermissionIfBundled(void) {
    if (!hasValidAppBundleForNotifications()) return;
    if (@available(macOS 10.14, *)) {
        @try {
            UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
            [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound)
                                  completionHandler:^(BOOL granted, NSError *error) {
                (void)granted;
                (void)error;
            }];
        } @catch (NSException *ex) {
            (void)ex;
            gNotificationsUnavailable = YES;
        }
    }
}

static void postLocalNotificationIfEnabled(NSString *identifier, NSString *title, NSString *body) {
    if (![[NSUserDefaults standardUserDefaults] boolForKey:kPrefEnableNotifications]) return;
    if (!hasValidAppBundleForNotifications()) return;
    if (@available(macOS 10.14, *)) {
        @try {
            UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
            [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
                if (settings.authorizationStatus != UNAuthorizationStatusAuthorized &&
                    settings.authorizationStatus != UNAuthorizationStatusProvisional) {
                    return;
                }
                UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
                content.title = title;
                content.body = body;
                UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:identifier
                                                                                  content:content
                                                                                  trigger:nil];
                [center addNotificationRequest:req withCompletionHandler:nil];
            }];
        } @catch (NSException *ex) {
            (void)ex;
            gNotificationsUnavailable = YES;
        }
    }
}

// ============================================================================
// Live Kernel Feel Sysctl Readers & Safe Serialized Async Writer
// ============================================================================

static BOOL readKernelSysctlInt32(const char *key, int32_t *outVal) {
    ShengPenKernelSysctlId oidId = sheng_pen_sysctl_lookup(key, NULL, NULL);
    if (oidId == SHENG_SYSCTL_NONE) return NO;
    const char *canonical = sheng_pen_sysctl_canonical_name(oidId);
    if (!canonical) return NO;

    int32_t val = 0;
    size_t sz = sizeof(val);
    int rc = sysctlbyname(canonical, &val, &sz, NULL, 0);
    if (rc == 0 && sz == sizeof(int32_t)) {
        if (outVal) *outVal = val;
        return YES;
    }
    if (rc != 0 && errno == ENOMEM) {
        int64_t val64 = 0;
        size_t sz64 = sizeof(val64);
        if (sysctlbyname(canonical, &val64, &sz64, NULL, 0) == 0 &&
            sz64 == sizeof(int64_t) &&
            val64 >= INT32_MIN && val64 <= INT32_MAX) {
            if (outVal) *outVal = (int32_t)val64;
            return YES;
        }
    }
    return NO;
}

static uint8_t readCurrentKernelFeel(ShengPenKernelFeelConfig *outFeel) {
    ShengPenKernelFeelConfig kf;
    memset(&kf, 0, sizeof(kf));
    kf.syncEnabled = 1u;
    kf.liftDrop = SHENG_PEN_SYSCTL_LIFT_DROP_DEFAULT;
    kf.tapSlop  = SHENG_PEN_SYSCTL_TAP_SLOP_TABLET;
    kf.pmax     = SHENG_PEN_SYSCTL_PMAX_STD;

    uint8_t mask = 0u;
    int32_t v = 0;
    if (readKernelSysctlInt32("kern.unixnu_pen_hover_move", &v)) {
        kf.hoverMove = sheng_pen_clamp_i32(v, SHENG_PEN_SYSCTL_HOVER_MOVE_MIN, SHENG_PEN_SYSCTL_HOVER_MOVE_MAX);
        mask |= SHENG_PEN_SYSCTL_MASK_HOVER_MOVE;
    }
    if (readKernelSysctlInt32("kern.unixnu_pen_lift_drop", &v)) {
        kf.liftDrop = sheng_pen_clamp_i32(v, SHENG_PEN_SYSCTL_LIFT_DROP_MIN, SHENG_PEN_SYSCTL_LIFT_DROP_MAX);
        mask |= SHENG_PEN_SYSCTL_MASK_LIFT_DROP;
    }
    if (readKernelSysctlInt32("kern.unixnu_pen_tap_slop", &v)) {
        kf.tapSlop = sheng_pen_clamp_i32(v, SHENG_PEN_SYSCTL_TAP_SLOP_MIN, SHENG_PEN_SYSCTL_TAP_SLOP_MAX);
        mask |= SHENG_PEN_SYSCTL_MASK_TAP_SLOP;
    }
    if (readKernelSysctlInt32("kern.unixnu_pen_pmax", &v)) {
        kf.pmax = sheng_pen_clamp_i32(v, SHENG_PEN_SYSCTL_PMAX_MIN, SHENG_PEN_SYSCTL_PMAX_MAX);
        mask |= SHENG_PEN_SYSCTL_MASK_PMAX;
    }
    if (outFeel) *outFeel = kf;
    return mask;
}

static BOOL runSysctlHelperTask(NSString *executablePath, NSArray<NSString *> *arguments) {
    if (!executablePath || executablePath.length == 0) return NO;
    @try {
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:executablePath];
        task.arguments = arguments ?: @[];
        task.standardInput = [NSFileHandle fileHandleWithNullDevice];
        task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
        task.standardError = [NSFileHandle fileHandleWithNullDevice];
        NSError *err = nil;
        if (![task launchAndReturnError:&err]) {
            return NO;
        }
        [task waitUntilExit];
        return (task.terminationStatus == 0);
    } @catch (NSException *ex) {
        (void)ex;
        return NO;
    }
}

static BOOL executeSysctlBatchBlocking(const ShengPenSysctlBatch *batch, BOOL allowInteractivePrompt) {
    if (!batch || batch->count == 0u) return YES;

    NSMutableArray<NSString *> *assigns = [NSMutableArray arrayWithCapacity:batch->count];
    for (uint32_t i = 0u; i < batch->count && i < 4u; ++i) {
        NSString *s = [NSString stringWithUTF8String:batch->assignments[i]];
        if (s.length > 0) [assigns addObject:s];
    }
    if (assigns.count == 0) return YES;

    // 1. Fast path (~15 ms): single passwordless sudo -n call for the whole diff batch
    NSMutableArray<NSString *> *batchArgs = [NSMutableArray arrayWithObjects:@"-n", @"/usr/sbin/sysctl", @"-w", nil];
    [batchArgs addObjectsFromArray:assigns];
    if (runSysctlHelperTask(@"/usr/bin/sudo", batchArgs)) {
        return YES;
    }

    // 2. Backwards-compatible silent fallback for v2.2 per-OID sudoers rules
    if (assigns.count > 1) {
        BOOL allOk = YES;
        for (NSString *a in assigns) {
            if (!runSysctlHelperTask(@"/usr/bin/sudo", @[@"-n", @"/usr/sbin/sysctl", @"-w", a])) {
                allOk = NO;
                break;
            }
        }
        if (allOk) return YES;
    }

    // 3. Interactive elevation ONLY when explicitly requested from Preferences Window
    if (!allowInteractivePrompt) {
        return NO;
    }
    NSString *joined = [assigns componentsJoinedByString:@" "];
    NSString *appleScript = [NSString stringWithFormat:
        @"do shell script \"/usr/sbin/sysctl -w %@\" with administrator privileges",
        joined];
    return runSysctlHelperTask(@"/usr/bin/osascript", @[@"-e", appleScript]);
}

// ============================================================================
// Stylus Event Engine (Unified 3x2 Keys + Air-Mouse Filter + Smooth Scroll)
// ============================================================================

@class ShengPenEventEngine;

@protocol ShengPenEventEngineDelegate <NSObject>
@optional
- (void)eventEngineDidRequestNextProfile:(ShengPenEventEngine *)engine;
- (void)eventEngine:(ShengPenEventEngine *)engine didRequestTargetProfileId:(NSString *)profileId;
@end

@interface ShengPenHidBridge : NSObject
@property (atomic, weak) ShengPenEventEngine *engine;
- (BOOL)isCancelled;
- (void)markCancelled;
@end

@implementation ShengPenHidBridge {
    atomic_bool _cancelled;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        atomic_init(&_cancelled, false);
    }
    return self;
}

- (BOOL)isCancelled {
    return atomic_load(&_cancelled) ? YES : NO;
}

- (void)markCancelled {
    atomic_store(&_cancelled, true);
}

@end

@interface ShengPenEventEngine : NSObject
@property (nonatomic, weak) id<ShengPenEventEngineDelegate> delegate;
@property (nonatomic, assign, readonly) BOOL isRunning;
@property (nonatomic, assign, readonly) BOOL needsTap;
@property (nonatomic, assign, readonly) BOOL hidInputObserved;
- (instancetype)initWithProfile:(const ShengPenProfile *)profile enableFocusAirMouse:(BOOL)enableAirMouse;
- (void)updateProfile:(const ShengPenProfile *)profile
  enableFocusAirMouse:(BOOL)enableAirMouse
      profileSwitched:(BOOL)profileSwitched;
- (void)syncRunningState;
- (void)retryHidManagerIfNeeded;
- (void)syncKernelR2BaselineFromDiag:(const ShengPenKernelDiag *)diag nowMs:(uint64_t)nowMs;
- (void)stop;
- (void)handleHidUsage:(uint32_t)usage pressed:(BOOL)pressed;
- (void)recordPenAirMouseMotion;
- (void)handleHidDeviceRemoved;
- (CGEventRef)handleTapEvent:(CGEventRef)event type:(CGEventType)type;
@end

static void focusPenHidInputCallback(void *context, IOReturn result, void *sender, IOHIDValueRef value) {
    (void)result;
    (void)sender;
    if (!context || !value) return;
    ShengPenHidBridge *bridge = (__bridge ShengPenHidBridge *)context;
    if ([bridge isCancelled]) return;
    IOHIDElementRef elem = IOHIDValueGetElement(value);
    if (!elem) return;

    ShengPenEventEngine *engine = bridge.engine;
    if (!engine) return;

    uint32_t page  = IOHIDElementGetUsagePage(elem);
    uint32_t usage = IOHIDElementGetUsage(elem);

    if (page == kHIDPage_KeyboardOrKeypad) {
        if (sheng_pen_key_slot_from_hid_usage(usage) == SHENG_PEN_KEY_NONE) return;
        BOOL pressed = (IOHIDValueGetIntegerValue(value) != 0);
        [engine handleHidUsage:usage pressed:pressed];
        return;
    }

    // Passively observe 0022:4D80/4D81 Mouse interface (UsagePage=1, Usage=2 / Report ID 1)
    // relative motion to detect Focus key IMU air-mouse reports without ever seizing the device.
    if (page == kHIDPage_GenericDesktop &&
        (usage == kHIDUsage_GD_X || usage == kHIDUsage_GD_Y || usage == kHIDUsage_GD_Wheel)) {
        if (IOHIDValueGetIntegerValue(value) != 0) {
            IOHIDDeviceRef dev = IOHIDElementGetDevice(elem);
            if (dev && (IOHIDDeviceConformsTo(dev, kHIDPage_GenericDesktop, kHIDUsage_GD_Mouse) ||
                        IOHIDDeviceConformsTo(dev, kHIDPage_GenericDesktop, kHIDUsage_GD_Pointer))) {
                [engine recordPenAirMouseMotion];
            }
        }
    }
}

static void focusPenHidRemovalCallback(void *context, IOReturn result, void *sender, IOHIDDeviceRef device) {
    (void)result;
    (void)sender;
    (void)device;
    if (!context) return;
    ShengPenHidBridge *bridge = (__bridge ShengPenHidBridge *)context;
    if ([bridge isCancelled]) return;
    ShengPenEventEngine *engine = bridge.engine;
    if (engine) {
        [engine handleHidDeviceRemoved];
    }
}

static CGEventRef eventTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    (void)proxy;
    if (!refcon) return event;
    ShengPenEventEngine *engine = (__bridge ShengPenEventEngine *)refcon;
    return [engine handleTapEvent:event type:type];
}

@implementation ShengPenEventEngine {
    ShengPenProfile       _profile;
    BOOL                  _enableFocusAirMouse;
    ShengPenKeyEngine     _keyEngine;
    ShengPenScrollEngine  _scrollEngine;
    ShengPenButtonGlide   _btnGlide;
    ShengPenKeyCorrelator  _correlator;
    ShengPenClickTracker   _clickTracker;
    ShengPenAirMouseAnchor _airMouseAnchor;
    os_unfair_lock         _correlatorLock;
    CFMachPortRef         _eventTap;
    CFRunLoopSourceRef    _tapSource;
    IOHIDManagerRef       _hidManager;
    ShengPenHidBridge    *_hidBridge;
    dispatch_queue_t      _hidQueue;
    atomic_bool           _hidEverDelivered;
    atomic_bool           _hidFocusPressed;
    atomic_uint_least64_t _lastPenAirMouseNs;
    dispatch_source_t     _inertiaTimer;
    dispatch_source_t     _btnGlideTimer;
    dispatch_source_t     _lowerKeyTimer;
    dispatch_source_t     _upperKeyTimer;
    dispatch_source_t     _focusKeyTimer;
    AXUIElementRef        _axSystemWide;
    uint32_t              _lastKernelR2Count;
    BOOL                  _hasKernelR2Baseline;
    uint64_t              _lastPenKeyDownMs;
    BOOL                  _cgFocusHeld;
    BOOL                  _penTipDown;
    BOOL                  _pendingSyntheticUp;
    CGPoint               _pendingSyntheticUpPt;
    int64_t               _pendingSyntheticUpClickCount;
    uint64_t              _pendingSyntheticUpGen;
    BOOL                  _consumedHoldRightDown;
    BOOL                  _consumedHoldOtherDown;
}

- (instancetype)initWithProfile:(const ShengPenProfile *)profile enableFocusAirMouse:(BOOL)enableAirMouse {
    self = [super init];
    if (self) {
        _correlatorLock = OS_UNFAIR_LOCK_INIT;
        atomic_init(&_hidEverDelivered, false);
        atomic_init(&_hidFocusPressed, false);
        atomic_init(&_lastPenAirMouseNs, 0ull);
        _enableFocusAirMouse = enableAirMouse;
        if (profile) {
            _profile = *profile;
            sheng_pen_profile_sanitize(&_profile);
        } else {
            sheng_pen_profile_init_tablet(&_profile);
        }
        sheng_pen_key_engine_init(&_keyEngine);
        sheng_pen_scroll_engine_init(&_scrollEngine);
        sheng_pen_btn_glide_init(&_btnGlide);
        sheng_pen_key_correlator_init(&_correlator);
        sheng_pen_click_tracker_init(&_clickTracker);
        sheng_pen_air_mouse_anchor_reset(&_airMouseAnchor);
        _hidQueue = dispatch_queue_create("com.unixnu.sheng-pen-dock.hid",
                                          dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                                                  QOS_CLASS_USER_INTERACTIVE, 0));
        _axSystemWide = AXUIElementCreateSystemWide();
        if (_axSystemWide) {
            AXUIElementSetMessagingTimeout(_axSystemWide, 0.05f);
        }
    }
    return self;
}

- (void)dealloc {
    [self stop];
    if (_axSystemWide) {
        CFRelease(_axSystemWide);
        _axSystemWide = NULL;
    }
}

- (BOOL)isRunning {
    return (_eventTap != NULL);
}

- (BOOL)hidInputObserved {
    return atomic_load(&_hidEverDelivered) ? YES : NO;
}

- (BOOL)needsTap {
    if (!_enableFocusAirMouse) return YES;
    return (sheng_pen_profile_needs_event_tap(&_profile) != 0);
}

- (void)cancelKeyTimerForSlot:(ShengPenKeySlot)slot {
    if (slot == SHENG_PEN_KEY_LOWER && _lowerKeyTimer) {
        dispatch_source_cancel(_lowerKeyTimer);
        _lowerKeyTimer = nil;
    } else if (slot == SHENG_PEN_KEY_UPPER && _upperKeyTimer) {
        dispatch_source_cancel(_upperKeyTimer);
        _upperKeyTimer = nil;
    } else if (slot == SHENG_PEN_KEY_FOCUS && _focusKeyTimer) {
        dispatch_source_cancel(_focusKeyTimer);
        _focusKeyTimer = nil;
    }
}

- (void)cancelAllKeyTimersAndResetEngine:(BOOL)resetCorrelator {
    for (int s = (int)SHENG_PEN_KEY_LOWER; s < (int)SHENG_PEN_KEY_SLOTS; ++s) {
        [self cancelKeyTimerForSlot:(ShengPenKeySlot)s];
    }
    uint8_t cancelTimers = 0u, stopGlide = 0u, stopHold = 0u;
    sheng_pen_key_engine_reset_all(&_keyEngine, &cancelTimers, &stopGlide, &stopHold);
    (void)cancelTimers;
    if (stopGlide || _btnGlide.active || _btnGlide.phaseOpen || _btnGlide.momentumPhaseOpen) {
        [self cancelButtonGlide];
    }
    if (stopHold) {
        ShengPenScrollOutput relOut;
        sheng_pen_scroll_on_hold_key_released(&_scrollEngine, &_profile, monotonicNowMs(), &relOut);
        [self applyScrollOutput:&relOut];
    }
    if (resetCorrelator) {
        os_unfair_lock_lock(&_correlatorLock);
        sheng_pen_key_correlator_init(&_correlator);
        os_unfair_lock_unlock(&_correlatorLock);
    }
}

- (void)updateProfile:(const ShengPenProfile *)profile
  enableFocusAirMouse:(BOOL)enableAirMouse
      profileSwitched:(BOOL)profileSwitched {
    if (!profile) return;
    ShengPenProfile clean = *profile;
    sheng_pen_profile_sanitize(&clean);
    BOOL modeChanged = (clean.scrollMode != _profile.scrollMode);
    _profile = clean;
    _enableFocusAirMouse = enableAirMouse;
    if (enableAirMouse) {
        atomic_store(&_lastPenAirMouseNs, 0ull);
        sheng_pen_air_mouse_anchor_clear_latch(&_airMouseAnchor);
    }

    if (profileSwitched || modeChanged) {
        // H-2: Never wipe _correlator on profile switch so an in-flight physical pen
        // button hold (e.g. 0ms instant SWITCH_PROFILE_*) still pairs its KeyUp and
        // executes the B2-1 r2 baseline resync cleanly.
        [self cancelAllKeyTimersAndResetEngine:NO];
        [self cancelButtonGlide];
        ShengPenScrollOutput cancelOut;
        sheng_pen_scroll_on_cancel_all(&_scrollEngine, &cancelOut);
        [self applyScrollOutput:&cancelOut];
        [self stopInertiaTimer];
        [self flushPendingSyntheticLeftUp];
        sheng_pen_scroll_engine_init(&_scrollEngine);
        _consumedHoldRightDown = NO;
        _consumedHoldOtherDown = NO;
        _penTipDown = NO;
    }
    [self syncRunningState];
}

- (void)syncRunningState {
    if (!self.needsTap || !AXIsProcessTrusted()) {
        [self stop];
        return;
    }
    if (!_eventTap) {
        [self start];
    } else if (!_hidManager && CGPreflightListenEventAccess()) {
        [self startHidManagerIfPossible];
    }
}

- (void)retryHidManagerIfNeeded {
    if (!_eventTap || !CGPreflightListenEventAccess()) return;
    if (!_hidManager || !atomic_load(&_hidEverDelivered)) {
        [self stopHidManager];
        [self startHidManagerIfPossible];
    }
}

- (void)startHidManagerIfPossible {
    if (_hidManager) return;
    // Strictly passive kIOHIDOptionsTypeNone (NEVER seize hardware!)
    IOHIDManagerRef mgr = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    if (!mgr) return;

    NSArray *criteria = @[
        @{ @kIOHIDVendorIDKey: @(kPenVidXiaomi), @kIOHIDProductIDKey: @(kPenPidM80p) },
        @{ @kIOHIDVendorIDKey: @(kPenVidXiaomi), @kIOHIDProductIDKey: @(kPenPidP81c) }
    ];
    IOHIDManagerSetDeviceMatchingMultiple(mgr, (__bridge CFArrayRef)criteria);

    IOReturn openRc = IOHIDManagerOpen(mgr, kIOHIDOptionsTypeNone);
    if (openRc != kIOReturnSuccess) {
        CFRelease(mgr);
        return;
    }

    ShengPenHidBridge *bridge = [[ShengPenHidBridge alloc] init];
    bridge.engine = self;

    IOHIDManagerRegisterInputValueCallback(mgr, focusPenHidInputCallback, (__bridge void *)bridge);
    IOHIDManagerRegisterDeviceRemovalCallback(mgr, focusPenHidRemovalCallback, (__bridge void *)bridge);
    IOHIDManagerSetDispatchQueue(mgr, _hidQueue);
    IOHIDManagerSetCancelHandler(mgr, ^{
        (void)bridge;
        IOHIDManagerClose(mgr, kIOHIDOptionsTypeNone);
        CFRelease(mgr);
    });
    IOHIDManagerActivate(mgr);

    _hidBridge = bridge;
    _hidManager = mgr;
}

- (void)stopHidManager {
    if (_hidBridge) {
        [_hidBridge markCancelled];
        _hidBridge.engine = nil;
        _hidBridge = nil;
    }
    if (_hidManager) {
        IOHIDManagerRef mgr = _hidManager;
        _hidManager = NULL;
        IOHIDManagerCancel(mgr);
    }
}

- (void)start {
    if (_eventTap) return;
    if (!AXIsProcessTrusted()) return;

    os_unfair_lock_lock(&_correlatorLock);
    sheng_pen_key_correlator_init(&_correlator);
    os_unfair_lock_unlock(&_correlatorLock);
    atomic_store(&_hidEverDelivered, false);
    atomic_store(&_hidFocusPressed, false);
    atomic_store(&_lastPenAirMouseNs, 0ull);
    _lastPenKeyDownMs = 0ull;
    _cgFocusHeld = NO;
    _penTipDown = NO;
    sheng_pen_air_mouse_anchor_reset(&_airMouseAnchor);
    sheng_pen_scroll_engine_init(&_scrollEngine);
    [self cancelAllKeyTimersAndResetEngine:YES];

    ShengPenDockSnapshot baseSnap;
    memset(&baseSnap, 0, sizeof(baseSnap));
    populateKernelDiag(&baseSnap);
    if (baseSnap.diag.present) {
        _lastKernelR2Count = baseSnap.diag.r2Count;
        _hasKernelR2Baseline = YES;
    } else {
        _hasKernelR2Baseline = NO;
    }

    [self startHidManagerIfPossible];

    _consumedHoldRightDown = NO;
    _consumedHoldOtherDown = NO;

    CGEventMask mask =
        CGEventMaskBit(kCGEventLeftMouseDown) |
        CGEventMaskBit(kCGEventLeftMouseDragged) |
        CGEventMaskBit(kCGEventLeftMouseUp) |
        CGEventMaskBit(kCGEventRightMouseDown) |
        CGEventMaskBit(kCGEventRightMouseDragged) |
        CGEventMaskBit(kCGEventRightMouseUp) |
        CGEventMaskBit(kCGEventOtherMouseDown) |
        CGEventMaskBit(kCGEventOtherMouseDragged) |
        CGEventMaskBit(kCGEventOtherMouseUp) |
        CGEventMaskBit(kCGEventMouseMoved) |
        CGEventMaskBit(kCGEventTabletProximity) |
        CGEventMaskBit(kCGEventKeyDown) |
        CGEventMaskBit(kCGEventKeyUp) |
        CGEventMaskBit(kCGEventScrollWheel);

    _eventTap = CGEventTapCreate(kCGSessionEventTap,
                                 kCGHeadInsertEventTap,
                                 kCGEventTapOptionDefault,
                                 mask,
                                 eventTapCallback,
                                 (__bridge void *)self);
    if (!_eventTap) {
        [self stopHidManager];
        return;
    }

    _tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, _eventTap, 0);
    if (!_tapSource) {
        CFMachPortInvalidate(_eventTap);
        CFRelease(_eventTap);
        _eventTap = NULL;
        [self stopHidManager];
        return;
    }

    CFRunLoopAddSource(CFRunLoopGetMain(), _tapSource, kCFRunLoopCommonModes);
    CGEventTapEnable(_eventTap, true);
}

- (void)stop {
    [self cancelAllKeyTimersAndResetEngine:YES];
    [self cancelButtonGlide];
    ShengPenScrollOutput cancelOut;
    sheng_pen_scroll_on_cancel_all(&_scrollEngine, &cancelOut);
    [self applyScrollOutput:&cancelOut];
    [self stopInertiaTimer];
    [self flushPendingSyntheticLeftUp];
    if (_eventTap) {
        CGEventTapEnable(_eventTap, false);
    }
    if (_tapSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), _tapSource, kCFRunLoopCommonModes);
        CFRelease(_tapSource);
        _tapSource = NULL;
    }
    if (_eventTap) {
        CFMachPortInvalidate(_eventTap);
        CFRelease(_eventTap);
        _eventTap = NULL;
    }
    [self stopHidManager];

    os_unfair_lock_lock(&_correlatorLock);
    sheng_pen_key_correlator_init(&_correlator);
    os_unfair_lock_unlock(&_correlatorLock);
    atomic_store(&_hidEverDelivered, false);
    atomic_store(&_hidFocusPressed, false);
    atomic_store(&_lastPenAirMouseNs, 0ull);
    _lastPenKeyDownMs = 0ull;
    _cgFocusHeld = NO;
    _penTipDown = NO;
    _consumedHoldRightDown = NO;
    _consumedHoldOtherDown = NO;
    sheng_pen_scroll_engine_init(&_scrollEngine);
    sheng_pen_btn_glide_init(&_btnGlide);
    sheng_pen_click_tracker_init(&_clickTracker);
    sheng_pen_air_mouse_anchor_reset(&_airMouseAnchor);
}

- (void)startButtonGlideTimer {
    if (_btnGlideTimer) return;
    __weak ShengPenEventEngine *weakSelf = self;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SHENG_PEN_BTN_GLIDE_STEP_MS * NSEC_PER_MSEC)),
                              (uint64_t)(SHENG_PEN_BTN_GLIDE_STEP_MS * NSEC_PER_MSEC),
                              (uint64_t)(1 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(timer, ^{
        ShengPenEventEngine *strongSelf = weakSelf;
        if (!strongSelf) return;
        ShengPenButtonGlideOutput out;
        sheng_pen_btn_glide_tick(&strongSelf->_btnGlide, monotonicNowMs(), &out);
        [strongSelf applyButtonGlideOutput:&out];
    });
    _btnGlideTimer = timer;
    dispatch_resume(timer);
}

- (void)stopButtonGlideTimer {
    if (_btnGlideTimer) {
        dispatch_source_cancel(_btnGlideTimer);
        _btnGlideTimer = nil;
    }
}

- (void)applyButtonGlideOutput:(const ShengPenButtonGlideOutput *)out {
    if (!out) return;
    if (out->emitCancelPrev) {
        [self postSyntheticScrollDx:0
                                 dy:0
                        scrollPhase:out->prevClosePhase
                      momentumPhase:out->prevCloseMomentumPhase];
    }
    if (out->stopTimer) {
        [self stopButtonGlideTimer];
    }
    if (out->emitScroll) {
        [self postSyntheticScrollDx:0
                                 dy:out->scrollDy
                        scrollPhase:out->scrollPhase
                      momentumPhase:out->momentumPhase];
    }
    if (out->startTimer) {
        [self startButtonGlideTimer];
    }
}

- (void)cancelButtonGlide {
    ShengPenButtonGlideOutput out;
    sheng_pen_btn_glide_cancel(&_btnGlide, &out);
    [self applyButtonGlideOutput:&out];
    [self stopButtonGlideTimer];
}

- (void)startKeyLongPressTimerForSlot:(ShengPenKeySlot)slot
                           generation:(uint64_t)gen
                              delayMs:(uint32_t)delayMs {
    if (slot <= SHENG_PEN_KEY_NONE || slot >= SHENG_PEN_KEY_SLOTS) return;
    [self cancelKeyTimerForSlot:slot];

    uint32_t clampedMs = sheng_pen_clamp_u32(delayMs, SHENG_PEN_LONG_PRESS_MIN_MS, SHENG_PEN_LONG_PRESS_MAX_MS);
    __weak ShengPenEventEngine *weakSelf = self;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)((uint64_t)clampedMs * NSEC_PER_MSEC)),
                              DISPATCH_TIME_FOREVER,
                              (uint64_t)(5 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(timer, ^{
        ShengPenEventEngine *strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf cancelKeyTimerForSlot:slot];
        ShengPenKeyEngineOutput out;
        sheng_pen_key_engine_on_timer(&strongSelf->_keyEngine, &strongSelf->_profile, slot, gen, &out);
        [strongSelf applyKeyEngineOutput:&out forSlot:slot nowMs:monotonicNowMs()];
    });
    if (slot == SHENG_PEN_KEY_LOWER) {
        _lowerKeyTimer = timer;
    } else if (slot == SHENG_PEN_KEY_UPPER) {
        _upperKeyTimer = timer;
    } else if (slot == SHENG_PEN_KEY_FOCUS) {
        _focusKeyTimer = timer;
    }
    dispatch_resume(timer);
}

- (void)startInertiaTimer {
    if (_inertiaTimer) return;
    __weak ShengPenEventEngine *weakSelf = self;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_MSEC)),
                              (uint64_t)(8 * NSEC_PER_MSEC),
                              (uint64_t)(1 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(timer, ^{
        ShengPenEventEngine *strongSelf = weakSelf;
        if (!strongSelf) return;
        ShengPenScrollOutput out;
        sheng_pen_scroll_on_inertia_tick(&strongSelf->_scrollEngine, monotonicNowMs(), &out);
        [strongSelf applyScrollOutput:&out];
    });
    _inertiaTimer = timer;
    dispatch_resume(timer);
}

- (void)stopInertiaTimer {
    if (_inertiaTimer) {
        dispatch_source_cancel(_inertiaTimer);
        _inertiaTimer = nil;
    }
}

- (void)recordPenAirMouseMotion {
    atomic_store_explicit(&_lastPenAirMouseNs, monotonicNowNs(), memory_order_release);
}

- (void)handleHidUsage:(uint32_t)usage pressed:(BOOL)pressed {
    ShengPenKeySlot slot = sheng_pen_key_slot_from_hid_usage(usage);
    if (slot == SHENG_PEN_KEY_NONE) return;
    atomic_store_explicit(&_hidEverDelivered, true, memory_order_release);
    if (slot == SHENG_PEN_KEY_FOCUS) {
        atomic_store_explicit(&_hidFocusPressed, pressed ? true : false, memory_order_release);
    }
    uint64_t nowMs = monotonicNowMs();

    os_unfair_lock_lock(&_correlatorLock);
    sheng_pen_key_correlator_record_hid(&_correlator, slot, pressed ? 1 : 0, nowMs);
    os_unfair_lock_unlock(&_correlatorLock);

    if (!pressed) {
        __weak ShengPenEventEngine *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            ShengPenEventEngine *strongSelf = weakSelf;
            if (!strongSelf) return;
            if (strongSelf->_keyEngine.slots[slot].active &&
                strongSelf->_keyEngine.slots[slot].continuousActive &&
                strongSelf->_keyEngine.slots[slot].activeContinuousAction == SHENG_ACT_HOLD_SCROLL) {
                ShengPenScrollOutput out;
                sheng_pen_scroll_on_hold_key_released(&strongSelf->_scrollEngine,
                                                      &strongSelf->_profile,
                                                      monotonicNowMs(),
                                                      &out);
                [strongSelf applyScrollOutput:&out];
            }
        });
    }
}

- (void)handleHidDeviceRemoved {
    os_unfair_lock_lock(&_correlatorLock);
    sheng_pen_key_correlator_init(&_correlator);
    os_unfair_lock_unlock(&_correlatorLock);
    atomic_store_explicit(&_hidFocusPressed, false, memory_order_release);
    atomic_store_explicit(&_lastPenAirMouseNs, 0ull, memory_order_release);

    __weak ShengPenEventEngine *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        ShengPenEventEngine *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_cgFocusHeld = NO;
        sheng_pen_air_mouse_anchor_reset(&strongSelf->_airMouseAnchor);
        [strongSelf cancelAllKeyTimersAndResetEngine:YES];
    });
}

- (BOOL)isHoldScrollKeyHeld {
    if (sheng_pen_key_engine_is_hold_scroll_active(&_keyEngine)) return YES;
    return NO;
}

- (CGPoint)currentCursorPoint {
    CGEventRef tmp = CGEventCreate(NULL);
    if (!tmp) return CGPointZero;
    CGPoint pt = CGEventGetLocation(tmp);
    CFRelease(tmp);
    return pt;
}

- (void)postTaggedEvent:(CGEventRef)ev {
    if (!ev) return;
    CGEventSetIntegerValueField(ev, kCGEventSourceUserData, SHENG_PEN_EVENT_MAGIC);
    CGEventPost(kCGSessionEventTap, ev);
    CFRelease(ev);
}

- (void)postSyntheticScrollDx:(int32_t)dx
                           dy:(int32_t)dy
                  scrollPhase:(ShengPenScrollPhase)scrollPhase
                momentumPhase:(ShengPenMomentumPhase)momentumPhase {
    if (dx == 0 && dy == 0 &&
        scrollPhase == SHENG_SCROLL_PHASE_NONE &&
        momentumPhase == SHENG_MOMENTUM_NONE) {
        return;
    }
    CGEventRef ev = CGEventCreateScrollWheelEvent2(NULL, kCGScrollEventUnitPixel, 2, dy, dx, 0);
    if (!ev) return;
    CGEventSetIntegerValueField(ev, kCGScrollWheelEventIsContinuous, 1);
    CGEventSetIntegerValueField(ev, kCGScrollWheelEventScrollPhase, (int64_t)scrollPhase);
    CGEventSetIntegerValueField(ev, kCGScrollWheelEventMomentumPhase, (int64_t)momentumPhase);
    [self postTaggedEvent:ev];
}

- (void)flushPendingSyntheticLeftUp {
    if (!_pendingSyntheticUp) return;
    CGPoint pt = _pendingSyntheticUpPt;
    int64_t count = _pendingSyntheticUpClickCount;
    _pendingSyntheticUp = NO;
    _pendingSyntheticUpGen++;
    CGEventRef up = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, pt, kCGMouseButtonLeft);
    if (up) {
        CGEventSetIntegerValueField(up, kCGMouseEventClickState, count);
        [self postTaggedEvent:up];
    }
}

- (void)postSyntheticLeftClickAt:(CGPoint)pt {
    [self flushPendingSyntheticLeftUp];

    uint64_t nowMs = monotonicNowMs();
    int64_t clickCount = (int64_t)sheng_pen_click_tracker_next(&_clickTracker, pt.x, pt.y, nowMs);

    CGEventRef down = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, pt, kCGMouseButtonLeft);
    if (down) {
        CGEventSetIntegerValueField(down, kCGMouseEventClickState, clickCount);
        [self postTaggedEvent:down];
    }

    _pendingSyntheticUp = YES;
    _pendingSyntheticUpPt = pt;
    _pendingSyntheticUpClickCount = clickCount;
    uint64_t gen = ++_pendingSyntheticUpGen;

    __weak ShengPenEventEngine *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        ShengPenEventEngine *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf->_pendingSyntheticUp || strongSelf->_pendingSyntheticUpGen != gen) {
            return;
        }
        [strongSelf flushPendingSyntheticLeftUp];
    });
}

- (void)postSyntheticMouseClick:(CGEventType)downType upType:(CGEventType)upType button:(CGMouseButton)btn {
    CGPoint pt = [self currentCursorPoint];
    CGEventRef down = CGEventCreateMouseEvent(NULL, downType, pt, btn);
    CGEventRef up   = CGEventCreateMouseEvent(NULL, upType, pt, btn);
    [self postTaggedEvent:down];
    [self postTaggedEvent:up];
}

- (void)postSyntheticKey:(CGKeyCode)keyCode flags:(CGEventFlags)flags {
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, keyCode, true);
    CGEventRef up   = CGEventCreateKeyboardEvent(NULL, keyCode, false);
    if (down) {
        CGEventSetFlags(down, flags);
        [self postTaggedEvent:down];
    }
    if (up) {
        CGEventSetFlags(up, flags);
        [self postTaggedEvent:up];
    }
}

- (void)applyScrollOutput:(const ShengPenScrollOutput *)out {
    if (!out) return;
    if (out->stopInertiaTimer) {
        [self stopInertiaTimer];
    }
    if (out->emitClick) {
        [self postSyntheticLeftClickAt:CGPointMake(out->clickX, out->clickY)];
    }
    if (out->emitScroll) {
        [self postSyntheticScrollDx:out->scrollDx
                                 dy:out->scrollDy
                        scrollPhase:out->scrollPhase
                      momentumPhase:out->momentumPhase];
    }
    if (out->startInertiaTimer) {
        [self startInertiaTimer];
    }
}

- (void)executeDiscreteAction:(ShengPenAction)action targetProfileId:(const char *)targetProfileId {
    switch (action) {
        case SHENG_ACT_SWITCH_PROFILE_NEXT: {
            __weak ShengPenEventEngine *weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                ShengPenEventEngine *strongSelf = weakSelf;
                if (!strongSelf) return;
                id<ShengPenEventEngineDelegate> del = strongSelf.delegate;
                if ([del respondsToSelector:@selector(eventEngineDidRequestNextProfile:)]) {
                    [del eventEngineDidRequestNextProfile:strongSelf];
                }
            });
            break;
        }
        case SHENG_ACT_SWITCH_PROFILE_TARGET: {
            NSString *tid = (targetProfileId && targetProfileId[0])
                ? [NSString stringWithUTF8String:targetProfileId] : nil;
            __weak ShengPenEventEngine *weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                ShengPenEventEngine *strongSelf = weakSelf;
                if (!strongSelf) return;
                id<ShengPenEventEngineDelegate> del = strongSelf.delegate;
                if (tid && [del respondsToSelector:@selector(eventEngine:didRequestTargetProfileId:)]) {
                    [del eventEngine:strongSelf didRequestTargetProfileId:tid];
                } else if ([del respondsToSelector:@selector(eventEngineDidRequestNextProfile:)]) {
                    [del eventEngineDidRequestNextProfile:strongSelf];
                }
            });
            break;
        }
        case SHENG_ACT_UNDO:
            [self postSyntheticKey:6 flags:kCGEventFlagMaskCommand]; // Cmd+Z
            break;
        case SHENG_ACT_REDO:
            [self postSyntheticKey:6 flags:(kCGEventFlagMaskCommand | kCGEventFlagMaskShift)]; // Shift+Cmd+Z
            break;
        case SHENG_ACT_SCREENSHOT:
            [self postSyntheticKey:21 flags:(kCGEventFlagMaskCommand | kCGEventFlagMaskShift)]; // Shift+Cmd+4
            break;
        case SHENG_ACT_SCREENSHOT_FULL:
            [self postSyntheticKey:20 flags:(kCGEventFlagMaskCommand | kCGEventFlagMaskShift)]; // Shift+Cmd+3
            break;
        case SHENG_ACT_PAGE_DOWN:
            [self postSyntheticKey:(CGKeyCode)SHENG_PEN_VK_LOWER flags:0];
            break;
        case SHENG_ACT_PAGE_UP:
            [self postSyntheticKey:(CGKeyCode)SHENG_PEN_VK_UPPER flags:0];
            break;
        case SHENG_ACT_RIGHT_CLICK:
            [self postSyntheticMouseClick:kCGEventRightMouseDown
                                   upType:kCGEventRightMouseUp
                                   button:kCGMouseButtonRight];
            break;
        case SHENG_ACT_COPY:
            [self postSyntheticKey:8 flags:kCGEventFlagMaskCommand]; // Cmd+C
            break;
        case SHENG_ACT_PASTE:
            [self postSyntheticKey:9 flags:kCGEventFlagMaskCommand]; // Cmd+V
            break;
        case SHENG_ACT_SPACE:
            [self postSyntheticKey:49 flags:0]; // Space
            break;
        case SHENG_ACT_ESCAPE:
            [self postSyntheticKey:53 flags:0]; // Esc
            break;
        case SHENG_ACT_NONE:
        case SHENG_ACT_SCROLL_DOWN:
        case SHENG_ACT_SCROLL_UP:
        case SHENG_ACT_HOLD_SCROLL:
        case SHENG_ACT_COUNT:
        default:
            break;
    }
}

- (void)applyKeyEngineOutput:(const ShengPenKeyEngineOutput *)out
                     forSlot:(ShengPenKeySlot)slot
                       nowMs:(uint64_t)nowMs {
    if (!out) return;
    if (out->cancelTimer) {
        [self cancelKeyTimerForSlot:slot];
    }
    if (out->startTimer) {
        [self startKeyLongPressTimerForSlot:slot
                                 generation:out->timerGeneration
                                    delayMs:out->timerDelayMs];
    }

    switch (out->cmd) {
        case SHENG_KEY_CMD_FIRE_DISCRETE:
            [self executeDiscreteAction:out->action targetProfileId:out->targetProfileId];
            break;
        case SHENG_KEY_CMD_START_GLIDE_HOLD: {
            ShengPenScrollOutput cancelOut;
            sheng_pen_scroll_on_cancel_all(&_scrollEngine, &cancelOut);
            [self applyScrollOutput:&cancelOut];
            ShengPenButtonGlideOutput glideOut;
            sheng_pen_btn_glide_start_hold(&_btnGlide,
                                           (out->action == SHENG_ACT_SCROLL_DOWN) ? 1 : 0,
                                           _profile.scrollSpeed,
                                           nowMs,
                                           &glideOut);
            [self applyButtonGlideOutput:&glideOut];
            break;
        }
        case SHENG_KEY_CMD_STOP_GLIDE_HOLD: {
            // L-1: Direction-matched stop so releasing button 1 during simultaneous
            // 2-button scroll never stops button 2's active opposite-direction glide.
            ShengPenButtonGlideOutput glideOut;
            sheng_pen_btn_glide_stop_hold_for_dir(&_btnGlide,
                                                  (out->action == SHENG_ACT_SCROLL_DOWN) ? 1 : 0,
                                                  nowMs,
                                                  &glideOut);
            [self applyButtonGlideOutput:&glideOut];
            break;
        }
        case SHENG_KEY_CMD_FIRE_GLIDE_IMPULSE: {
            ShengPenScrollOutput cancelOut;
            sheng_pen_scroll_on_cancel_all(&_scrollEngine, &cancelOut);
            [self applyScrollOutput:&cancelOut];
            ShengPenButtonGlideOutput glideOut;
            sheng_pen_btn_glide_start_impulse(&_btnGlide,
                                              (out->action == SHENG_ACT_SCROLL_DOWN) ? 1 : 0,
                                              nowMs,
                                              &glideOut);
            [self applyButtonGlideOutput:&glideOut];
            break;
        }
        case SHENG_KEY_CMD_START_HOLD_SCROLL:
            // L-1: Cancel active button glide immediately when HOLD_SCROLL starts
            [self cancelButtonGlide];
            break;
        case SHENG_KEY_CMD_STOP_HOLD_SCROLL: {
            ShengPenScrollOutput relOut;
            sheng_pen_scroll_on_hold_key_released(&_scrollEngine, &_profile, nowMs, &relOut);
            [self applyScrollOutput:&relOut];
            break;
        }
        case SHENG_KEY_CMD_NONE:
        default:
            break;
    }
}

- (void)inspectAxElementAt:(CGPoint)pt
               outBundleId:(NSString *__autoreleasing *)outBundleId
                   outRole:(NSString *__autoreleasing *)outRole
               outEditable:(BOOL *)outEditable {
    NSString *bundleId = [NSWorkspace sharedWorkspace].frontmostApplication.bundleIdentifier;
    NSString *roleStr = nil;
    BOOL editable = NO;

    if (_axSystemWide) {
        AXUIElementRef elem = NULL;
        if (AXUIElementCopyElementAtPosition(_axSystemWide, (float)pt.x, (float)pt.y, &elem) == kAXErrorSuccess && elem) {
            pid_t pid = 0;
            if (AXUIElementGetPid(elem, &pid) == kAXErrorSuccess && pid > 0) {
                NSRunningApplication *targetApp = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
                if (targetApp.bundleIdentifier.length > 0) {
                    bundleId = targetApp.bundleIdentifier;
                }
            }

            CFTypeRef roleRef = NULL;
            if (AXUIElementCopyAttributeValue(elem, kAXRoleAttribute, &roleRef) == kAXErrorSuccess && roleRef) {
                if (CFGetTypeID(roleRef) == CFStringGetTypeID()) {
                    roleStr = [(__bridge NSString *)roleRef copy];
                }
                CFRelease(roleRef);
            }

            CFTypeRef subroleRef = NULL;
            if (AXUIElementCopyAttributeValue(elem, kAXSubroleAttribute, &subroleRef) == kAXErrorSuccess && subroleRef) {
                if (CFGetTypeID(subroleRef) == CFStringGetTypeID()) {
                    NSString *sub = (__bridge NSString *)subroleRef;
                    if ([sub isEqualToString:@"AXCloseButton"] ||
                        [sub isEqualToString:@"AXMinimizeButton"] ||
                        [sub isEqualToString:@"AXZoomButton"] ||
                        [sub isEqualToString:@"AXFullScreenButton"] ||
                        [sub isEqualToString:@"AXSearchField"]) {
                        roleStr = [sub copy];
                    }
                }
                CFRelease(subroleRef);
            }

            if (!roleStr || (!sheng_pen_ax_role_is_interactive_bypass(roleStr.UTF8String) &&
                             ([roleStr isEqualToString:@"AXWindow"] ||
                              [roleStr isEqualToString:@"AXGroup"] ||
                              [roleStr isEqualToString:@"AXStaticText"] ||
                              [roleStr isEqualToString:@"AXToolbar"] ||
                              [roleStr isEqualToString:@"AXUnknown"]))) {
                AXUIElementRef winElem = NULL;
                CFTypeRef winRef = NULL;
                if (roleStr && [roleStr isEqualToString:@"AXWindow"]) {
                    winElem = elem;
                } else if (AXUIElementCopyAttributeValue(elem, kAXWindowAttribute, &winRef) == kAXErrorSuccess && winRef) {
                    if (CFGetTypeID(winRef) == AXUIElementGetTypeID()) {
                        winElem = (AXUIElementRef)winRef;
                    }
                }
                if (winElem) {
                    CFTypeRef posRef = NULL;
                    if (AXUIElementCopyAttributeValue(winElem, kAXPositionAttribute, &posRef) == kAXErrorSuccess && posRef) {
                        if (CFGetTypeID(posRef) == AXValueGetTypeID()) {
                            CGPoint winPos = CGPointZero;
                            if (AXValueGetValue((AXValueRef)posRef, kAXValueTypeCGPoint, &winPos)) {
                                if (pt.y >= winPos.y && pt.y <= winPos.y + 52.0) {
                                    roleStr = @"AXTitleBar";
                                }
                            }
                        }
                        CFRelease(posRef);
                    }
                }
                if (winRef) {
                    CFRelease(winRef);
                }
            }

            if (roleStr && ([roleStr isEqualToString:@"AXTextField"] ||
                            [roleStr isEqualToString:@"AXSearchField"] ||
                            [roleStr isEqualToString:@"AXSecureTextField"] ||
                            [roleStr isEqualToString:@"AXComboBox"] ||
                            [roleStr isEqualToString:@"AXTextArea"])) {
                Boolean settable = false;
                if (AXUIElementIsAttributeSettable(elem, kAXValueAttribute, &settable) == kAXErrorSuccess && settable) {
                    editable = YES;
                }
            }

            CFRelease(elem);
        }
    }

    if (outBundleId) *outBundleId = bundleId;
    if (outRole) *outRole = roleStr;
    if (outEditable) *outEditable = editable;
}

- (BOOL)hasAnyInterceptedKeySlot {
    BOOL active = NO;
    os_unfair_lock_lock(&_correlatorLock);
    for (int s = (int)SHENG_PEN_KEY_LOWER; s < (int)SHENG_PEN_KEY_SLOTS; ++s) {
        if (_correlator.cgInterceptedActive[s]) {
            active = YES;
            break;
        }
    }
    os_unfair_lock_unlock(&_correlatorLock);
    return active;
}

- (void)refreshKernelR2BaselineNow {
    ShengPenDockSnapshot diagSnap;
    memset(&diagSnap, 0, sizeof(diagSnap));
    populateKernelDiag(&diagSnap);
    if (diagSnap.diag.present) {
        _lastKernelR2Count = diagSnap.diag.r2Count;
        _hasKernelR2Baseline = YES;
    }
}

- (void)syncKernelR2BaselineFromDiag:(const ShengPenKernelDiag *)diag nowMs:(uint64_t)nowMs {
    if (!diag || !diag->present || atomic_load(&_hidEverDelivered)) return;
    if ([self hasAnyInterceptedKeySlot]) return;
    if (_lastPenKeyDownMs > 0ull && nowMs >= _lastPenKeyDownMs &&
        (nowMs - _lastPenKeyDownMs) < 150ull) {
        return;
    }
    _lastKernelR2Count = diag->r2Count;
    _hasKernelR2Baseline = YES;
}

- (BOOL)matchFocusPenKeyEventForSlot:(ShengPenKeySlot)slot
                           isKeyDown:(BOOL)isKeyDown
                        isAutoRepeat:(BOOL)isAutoRepeat
                               nowMs:(uint64_t)nowMs {
    os_unfair_lock_lock(&_correlatorLock);
    int matched = sheng_pen_key_correlator_match_cg_event(
        &_correlator, slot, isKeyDown ? 1 : 0, isAutoRepeat ? 1 : 0, nowMs);
    os_unfair_lock_unlock(&_correlatorLock);
    if (matched) {
        if (slot == SHENG_PEN_KEY_FOCUS) {
            _cgFocusHeld = isKeyDown;
        }
        if (isKeyDown && !isAutoRepeat) {
            _lastPenKeyDownMs = nowMs;
        } else if (!isKeyDown && !atomic_load(&_hidEverDelivered)) {
            // B2-1: Absorb BLE Report 2 release r2Count increment immediately + 80ms later
            [self refreshKernelR2BaselineNow];
            __weak ShengPenEventEngine *weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(80 * NSEC_PER_MSEC)),
                           dispatch_get_main_queue(), ^{
                ShengPenEventEngine *strongSelf = weakSelf;
                if (!strongSelf || atomic_load(&strongSelf->_hidEverDelivered)) return;
                if (![strongSelf hasAnyInterceptedKeySlot]) {
                    [strongSelf refreshKernelR2BaselineNow];
                }
            });
        }
        return YES;
    }

    if (!atomic_load(&_hidEverDelivered) && isKeyDown && !isAutoRepeat) {
        ShengPenDockSnapshot diagSnap;
        memset(&diagSnap, 0, sizeof(diagSnap));
        populateKernelDiag(&diagSnap);
        if (diagSnap.diag.present) {
            uint32_t expectedUsage = sheng_pen_hid_usage_for_slot(slot);
            BOOL r2Advanced = (_hasKernelR2Baseline && diagSnap.diag.r2Count != _lastKernelR2Count);
            _lastKernelR2Count = diagSnap.diag.r2Count;
            _hasKernelR2Baseline = YES;
            if (r2Advanced && diagSnap.diag.lastKey == expectedUsage) {
                os_unfair_lock_lock(&_correlatorLock);
                sheng_pen_key_correlator_record_hid(&_correlator, slot, 1, nowMs);
                matched = sheng_pen_key_correlator_match_cg_event(
                    &_correlator, slot, 1, 0, nowMs);
                os_unfair_lock_unlock(&_correlatorLock);
                if (matched) {
                    if (slot == SHENG_PEN_KEY_FOCUS) {
                        _cgFocusHeld = YES;
                    }
                    _lastPenKeyDownMs = nowMs;
                    return YES;
                }
            }
        }
    }

    return NO;
}

- (CGEventRef)handleTapEvent:(CGEventRef)event type:(CGEventType)type {
    // Safety guard: reset gesture/key/glide state before re-enabling if macOS disabled our tap.
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        [self cancelAllKeyTimersAndResetEngine:YES];
        [self cancelButtonGlide];
        ShengPenScrollOutput cancelOut;
        sheng_pen_scroll_on_cancel_all(&_scrollEngine, &cancelOut);
        [self applyScrollOutput:&cancelOut];
        [self stopInertiaTimer];
        [self flushPendingSyntheticLeftUp];
        sheng_pen_scroll_engine_init(&_scrollEngine);
        sheng_pen_btn_glide_init(&_btnGlide);
        _consumedHoldRightDown = NO;
        _consumedHoldOtherDown = NO;
        _cgFocusHeld = NO;
        _penTipDown = NO;
        sheng_pen_air_mouse_anchor_reset(&_airMouseAnchor);
        if (!atomic_load(&_hidEverDelivered)) {
            [self refreshKernelR2BaselineNow];
        }
        if (_eventTap) {
            CGEventTapEnable(_eventTap, true);
        }
        return event;
    }

    // Zero infinite recursion: immediately pass through any self-synthesized event.
    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == SHENG_PEN_EVENT_MAGIC) {
        return event;
    }

    uint64_t nowMs = monotonicNowMs();

    // Proximity leave cancels active PENDING/SCROLLING touch states cleanly while
    // preserving natural inertia AND active side-button scroll glides (v2.2.0 parity).
    if (type == kCGEventTabletProximity) {
        int64_t enterProx = CGEventGetIntegerValueField(event, kCGTabletProximityEventEnterProximity);
        if (enterProx == 0) {
            _penTipDown = NO;
            ShengPenScrollOutput proxOut;
            sheng_pen_scroll_on_proximity_leave(&_scrollEngine, nowMs, &proxOut);
            [self applyScrollOutput:&proxOut];
        }
        return event;
    }

    // Physical scroll wheel cancels any running stylus inertia or button glide immediately.
    if (type == kCGEventScrollWheel) {
        [self cancelButtonGlide];
        ShengPenScrollOutput out;
        sheng_pen_scroll_cancel_inertia(&_scrollEngine, &out);
        [self applyScrollOutput:&out];
        return event;
    }

    // 1. Unified 3-button Short/Long Press Engine (Lower 0x4E, Upper 0x4B, Focus 0x6E)
    if (type == kCGEventKeyDown || type == kCGEventKeyUp) {
        if (type == kCGEventKeyDown && _scrollEngine.state == SHENG_SCROLL_STATE_INERTIA) {
            ShengPenScrollOutput cancelOut;
            sheng_pen_scroll_cancel_inertia(&_scrollEngine, &cancelOut);
            [self applyScrollOutput:&cancelOut];
        }

        int64_t vk = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        ShengPenKeySlot slot = sheng_pen_key_slot_from_vk(vk);
        if (slot == SHENG_PEN_KEY_NONE) {
            return event;
        }

        // H-2: If this slot's KeyDown was already intercepted (e.g. a 0ms instant
        // profile switch switched into a profile where this slot is NONE), we MUST
        // still match its paired auto-repeat/KeyUp so KeyUp runs the B2-1 r2 resync
        // and auto-repeats never leak to the foreground app.
        os_unfair_lock_lock(&_correlatorLock);
        BOOL slotAlreadyIntercepted = (sheng_pen_key_correlator_is_slot_intercepted(&_correlator, slot) != 0);
        os_unfair_lock_unlock(&_correlatorLock);

        BOOL bindingActive = (sheng_pen_key_binding_is_active(&_profile.keys[slot]) != 0);
        BOOL focusAirMouseTrack = (slot == SHENG_PEN_KEY_FOCUS && !_enableFocusAirMouse);
        if (!bindingActive && !slotAlreadyIntercepted && !focusAirMouseTrack) {
            return event;
        }

        BOOL isKeyDown = (type == kCGEventKeyDown);
        BOOL isRepeat = (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) != 0);
        if (![self matchFocusPenKeyEventForSlot:slot isKeyDown:isKeyDown isAutoRepeat:isRepeat nowMs:nowMs]) {
            // Originated from Xiaomi Magnetic Keyboard Cover or another keyboard -> passthrough!
            return event;
        }

        if (isKeyDown && !isRepeat && slot == SHENG_PEN_KEY_FOCUS &&
            !_enableFocusAirMouse && !_airMouseAnchor.anchorLatched) {
            CGPoint curPt = [self currentCursorPoint];
            sheng_pen_air_mouse_anchor_record_normal(&_airMouseAnchor, curPt.x, curPt.y);
        }

        ShengPenKeyEngineOutput kOut;
        if (isKeyDown) {
            sheng_pen_key_engine_on_down(&_keyEngine, &_profile, slot, isRepeat ? 1 : 0, nowMs, &kOut);
        } else {
            sheng_pen_key_engine_on_up(&_keyEngine, &_profile, slot, nowMs, &kOut);
        }
        [self applyKeyEngineOutput:&kOut forSlot:slot nowMs:nowMs];
        return NULL;
    }

    // Defensive Right/Other mouse handling ONLY while HOLD_SCROLL side button is active
    if (type == kCGEventRightMouseDown || type == kCGEventRightMouseDragged || type == kCGEventRightMouseUp ||
        type == kCGEventOtherMouseDown || type == kCGEventOtherMouseDragged || type == kCGEventOtherMouseUp) {
        BOOL isRight = (type == kCGEventRightMouseDown || type == kCGEventRightMouseDragged || type == kCGEventRightMouseUp);
        BOOL isDown  = (type == kCGEventRightMouseDown || type == kCGEventOtherMouseDown);
        BOOL isDrag  = (type == kCGEventRightMouseDragged || type == kCGEventOtherMouseDragged);
        BOOL holdScroll = [self isHoldScrollKeyHeld];

        if (isDown) {
            if (!holdScroll) {
                CGPoint pt = CGEventGetLocation(event);
                sheng_pen_air_mouse_anchor_record_normal(&_airMouseAnchor, pt.x, pt.y);
                return event;
            }
            if (isRight) _consumedHoldRightDown = YES;
            else _consumedHoldOtherDown = YES;
            return NULL;
        }
        if (isDrag) {
            if (!holdScroll) {
                CGPoint pt = CGEventGetLocation(event);
                sheng_pen_air_mouse_anchor_record_normal(&_airMouseAnchor, pt.x, pt.y);
                return event;
            }
            [self cancelButtonGlide];
            CGPoint pt = CGEventGetLocation(event);
            ShengPenScrollOutput out;
            sheng_pen_scroll_on_move(&_scrollEngine, &_profile, pt.x, pt.y, nowMs, 0, 1, &out);
            [self applyScrollOutput:&out];
            return NULL;
        }
        if (isRight && _consumedHoldRightDown) {
            _consumedHoldRightDown = NO;
            return NULL;
        }
        if (!isRight && _consumedHoldOtherDown) {
            _consumedHoldOtherDown = NO;
            return NULL;
        }
        CGPoint pt = CGEventGetLocation(event);
        sheng_pen_air_mouse_anchor_record_normal(&_airMouseAnchor, pt.x, pt.y);
        return event;
    }

    // 2. Focus Air-Mouse Default-OFF Visual Cursor Lock on non-tablet MouseMoved
    if (type == kCGEventMouseMoved) {
        CGPoint loc = CGEventGetLocation(event);
        if (_enableFocusAirMouse) {
            sheng_pen_air_mouse_anchor_record_normal(&_airMouseAnchor, loc.x, loc.y);
        } else {
            BOOL focusHeld = (_keyEngine.slots[SHENG_PEN_KEY_FOCUS].active != 0u ||
                              _cgFocusHeld ||
                              atomic_load_explicit(&_hidFocusPressed, memory_order_acquire));
            uint64_t lastAirNs = atomic_load_explicit(&_lastPenAirMouseNs, memory_order_acquire);
            BOOL isTabletPoint = NO;
            uint64_t nowNs = 0ull;
            int64_t dx = 0;
            int64_t dy = 0;
            if (focusHeld || lastAirNs != 0ull) {
                int64_t subtype = CGEventGetIntegerValueField(event, kCGMouseEventSubtype);
                isTabletPoint = (subtype == kCGEventMouseSubtypeTabletPoint ||
                                 subtype == kCGEventMouseSubtypeTabletProximity);
                nowNs = (lastAirNs != 0ull) ? monotonicNowNs() : 0ull;
                if (lastAirNs != 0ull && nowNs > lastAirNs &&
                    (nowNs - lastAirNs) > SHENG_PEN_AIR_MOUSE_SUPPRESS_NS) {
                    uint_least64_t expected = lastAirNs;
                    atomic_compare_exchange_strong(&_lastPenAirMouseNs, &expected, 0ull);
                    lastAirNs = 0ull;
                }
                dx = CGEventGetIntegerValueField(event, kCGMouseEventDeltaX);
                dy = CGEventGetIntegerValueField(event, kCGMouseEventDeltaY);
            }
            ShengPenAirMouseFilterOutput airOut;
            sheng_pen_air_mouse_filter_step(&_airMouseAnchor,
                                            0,
                                            isTabletPoint ? 1 : 0,
                                            _penTipDown ? 1 : 0,
                                            focusHeld ? 1 : 0,
                                            nowNs,
                                            lastAirNs,
                                            loc.x,
                                            loc.y,
                                            dx,
                                            dy,
                                            &airOut);
            if (airOut.suppress) {
                if (airOut.warp) {
                    (void)CGWarpMouseCursorPosition(CGPointMake((CGFloat)airOut.warpX, (CGFloat)airOut.warpY));
                    (void)CGAssociateMouseAndMouseCursorPosition(true);
                }
                return NULL;
            }
        }
    }

    // 3. Smooth stylus scroll engine (Hold-Button & Smart Touch-Drag)
    if (type == kCGEventLeftMouseDown) {
        [self cancelButtonGlide];
        [self flushPendingSyntheticLeftUp];
        int64_t subtype = CGEventGetIntegerValueField(event, kCGMouseEventSubtype);
        BOOL isStylus = (subtype == kCGEventMouseSubtypeTabletPoint ||
                         subtype == kCGEventMouseSubtypeTabletProximity);
        if (isStylus) _penTipDown = YES;

        BOOL holdScroll = [self isHoldScrollKeyHeld];
        CGEventFlags flags = CGEventGetFlags(event);
        BOOL modBypass = ((flags & (kCGEventFlagMaskShift |
                                    kCGEventFlagMaskCommand |
                                    kCGEventFlagMaskAlternate |
                                    kCGEventFlagMaskControl)) != 0);

        CGPoint pt = CGEventGetLocation(event);
        sheng_pen_air_mouse_anchor_record_normal(&_airMouseAnchor, pt.x, pt.y);
        NSString *bundleId = nil;
        NSString *axRole = nil;
        BOOL axEditable = NO;

        if (!holdScroll && _profile.scrollMode == SHENG_PEN_SCROLL_TOUCH_DRAG && isStylus && !modBypass) {
            [self inspectAxElementAt:pt outBundleId:&bundleId outRole:&axRole outEditable:&axEditable];
        }

        ShengPenDragDecision decision = sheng_pen_should_intercept_drag(
            &_profile,
            isStylus ? 1 : 0,
            holdScroll ? 1 : 0,
            modBypass ? 1 : 0,
            bundleId ? bundleId.UTF8String : NULL,
            axRole ? axRole.UTF8String : NULL,
            axEditable ? 1 : 0);

        ShengPenScrollOutput out;
        sheng_pen_scroll_on_down(&_scrollEngine, &_profile, pt.x, pt.y, nowMs, decision, &out);
        [self applyScrollOutput:&out];
        return out.consumeEvent ? NULL : event;
    }

    if (type == kCGEventLeftMouseDragged || type == kCGEventMouseMoved) {
        BOOL isDragged = (type == kCGEventLeftMouseDragged);
        if (isDragged) {
            CGPoint dragPt = CGEventGetLocation(event);
            sheng_pen_air_mouse_anchor_record_normal(&_airMouseAnchor, dragPt.x, dragPt.y);
        }
        BOOL holdScroll = [self isHoldScrollKeyHeld];
        if (!isDragged && holdScroll && _btnGlide.active) {
            // L-1: Cancel active button glide when HOLD_SCROLL starts hover scroll
            [self cancelButtonGlide];
        }
        if (!isDragged && !holdScroll &&
            _scrollEngine.state != SHENG_SCROLL_STATE_SCROLLING &&
            _scrollEngine.state != SHENG_SCROLL_STATE_PENDING) {
            return event;
        }
        if (isDragged && _scrollEngine.state == SHENG_SCROLL_STATE_IDLE) {
            return event;
        }
        // Guard B2-2 self-heal: do not let stray non-stylus MouseMoved abort an active
        // stylus drag scroll while the physical left button is still pressed.
        if (!isDragged && !holdScroll && !_scrollEngine.holdHoverMode &&
            (_scrollEngine.state == SHENG_SCROLL_STATE_PENDING ||
             _scrollEngine.state == SHENG_SCROLL_STATE_SCROLLING)) {
            int64_t subtype = CGEventGetIntegerValueField(event, kCGMouseEventSubtype);
            BOOL isStylusMove = (subtype == kCGEventMouseSubtypeTabletPoint ||
                                 subtype == kCGEventMouseSubtypeTabletProximity);
            BOOL leftBtnDown = CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft) ? YES : NO;
            if (sheng_pen_scroll_should_ignore_stray_move(&_scrollEngine,
                                                          0,
                                                          0,
                                                          isStylusMove ? 1 : 0,
                                                          leftBtnDown ? 1 : 0)) {
                return event;
            }
        }
        CGPoint pt = CGEventGetLocation(event);
        ShengPenScrollOutput out;
        sheng_pen_scroll_on_move(&_scrollEngine, &_profile, pt.x, pt.y, nowMs,
                                 isDragged ? 1 : 0, holdScroll ? 1 : 0, &out);
        [self applyScrollOutput:&out];
        return out.consumeEvent ? NULL : event;
    }

    if (type == kCGEventLeftMouseUp) {
        _penTipDown = NO;
        CGPoint upPt = CGEventGetLocation(event);
        sheng_pen_air_mouse_anchor_record_normal(&_airMouseAnchor, upPt.x, upPt.y);
        if (_scrollEngine.state == SHENG_SCROLL_STATE_IDLE) {
            return event;
        }
        ShengPenScrollOutput out;
        sheng_pen_scroll_on_up(&_scrollEngine, &_profile, nowMs, &out);
        [self applyScrollOutput:&out];
        return out.consumeEvent ? NULL : event;
    }

    return event;
}

@end

// ============================================================================
// Non-Activating Frosted-Glass Mode Switch HUD Pill (Zero Focus Stealing)
// ============================================================================

@interface ShengPenHudController : NSObject
- (void)showMessage:(NSString *)message duration:(NSTimeInterval)seconds;
- (void)dismissImmediately;
@end

@implementation ShengPenHudController {
    NSPanel            *_panel;
    NSVisualEffectView *_effectView;
    NSTextField        *_label;
    dispatch_source_t   _hideTimer;
    uint64_t            _generation;
}

- (void)ensurePanelCreated {
    if (_panel) return;

    NSRect initRect = NSMakeRect(0, 0, 320, 44);
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:initRect
                                                styleMask:(NSWindowStyleMaskBorderless |
                                                           NSWindowStyleMaskNonactivatingPanel)
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    panel.ignoresMouseEvents = YES;
    panel.level = NSStatusWindowLevel;
    panel.hidesOnDeactivate = NO;
    panel.opaque = NO;
    panel.backgroundColor = [NSColor clearColor];
    panel.hasShadow = YES;
    panel.releasedWhenClosed = NO;
    panel.collectionBehavior = (NSWindowCollectionBehaviorCanJoinAllSpaces |
                                NSWindowCollectionBehaviorTransient |
                                NSWindowCollectionBehaviorIgnoresCycle);

    NSVisualEffectView *vev = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, 320, 44)];
    vev.material = NSVisualEffectMaterialHUDWindow;
    vev.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    vev.state = NSVisualEffectStateActive;
    vev.autoresizingMask = (NSViewWidthSizable | NSViewHeightSizable);

    NSTextField *lbl = [NSTextField labelWithString:@""];
    lbl.font = [NSFont systemFontOfSize:14.0 weight:NSFontWeightMedium];
    lbl.textColor = [NSColor labelColor];
    lbl.alignment = NSTextAlignmentCenter;
    lbl.lineBreakMode = NSLineBreakByTruncatingTail;
    [vev addSubview:lbl];

    panel.contentView = vev;
    _panel = panel;
    _effectView = vev;
    _label = lbl;
}

- (void)cancelHideTimer {
    if (_hideTimer) {
        dispatch_source_cancel(_hideTimer);
        _hideTimer = nil;
    }
}

- (void)dismissImmediately {
    _generation++;
    [self cancelHideTimer];
    if (_panel) {
        [_panel orderOut:nil];
    }
}

- (void)dealloc {
    [self cancelHideTimer];
}

- (NSScreen *)screenForCursor {
    NSPoint mouse = [NSEvent mouseLocation];
    for (NSScreen *scr in [NSScreen screens]) {
        if (NSPointInRect(mouse, scr.frame)) {
            return scr;
        }
    }
    return [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
}

- (void)showMessage:(NSString *)message duration:(NSTimeInterval)seconds {
    if (!message || message.length == 0) return;
    [self ensurePanelCreated];
    [self cancelHideTimer];

    uint64_t gen = ++_generation;
    NSTimeInterval holdSec = (seconds > 0.2) ? seconds : 1.2;

    NSDictionary *attrs = @{ NSFontAttributeName: _label.font };
    NSSize textSize = [message sizeWithAttributes:attrs];
    CGFloat w = fmax(240.0, ceil(textSize.width) + 48.0);
    CGFloat h = 44.0;

    NSScreen *screen = [self screenForCursor];
    NSRect vis = screen ? screen.visibleFrame : NSMakeRect(0, 0, 1280, 800);
    if (w > vis.size.width - 40.0 && vis.size.width > 280.0) {
        w = vis.size.width - 40.0;
    }
    CGFloat x = floor(NSMidX(vis) - w / 2.0);
    CGFloat y = floor(vis.origin.y + 110.0);

    _effectView.frame = NSMakeRect(0, 0, w, h);
    _effectView.maskImage = [NSImage imageWithSize:NSMakeSize(w, h)
                                           flipped:NO
                                    drawingHandler:^BOOL(NSRect dstRect) {
        [[NSColor blackColor] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:dstRect xRadius:(h / 2.0) yRadius:(h / 2.0)] fill];
        return YES;
    }];
    _label.stringValue = message;
    _label.frame = NSMakeRect(16.0, floor((h - 20.0) / 2.0), w - 32.0, 20.0);

    [_panel setFrame:NSMakeRect(x, y, w, h) display:YES];
    // L-2: Reset opacity via 0.0s NSAnimationContext so rapid profile switches never flicker
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.0;
        ctx.allowsImplicitAnimation = NO;
        [[_panel animator] setAlphaValue:1.0];
        _panel.alphaValue = 1.0;
    } completionHandler:nil];
    [_panel orderFrontRegardless];

    __weak ShengPenHudController *weakSelf = self;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(holdSec * (double)NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER,
                              (uint64_t)(20 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(timer, ^{
        ShengPenHudController *strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf cancelHideTimer];
        if (strongSelf->_generation != gen) return;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.22;
            [[strongSelf->_panel animator] setAlphaValue:0.0];
        } completionHandler:^{
            ShengPenHudController *inner = weakSelf;
            if (!inner || inner->_generation != gen) return;
            [inner->_panel orderOut:nil];
        }];
    });
    _hideTimer = timer;
    dispatch_resume(timer);
}

@end

// ============================================================================
// Native macOS 2-Pane Profile Preferences Window (720 x 530 pt)
// ============================================================================

@interface ShengFlippedView : NSView
@end

@implementation ShengFlippedView
- (BOOL)isFlipped { return YES; }
@end

@protocol ShengPenSettingsDelegate <NSObject>
- (void)settingsDidUpdateProfileStore:(const ShengPenProfileStore *)store
                      profileSwitched:(BOOL)profileSwitched;
- (void)settingsDidRequestActivateProfileId:(NSString *)profileId;
- (void)settingsDidRequestWriteKernelFeel:(const ShengPenKernelFeelConfig *)feel
                                 forLabel:(NSString *)label;
- (void)settingsDidToggleShowPercent:(BOOL)enabled;
- (void)settingsDidToggleFocusAirMouse:(BOOL)enabled;
- (void)settingsDidToggleAutoStart:(BOOL)enabled;
- (void)settingsDidRequestRecheckPermissions;
@end

static NSArray<NSString *> *actionDisplayTitles(void) {
    return @[
        @"无",
        @"切换情景模式（循环）",
        @"切换到指定情景模式",
        @"平滑向下滚动",
        @"平滑向上滚动",
        @"撤销（⌘Z）",
        @"重做（⇧⌘Z）",
        @"区域截屏（⇧⌘4）",
        @"全屏截屏（⇧⌘3）",
        @"下一页（PageDown）",
        @"上一页（PageUp）",
        @"鼠标右键",
        @"复制（⌘C）",
        @"粘贴（⌘V）",
        @"空格 / 播放暂停",
        @"Esc 退出",
        @"按住触发笔触滚动"
    ];
}

@interface ShengPenSettingsWindowController : NSObject <NSWindowDelegate, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate>
@property (nonatomic, weak) id<ShengPenSettingsDelegate> delegate;
@property (nonatomic, strong) NSWindow *window;

// Left Sidebar (Profiles CRUD)
@property (nonatomic, strong) NSTableView *profileTableView;
@property (nonatomic, strong) NSButton *addProfileBtn;
@property (nonatomic, strong) NSButton *deleteProfileBtn;
@property (nonatomic, strong) NSButton *resetBuiltinBtn;

// Right Detail Header
@property (nonatomic, strong) NSTextField *profileNameField;
@property (nonatomic, strong) NSTextField *builtinBadgeLabel;
@property (nonatomic, strong) NSButton *activateProfileBtn;
@property (nonatomic, strong) NSSegmentedControl *tabSegment;
@property (nonatomic, strong) NSTabView *detailTabView;

// Tab 1: 3x2 Button Actions
@property (nonatomic, strong) NSPopUpButton *lowerShortPopup;
@property (nonatomic, strong) NSPopUpButton *lowerLongPopup;
@property (nonatomic, strong) NSPopUpButton *lowerShortTargetPopup;
@property (nonatomic, strong) NSPopUpButton *lowerLongTargetPopup;

@property (nonatomic, strong) NSPopUpButton *upperShortPopup;
@property (nonatomic, strong) NSPopUpButton *upperLongPopup;
@property (nonatomic, strong) NSPopUpButton *upperShortTargetPopup;
@property (nonatomic, strong) NSPopUpButton *upperLongTargetPopup;

@property (nonatomic, strong) NSPopUpButton *focusShortPopup;
@property (nonatomic, strong) NSPopUpButton *focusLongPopup;
@property (nonatomic, strong) NSPopUpButton *focusShortTargetPopup;
@property (nonatomic, strong) NSPopUpButton *focusLongTargetPopup;

@property (nonatomic, strong) NSSlider *longPressSlider;
@property (nonatomic, strong) NSTextField *longPressValueLabel;

// Tab 2: Scroll & Touch
@property (nonatomic, strong) NSButton *modeOffRadio;
@property (nonatomic, strong) NSButton *modeHoldRadio;
@property (nonatomic, strong) NSButton *modeSmartRadio;
@property (nonatomic, strong) NSButton *naturalScrollCheck;
@property (nonatomic, strong) NSButton *momentumCheck;
@property (nonatomic, strong) NSSlider *scrollSpeedSlider;
@property (nonatomic, strong) NSTextField *scrollSpeedValueLabel;
@property (nonatomic, strong) NSSlider *thresholdSlider;
@property (nonatomic, strong) NSTextField *thresholdValueLabel;
@property (nonatomic, strong) NSTextField *bypassBundlesField;

// Tab 3: Kernel Feel
@property (nonatomic, strong) NSButton *kernelSyncCheck;
@property (nonatomic, strong) NSButton *hoverMoveCheck;
@property (nonatomic, strong) NSSlider *liftDropSlider;
@property (nonatomic, strong) NSTextField *liftDropValueLabel;
@property (nonatomic, strong) NSSlider *tapSlopSlider;
@property (nonatomic, strong) NSTextField *tapSlopValueLabel;
@property (nonatomic, strong) NSPopUpButton *pmaxPopup;
@property (nonatomic, strong) NSButton *readKernelBtn;
@property (nonatomic, strong) NSButton *writeKernelBtn;
@property (nonatomic, strong) NSTextField *kernelSysctlStatusLabel;

// Bottom Global Strip
@property (nonatomic, strong) NSButton *showPercentCheck;
@property (nonatomic, strong) NSButton *focusAirMouseCheck;
@property (nonatomic, strong) NSButton *autoStartCheck;
@property (nonatomic, strong) NSTextField *permStatusLabel;
@property (nonatomic, strong) NSButton *openAxBtn;
@property (nonatomic, strong) NSButton *openInputMonBtn;
@property (nonatomic, strong) NSButton *recheckPermBtn;

- (void)showWindowWithStore:(const ShengPenProfileStore *)store
              storeRevision:(uint64_t)storeRevision;
- (void)syncFromStore:(const ShengPenProfileStore *)store
        storeRevision:(uint64_t)storeRevision
          showPercent:(BOOL)showPercent
            autoStart:(BOOL)autoStart
        engineRunning:(BOOL)engineRunning
     hidInputObserved:(BOOL)hidObserved
      sysctlWriteBusy:(BOOL)sysctlBusy
         sysctlStatus:(NSString *)sysctlStatus;
@end

@implementation ShengPenSettingsWindowController {
    ShengPenProfileStore _store;
    NSString            *_selectedProfileId;
    uint64_t             _lastSyncedStoreRev;
    BOOL                 _hasSyncedStoreRev;
    BOOL                 _syncingUi;
    BOOL                 _sysctlBusy;
    BOOL                 _isDraggingTapSlop;
    BOOL                 _isDraggingLiftDrop;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        sheng_pen_store_init_default(&_store);
        _selectedProfileId = @SHENG_PEN_PROFILE_ID_TABLET;
        [self buildWindow];
    }
    return self;
}

- (NSPopUpButton *)makeActionPopupWithFrame:(NSRect)frame tag:(NSInteger)tag {
    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:frame pullsDown:NO];
    [popup addItemsWithTitles:actionDisplayTitles()];
    popup.controlSize = NSControlSizeSmall;
    popup.font = [NSFont systemFontOfSize:12.0];
    popup.tag = tag;
    popup.target = self;
    popup.action = @selector(buttonActionChanged:);
    return popup;
}

- (NSPopUpButton *)makeTargetPopupWithFrame:(NSRect)frame tag:(NSInteger)tag {
    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:frame pullsDown:NO];
    popup.controlSize = NSControlSizeSmall;
    popup.font = [NSFont systemFontOfSize:11.0];
    popup.tag = tag;
    popup.target = self;
    popup.action = @selector(targetProfileChanged:);
    popup.hidden = YES;
    return popup;
}

- (NSView *)buildTabKeysViewWithSize:(NSSize)sz {
    ShengFlippedView *v = [[ShengFlippedView alloc] initWithFrame:NSMakeRect(0, 0, sz.width, sz.height)];

    NSTextField *hdrKey = [NSTextField labelWithString:@"物理按键"];
    hdrKey.frame = NSMakeRect(6, 6, 108, 18);
    hdrKey.font = [NSFont boldSystemFontOfSize:12.0];
    hdrKey.textColor = [NSColor secondaryLabelColor];
    [v addSubview:hdrKey];

    NSTextField *hdrShort = [NSTextField labelWithString:@"短按动作"];
    hdrShort.frame = NSMakeRect(120, 6, 178, 18);
    hdrShort.font = [NSFont boldSystemFontOfSize:12.0];
    hdrShort.textColor = [NSColor secondaryLabelColor];
    [v addSubview:hdrShort];

    NSTextField *hdrLong = [NSTextField labelWithString:@"长按动作"];
    hdrLong.frame = NSMakeRect(306, 6, 180, 18);
    hdrLong.font = [NSFont boldSystemFontOfSize:12.0];
    hdrLong.textColor = [NSColor secondaryLabelColor];
    [v addSubview:hdrLong];

    // Row 1: Lower (0x4E)
    NSTextField *l1 = [NSTextField labelWithString:@"下侧键 (0x4E)"];
    l1.frame = NSMakeRect(6, 36, 110, 20);
    l1.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
    [v addSubview:l1];
    self.lowerShortPopup       = [self makeActionPopupWithFrame:NSMakeRect(118, 33, 180, 24) tag:10];
    self.lowerLongPopup        = [self makeActionPopupWithFrame:NSMakeRect(306, 33, 180, 24) tag:11];
    self.lowerShortTargetPopup = [self makeTargetPopupWithFrame:NSMakeRect(118, 59, 180, 22) tag:10];
    self.lowerLongTargetPopup  = [self makeTargetPopupWithFrame:NSMakeRect(306, 59, 180, 22) tag:11];
    [v addSubview:self.lowerShortPopup];
    [v addSubview:self.lowerLongPopup];
    [v addSubview:self.lowerShortTargetPopup];
    [v addSubview:self.lowerLongTargetPopup];

    // Row 2: Upper (0x4B)
    NSTextField *l2 = [NSTextField labelWithString:@"上侧键 (0x4B)"];
    l2.frame = NSMakeRect(6, 94, 110, 20);
    l2.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
    [v addSubview:l2];
    self.upperShortPopup       = [self makeActionPopupWithFrame:NSMakeRect(118, 91, 180, 24) tag:20];
    self.upperLongPopup        = [self makeActionPopupWithFrame:NSMakeRect(306, 91, 180, 24) tag:21];
    self.upperShortTargetPopup = [self makeTargetPopupWithFrame:NSMakeRect(118, 117, 180, 22) tag:20];
    self.upperLongTargetPopup  = [self makeTargetPopupWithFrame:NSMakeRect(306, 117, 180, 22) tag:21];
    [v addSubview:self.upperShortPopup];
    [v addSubview:self.upperLongPopup];
    [v addSubview:self.upperShortTargetPopup];
    [v addSubview:self.upperLongTargetPopup];

    // Row 3: Focus (0x6E)
    NSTextField *l3 = [NSTextField labelWithString:@"顶部焦点键 (0x6E)"];
    l3.frame = NSMakeRect(6, 152, 110, 20);
    l3.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
    [v addSubview:l3];
    self.focusShortPopup       = [self makeActionPopupWithFrame:NSMakeRect(118, 149, 180, 24) tag:30];
    self.focusLongPopup        = [self makeActionPopupWithFrame:NSMakeRect(306, 149, 180, 24) tag:31];
    self.focusShortTargetPopup = [self makeTargetPopupWithFrame:NSMakeRect(118, 175, 180, 22) tag:30];
    self.focusLongTargetPopup  = [self makeTargetPopupWithFrame:NSMakeRect(306, 175, 180, 22) tag:31];
    [v addSubview:self.focusShortPopup];
    [v addSubview:self.focusLongPopup];
    [v addSubview:self.focusShortTargetPopup];
    [v addSubview:self.focusLongTargetPopup];

    NSBox *sep = [[NSBox alloc] initWithFrame:NSMakeRect(6, 212, sz.width - 12, 1)];
    sep.boxType = NSBoxSeparator;
    [v addSubview:sep];

    NSTextField *lpLbl = [NSTextField labelWithString:@"长按判定时长："];
    lpLbl.frame = NSMakeRect(6, 226, 102, 20);
    [v addSubview:lpLbl];

    self.longPressSlider = [NSSlider sliderWithValue:(double)SHENG_PEN_LONG_PRESS_DEFAULT_MS
                                            minValue:(double)SHENG_PEN_LONG_PRESS_MIN_MS
                                            maxValue:(double)SHENG_PEN_LONG_PRESS_MAX_MS
                                              target:self
                                              action:@selector(longPressSliderChanged:)];
    self.longPressSlider.frame = NSMakeRect(112, 225, 306, 22);
    self.longPressSlider.continuous = YES;
    [v addSubview:self.longPressSlider];

    self.longPressValueLabel = [NSTextField labelWithString:@"420 ms"];
    self.longPressValueLabel.frame = NSMakeRect(422, 226, 64, 20);
    self.longPressValueLabel.alignment = NSTextAlignmentRight;
    self.longPressValueLabel.font = [NSFont monospacedDigitSystemFontOfSize:12.0 weight:NSFontWeightMedium];
    [v addSubview:self.longPressValueLabel];

    NSTextField *hint = [NSTextField wrappingLabelWithString:
        @"触发说明：连续滚动/按住滚动且「长按动作」为「无」时，按下 0 ms 立即响应；离散动作（如切换情景模式/截屏/撤销）按「长按判定时长」区分短按与长按，长按设为「无」时长按不触发任何动作。\n所有映射均通过 80 ms HID 硬件关联隔离，绝不劫持小米磁吸键盘的 PageUp / PageDown。"];
    hint.frame = NSMakeRect(6, 258, sz.width - 12, 68);
    hint.font = [NSFont systemFontOfSize:11.5];
    hint.textColor = [NSColor secondaryLabelColor];
    [v addSubview:hint];

    return v;
}

- (NSView *)buildTabScrollViewWithSize:(NSSize)sz {
    ShengFlippedView *v = [[ShengFlippedView alloc] initWithFrame:NSMakeRect(0, 0, sz.width, sz.height)];

    self.modeOffRadio = [NSButton radioButtonWithTitle:@"关闭滚动拦截（原生笔尖压感与拖拽透传）"
                                                target:self
                                                action:@selector(scrollModeRadioChanged:)];
    self.modeOffRadio.tag = (NSInteger)SHENG_PEN_SCROLL_OFF;
    self.modeOffRadio.frame = NSMakeRect(6, 8, sz.width - 12, 20);
    [v addSubview:self.modeOffRadio];

    self.modeHoldRadio = [NSButton radioButtonWithTitle:@"按住指定侧键全局丝滑滚动（零误触）"
                                                 target:self
                                                 action:@selector(scrollModeRadioChanged:)];
    self.modeHoldRadio.tag = (NSInteger)SHENG_PEN_SCROLL_HOLD_BUTTON;
    self.modeHoldRadio.frame = NSMakeRect(6, 32, sz.width - 12, 20);
    [v addSubview:self.modeHoldRadio];

    self.modeSmartRadio = [NSButton radioButtonWithTitle:@"智能触控笔拖拽滚动（类平板：自动放行控件与绘图软件）"
                                                  target:self
                                                  action:@selector(scrollModeRadioChanged:)];
    self.modeSmartRadio.tag = (NSInteger)SHENG_PEN_SCROLL_TOUCH_DRAG;
    self.modeSmartRadio.frame = NSMakeRect(6, 56, sz.width - 12, 20);
    [v addSubview:self.modeSmartRadio];

    self.naturalScrollCheck = [NSButton checkboxWithTitle:@"自然滚动方向（手指 / 平板）"
                                                   target:self
                                                   action:@selector(scrollOptionChanged:)];
    self.naturalScrollCheck.frame = NSMakeRect(6, 88, 224, 20);
    [v addSubview:self.naturalScrollCheck];

    self.momentumCheck = [NSButton checkboxWithTitle:@"抬笔惯性滑动（Momentum）"
                                              target:self
                                              action:@selector(scrollOptionChanged:)];
    self.momentumCheck.frame = NSMakeRect(244, 88, 220, 20);
    [v addSubview:self.momentumCheck];

    NSTextField *spdLbl = [NSTextField labelWithString:@"滚动速度："];
    spdLbl.frame = NSMakeRect(6, 120, 96, 20);
    [v addSubview:spdLbl];

    self.scrollSpeedSlider = [NSSlider sliderWithValue:SHENG_PEN_SENSITIVITY_DEFAULT
                                              minValue:SHENG_PEN_SENSITIVITY_MIN
                                              maxValue:SHENG_PEN_SENSITIVITY_MAX
                                                target:self
                                                action:@selector(scrollSliderChanged:)];
    self.scrollSpeedSlider.frame = NSMakeRect(106, 118, 312, 22);
    self.scrollSpeedSlider.continuous = YES;
    [v addSubview:self.scrollSpeedSlider];

    self.scrollSpeedValueLabel = [NSTextField labelWithString:@"1.2×"];
    self.scrollSpeedValueLabel.frame = NSMakeRect(422, 120, 64, 20);
    self.scrollSpeedValueLabel.alignment = NSTextAlignmentRight;
    self.scrollSpeedValueLabel.font = [NSFont monospacedDigitSystemFontOfSize:12.0 weight:NSFontWeightMedium];
    [v addSubview:self.scrollSpeedValueLabel];

    NSTextField *thLbl = [NSTextField labelWithString:@"轻点判定阈值："];
    thLbl.frame = NSMakeRect(6, 150, 96, 20);
    [v addSubview:thLbl];

    self.thresholdSlider = [NSSlider sliderWithValue:SHENG_PEN_DRAG_THRESHOLD_DEFAULT
                                            minValue:SHENG_PEN_DRAG_THRESHOLD_MIN
                                            maxValue:SHENG_PEN_DRAG_THRESHOLD_MAX
                                              target:self
                                              action:@selector(scrollSliderChanged:)];
    self.thresholdSlider.frame = NSMakeRect(106, 148, 312, 22);
    self.thresholdSlider.continuous = YES;
    [v addSubview:self.thresholdSlider];

    self.thresholdValueLabel = [NSTextField labelWithString:@"10 pt"];
    self.thresholdValueLabel.frame = NSMakeRect(422, 150, 64, 20);
    self.thresholdValueLabel.alignment = NSTextAlignmentRight;
    self.thresholdValueLabel.font = [NSFont monospacedDigitSystemFontOfSize:12.0 weight:NSFontWeightMedium];
    [v addSubview:self.thresholdValueLabel];

    NSTextField *bypassLbl = [NSTextField labelWithString:@"创作 / 绘图软件自动放行列表（Bundle ID，逗号分隔）："];
    bypassLbl.frame = NSMakeRect(6, 186, 360, 18);
    bypassLbl.font = [NSFont systemFontOfSize:12.0];
    bypassLbl.textColor = [NSColor secondaryLabelColor];
    [v addSubview:bypassLbl];

    NSButton *resetBypassBtn = [NSButton buttonWithTitle:@"恢复默认列表"
                                                  target:self
                                                  action:@selector(resetBypassList:)];
    resetBypassBtn.frame = NSMakeRect(388, 182, 98, 24);
    resetBypassBtn.bezelStyle = NSBezelStyleRounded;
    resetBypassBtn.controlSize = NSControlSizeSmall;
    [v addSubview:resetBypassBtn];

    self.bypassBundlesField = [[NSTextField alloc] initWithFrame:NSMakeRect(6, 210, sz.width - 12, 96)];
    self.bypassBundlesField.font = [NSFont monospacedSystemFontOfSize:11.0 weight:NSFontWeightRegular];
    self.bypassBundlesField.usesSingleLineMode = NO;
    self.bypassBundlesField.lineBreakMode = NSLineBreakByCharWrapping;
    self.bypassBundlesField.delegate = self;
    [v addSubview:self.bypassBundlesField];

    return v;
}

- (NSView *)buildTabKernelViewWithSize:(NSSize)sz {
    ShengFlippedView *v = [[ShengFlippedView alloc] initWithFrame:NSMakeRect(0, 0, sz.width, sz.height)];

    self.kernelSyncCheck = [NSButton checkboxWithTitle:@"切入此情景模式时自动同步内核手感参数（~15 ms 免密热切）"
                                                target:self
                                                action:@selector(kernelSyncCheckChanged:)];
    self.kernelSyncCheck.frame = NSMakeRect(6, 8, sz.width - 12, 22);
    self.kernelSyncCheck.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
    [v addSubview:self.kernelSyncCheck];

    NSBox *sep = [[NSBox alloc] initWithFrame:NSMakeRect(6, 36, sz.width - 12, 1)];
    sep.boxType = NSBoxSeparator;
    [v addSubview:sep];

    self.hoverMoveCheck = [NSButton checkboxWithTitle:@"未触屏悬停时移动指针（hover_move = 0 / 1，绘图模式推荐开启）"
                                               target:self
                                               action:@selector(kernelHoverMoveChanged:)];
    self.hoverMoveCheck.frame = NSMakeRect(6, 48, sz.width - 12, 20);
    [v addSubview:self.hoverMoveCheck];

    NSTextField *liftLbl = [NSTextField labelWithString:@"快抬笔电容阈值："];
    liftLbl.frame = NSMakeRect(6, 82, 110, 20);
    [v addSubview:liftLbl];

    self.liftDropSlider = [NSSlider sliderWithValue:(double)SHENG_PEN_SYSCTL_LIFT_DROP_DEFAULT
                                           minValue:(double)SHENG_PEN_SYSCTL_LIFT_DROP_MIN
                                           maxValue:(double)SHENG_PEN_SYSCTL_LIFT_DROP_MAX
                                             target:self
                                             action:@selector(kernelLiftDropChanged:)];
    self.liftDropSlider.frame = NSMakeRect(120, 80, 298, 22);
    self.liftDropSlider.continuous = YES;
    [v addSubview:self.liftDropSlider];

    self.liftDropValueLabel = [NSTextField labelWithString:@"55"];
    self.liftDropValueLabel.frame = NSMakeRect(422, 82, 64, 20);
    self.liftDropValueLabel.alignment = NSTextAlignmentRight;
    self.liftDropValueLabel.font = [NSFont monospacedDigitSystemFontOfSize:12.0 weight:NSFontWeightMedium];
    [v addSubview:self.liftDropValueLabel];

    NSTextField *slopLbl = [NSTextField labelWithString:@"单点防抖容差："];
    slopLbl.frame = NSMakeRect(6, 116, 110, 20);
    [v addSubview:slopLbl];

    self.tapSlopSlider = [NSSlider sliderWithValue:(double)SHENG_PEN_SYSCTL_TAP_SLOP_TABLET
                                          minValue:(double)SHENG_PEN_SYSCTL_TAP_SLOP_MIN
                                          maxValue:(double)SHENG_PEN_SYSCTL_TAP_SLOP_MAX
                                            target:self
                                            action:@selector(kernelTapSlopChanged:)];
    self.tapSlopSlider.frame = NSMakeRect(120, 114, 298, 22);
    self.tapSlopSlider.continuous = YES;
    [v addSubview:self.tapSlopSlider];

    self.tapSlopValueLabel = [NSTextField labelWithString:@"90"];
    self.tapSlopValueLabel.frame = NSMakeRect(422, 116, 64, 20);
    self.tapSlopValueLabel.alignment = NSTextAlignmentRight;
    self.tapSlopValueLabel.font = [NSFont monospacedDigitSystemFontOfSize:12.0 weight:NSFontWeightMedium];
    [v addSubview:self.tapSlopValueLabel];

    NSTextField *pmaxLbl = [NSTextField labelWithString:@"压感满程 (pmax)："];
    pmaxLbl.frame = NSMakeRect(6, 152, 114, 20);
    [v addSubview:pmaxLbl];

    self.pmaxPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(120, 148, 220, 26) pullsDown:NO];
    [self.pmaxPopup addItemsWithTitles:@[
        @"轻柔（3000）",
        @"标准（4095）",
        @"硬朗（6000）",
        @"高量程（8191）"
    ]];
    self.pmaxPopup.target = self;
    self.pmaxPopup.action = @selector(kernelPmaxChanged:);
    [v addSubview:self.pmaxPopup];

    self.readKernelBtn = [NSButton buttonWithTitle:@"读取当前内核"
                                            target:self
                                            action:@selector(readCurrentKernelAction:)];
    self.readKernelBtn.frame = NSMakeRect(6, 194, 120, 28);
    self.readKernelBtn.bezelStyle = NSBezelStyleRounded;
    [v addSubview:self.readKernelBtn];

    self.writeKernelBtn = [NSButton buttonWithTitle:@"立即写入当前内核"
                                             target:self
                                             action:@selector(writeCurrentKernelAction:)];
    self.writeKernelBtn.frame = NSMakeRect(136, 194, 136, 28);
    self.writeKernelBtn.bezelStyle = NSBezelStyleRounded;
    [v addSubview:self.writeKernelBtn];

    self.kernelSysctlStatusLabel = [NSTextField wrappingLabelWithString:
        @"仅白名单校验 4 个 kern.unixnu_pen_* 参数（lift_drop 0..90，tap_slop 0..200，pmax 1024..16383）。后台模式切换仅尝试免密 sudo -n，绝不打断工作流弹窗。"];
    self.kernelSysctlStatusLabel.frame = NSMakeRect(6, 234, sz.width - 12, 84);
    self.kernelSysctlStatusLabel.font = [NSFont systemFontOfSize:11.5];
    self.kernelSysctlStatusLabel.textColor = [NSColor secondaryLabelColor];
    [v addSubview:self.kernelSysctlStatusLabel];

    return v;
}

- (void)buildWindow {
    // M-1: 740x530 pt layout gives detailTabView 496 pt width so every control has >= 10 pt right margin
    const CGFloat winW = 740.0;
    const CGFloat winH = 530.0;
    NSRect frame = NSMakeRect(0, 0, winW, winH);
    self.window = [[NSWindow alloc] initWithContentRect:frame
                                              styleMask:(NSWindowStyleMaskTitled |
                                                         NSWindowStyleMaskClosable |
                                                         NSWindowStyleMaskMiniaturizable)
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = @"ShengPenDock 偏好设置 — 情景模式";
    self.window.releasedWhenClosed = NO;
    self.window.delegate = self;

    ShengFlippedView *root = [[ShengFlippedView alloc] initWithFrame:frame];
    self.window.contentView = root;

    // --- Left Sidebar (190 pt wide, y: 12..434) ---
    NSTextField *sideTitle = [NSTextField labelWithString:@"情景模式 (Profiles)"];
    sideTitle.frame = NSMakeRect(16, 12, 180, 18);
    sideTitle.font = [NSFont boldSystemFontOfSize:12.0];
    sideTitle.textColor = [NSColor secondaryLabelColor];
    [root addSubview:sideTitle];

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(16, 34, 188, 360)];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.borderType = NSBezelBorder;

    self.profileTableView = [[NSTableView alloc] initWithFrame:scroll.bounds];
    self.profileTableView.headerView = nil;
    self.profileTableView.rowHeight = 28.0;
    self.profileTableView.usesAlternatingRowBackgroundColors = NO;
    self.profileTableView.selectionHighlightStyle = NSTableViewSelectionHighlightStyleRegular;
    self.profileTableView.dataSource = self;
    self.profileTableView.delegate = self;
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"ProfileCol"];
    col.width = 180.0;
    col.resizingMask = NSTableColumnAutoresizingMask;
    [self.profileTableView addTableColumn:col];
    scroll.documentView = self.profileTableView;
    [root addSubview:scroll];

    self.addProfileBtn = [NSButton buttonWithTitle:@"+" target:self action:@selector(addProfileAction:)];
    self.addProfileBtn.frame = NSMakeRect(16, 400, 34, 26);
    self.addProfileBtn.bezelStyle = NSBezelStyleRounded;
    self.addProfileBtn.toolTip = @"基于当前选中情景新增自定义情景模式（最多 12 个）";
    [root addSubview:self.addProfileBtn];

    self.deleteProfileBtn = [NSButton buttonWithTitle:@"−" target:self action:@selector(deleteProfileAction:)];
    self.deleteProfileBtn.frame = NSMakeRect(54, 400, 34, 26);
    self.deleteProfileBtn.bezelStyle = NSBezelStyleRounded;
    self.deleteProfileBtn.toolTip = @"删除选中的自定义情景模式（内置模式不可删除）";
    [root addSubview:self.deleteProfileBtn];

    self.resetBuiltinBtn = [NSButton buttonWithTitle:@"恢复默认" target:self action:@selector(resetBuiltinAction:)];
    self.resetBuiltinBtn.frame = NSMakeRect(108, 400, 96, 26);
    self.resetBuiltinBtn.bezelStyle = NSBezelStyleRounded;
    self.resetBuiltinBtn.controlSize = NSControlSizeSmall;
    self.resetBuiltinBtn.toolTip = @"将选中的内置情景恢复为出厂默认配置";
    [root addSubview:self.resetBuiltinBtn];

    // Vertical Divider
    NSBox *vSep = [[NSBox alloc] initWithFrame:NSMakeRect(216, 12, 1, 418)];
    vSep.boxType = NSBoxSeparator;
    [root addSubview:vSep];

    // --- Right Detail Pane (x: 228..724, w = 496) ---
    const CGFloat rx = 228.0;
    const CGFloat rw = 496.0;

    self.profileNameField = [[NSTextField alloc] initWithFrame:NSMakeRect(rx, 14, 210, 26)];
    self.profileNameField.font = [NSFont boldSystemFontOfSize:14.0];
    self.profileNameField.delegate = self;
    [root addSubview:self.profileNameField];

    self.builtinBadgeLabel = [NSTextField labelWithString:@"内置情景"];
    self.builtinBadgeLabel.frame = NSMakeRect(rx + 218, 18, 66, 18);
    self.builtinBadgeLabel.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium];
    self.builtinBadgeLabel.textColor = [NSColor secondaryLabelColor];
    [root addSubview:self.builtinBadgeLabel];

    self.activateProfileBtn = [NSButton buttonWithTitle:@"立即启用此情景模式"
                                                 target:self
                                                 action:@selector(activateSelectedProfileAction:)];
    self.activateProfileBtn.frame = NSMakeRect(rx + rw - 160, 12, 160, 28);
    self.activateProfileBtn.bezelStyle = NSBezelStyleRounded;
    [root addSubview:self.activateProfileBtn];

    self.tabSegment = [[NSSegmentedControl alloc] initWithFrame:NSMakeRect(rx, 50, rw, 26)];
    self.tabSegment.segmentCount = 3;
    [self.tabSegment setLabel:@"按键动作 (3×2)" forSegment:0];
    [self.tabSegment setLabel:@"滚动与触控" forSegment:1];
    [self.tabSegment setLabel:@"内核手感调参" forSegment:2];
    [self.tabSegment setWidth:164.0 forSegment:0];
    [self.tabSegment setWidth:164.0 forSegment:1];
    [self.tabSegment setWidth:164.0 forSegment:2];
    self.tabSegment.trackingMode = NSSegmentSwitchTrackingSelectOne;
    self.tabSegment.selectedSegment = 0;
    self.tabSegment.target = self;
    self.tabSegment.action = @selector(tabSegmentChanged:);
    [root addSubview:self.tabSegment];

    const NSSize tabSz = NSMakeSize(rw, 340.0);
    self.detailTabView = [[NSTabView alloc] initWithFrame:NSMakeRect(rx, 86, tabSz.width, tabSz.height)];
    self.detailTabView.tabViewType = NSNoTabsNoBorder;

    NSTabViewItem *tabKeys = [[NSTabViewItem alloc] initWithIdentifier:@"keys"];
    tabKeys.view = [self buildTabKeysViewWithSize:tabSz];
    [self.detailTabView addTabViewItem:tabKeys];

    NSTabViewItem *tabScroll = [[NSTabViewItem alloc] initWithIdentifier:@"scroll"];
    tabScroll.view = [self buildTabScrollViewWithSize:tabSz];
    [self.detailTabView addTabViewItem:tabScroll];

    NSTabViewItem *tabKernel = [[NSTabViewItem alloc] initWithIdentifier:@"kernel"];
    tabKernel.view = [self buildTabKernelViewWithSize:tabSz];
    [self.detailTabView addTabViewItem:tabKernel];

    [self.detailTabView selectTabViewItemAtIndex:0];
    [root addSubview:self.detailTabView];

    // --- Bottom Global Strip (y: 438..522) ---
    NSBox *hSep = [[NSBox alloc] initWithFrame:NSMakeRect(16, 438, winW - 32, 1)];
    hSep.boxType = NSBoxSeparator;
    [root addSubview:hSep];

    self.showPercentCheck = [NSButton checkboxWithTitle:@"菜单栏显示电量数字 (22pt 零占地)"
                                                 target:self
                                                 action:@selector(globalToggleChanged:)];
    self.showPercentCheck.frame = NSMakeRect(16, 448, 240, 20);
    [root addSubview:self.showPercentCheck];

    self.focusAirMouseCheck = [NSButton checkboxWithTitle:@"启用焦点键隔空鼠标 (原生行为)"
                                                   target:self
                                                   action:@selector(globalToggleChanged:)];
    self.focusAirMouseCheck.frame = NSMakeRect(268, 448, 240, 20);
    [root addSubview:self.focusAirMouseCheck];

    self.autoStartCheck = [NSButton checkboxWithTitle:@"开机自动启动"
                                               target:self
                                               action:@selector(globalToggleChanged:)];
    self.autoStartCheck.frame = NSMakeRect(536, 448, 160, 20);
    [root addSubview:self.autoStartCheck];

    self.permStatusLabel = [NSTextField labelWithString:@"正在检测辅助功能与输入监控状态…"];
    self.permStatusLabel.frame = NSMakeRect(16, 484, 390, 20);
    self.permStatusLabel.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
    self.permStatusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [root addSubview:self.permStatusLabel];

    self.openAxBtn = [NSButton buttonWithTitle:@"辅助功能设置"
                                        target:self
                                        action:@selector(openAccessibilitySettings:)];
    self.openAxBtn.frame = NSMakeRect(414, 480, 108, 26);
    self.openAxBtn.bezelStyle = NSBezelStyleRounded;
    self.openAxBtn.controlSize = NSControlSizeSmall;
    [root addSubview:self.openAxBtn];

    self.openInputMonBtn = [NSButton buttonWithTitle:@"输入监控设置"
                                              target:self
                                              action:@selector(openInputMonitoringSettings:)];
    self.openInputMonBtn.frame = NSMakeRect(528, 480, 108, 26);
    self.openInputMonBtn.bezelStyle = NSBezelStyleRounded;
    self.openInputMonBtn.controlSize = NSControlSizeSmall;
    [root addSubview:self.openInputMonBtn];

    self.recheckPermBtn = [NSButton buttonWithTitle:@"重新检测"
                                             target:self
                                             action:@selector(recheckPermissionsAction:)];
    self.recheckPermBtn.frame = NSMakeRect(642, 480, 82, 26);
    self.recheckPermBtn.bezelStyle = NSBezelStyleRounded;
    self.recheckPermBtn.controlSize = NSControlSizeSmall;
    [root addSubview:self.recheckPermBtn];

    [self.window center];
}

- (int)selectedProfileIndex {
    int idx = sheng_pen_store_find_index(&_store, _selectedProfileId ? _selectedProfileId.UTF8String : "");
    if (idx < 0) {
        idx = sheng_pen_store_active_index(&_store);
        if (idx >= 0) {
            _selectedProfileId = utf8StringOrEmpty(_store.profiles[idx].id);
        }
    }
    return idx;
}

- (void)populateTargetPopup:(NSPopUpButton *)popup
               selectedId:(const char *)targetId
                  visible:(BOOL)visible {
    popup.hidden = !visible;
    [popup removeAllItems];
    if (!visible) return;

    NSString *wanted = (targetId && targetId[0]) ? [NSString stringWithUTF8String:targetId] : nil;
    NSInteger selectIdx = 0;
    for (uint32_t i = 0u; i < _store.count; ++i) {
        NSString *pid = utf8StringOrEmpty(_store.profiles[i].id);
        NSString *title = [NSString stringWithFormat:@"→ %@", utf8StringOrEmpty(_store.profiles[i].name)];
        [popup addItemWithTitle:title];
        NSMenuItem *item = [popup lastItem];
        item.representedObject = pid;
        if (wanted && [wanted isEqualToString:pid]) {
            selectIdx = (NSInteger)i;
        }
    }
    if (popup.numberOfItems > 0) {
        [popup selectItemAtIndex:selectIdx];
    }
}

- (void)refreshDetailPaneForSelectedProfile {
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    const ShengPenProfile *p = &_store.profiles[idx];
    BOOL isActive = (strcmp(_store.activeProfileId, p->id) == 0);
    BOOL isBuiltin = (p->builtin != 0u);

    _syncingUi = YES;

    // Sidebar buttons
    self.addProfileBtn.enabled    = (_store.count < SHENG_PEN_MAX_PROFILES);
    self.deleteProfileBtn.enabled = !isBuiltin;
    self.resetBuiltinBtn.enabled  = isBuiltin;

    // Header
    if (self.window.firstResponder != self.profileNameField.currentEditor) {
        self.profileNameField.stringValue = utf8StringOrEmpty(p->name);
    }
    self.profileNameField.editable = !isBuiltin;
    self.profileNameField.bezeled  = !isBuiltin;
    self.profileNameField.drawsBackground = !isBuiltin;
    self.builtinBadgeLabel.hidden  = !isBuiltin;

    self.activateProfileBtn.title   = isActive ? @"✓ 当前已启用" : @"立即启用此情景模式";
    self.activateProfileBtn.enabled = !isActive;

    // Tab 1: 3x2 Actions
    [self.lowerShortPopup selectItemAtIndex:(NSInteger)p->keys[SHENG_PEN_KEY_LOWER].shortAction];
    [self.lowerLongPopup  selectItemAtIndex:(NSInteger)p->keys[SHENG_PEN_KEY_LOWER].longAction];
    [self populateTargetPopup:self.lowerShortTargetPopup
                   selectedId:p->keys[SHENG_PEN_KEY_LOWER].shortTargetProfileId
                      visible:(p->keys[SHENG_PEN_KEY_LOWER].shortAction == SHENG_ACT_SWITCH_PROFILE_TARGET)];
    [self populateTargetPopup:self.lowerLongTargetPopup
                   selectedId:p->keys[SHENG_PEN_KEY_LOWER].longTargetProfileId
                      visible:(p->keys[SHENG_PEN_KEY_LOWER].longAction == SHENG_ACT_SWITCH_PROFILE_TARGET)];

    [self.upperShortPopup selectItemAtIndex:(NSInteger)p->keys[SHENG_PEN_KEY_UPPER].shortAction];
    [self.upperLongPopup  selectItemAtIndex:(NSInteger)p->keys[SHENG_PEN_KEY_UPPER].longAction];
    [self populateTargetPopup:self.upperShortTargetPopup
                   selectedId:p->keys[SHENG_PEN_KEY_UPPER].shortTargetProfileId
                      visible:(p->keys[SHENG_PEN_KEY_UPPER].shortAction == SHENG_ACT_SWITCH_PROFILE_TARGET)];
    [self populateTargetPopup:self.upperLongTargetPopup
                   selectedId:p->keys[SHENG_PEN_KEY_UPPER].longTargetProfileId
                      visible:(p->keys[SHENG_PEN_KEY_UPPER].longAction == SHENG_ACT_SWITCH_PROFILE_TARGET)];

    [self.focusShortPopup selectItemAtIndex:(NSInteger)p->keys[SHENG_PEN_KEY_FOCUS].shortAction];
    [self.focusLongPopup  selectItemAtIndex:(NSInteger)p->keys[SHENG_PEN_KEY_FOCUS].longAction];
    [self populateTargetPopup:self.focusShortTargetPopup
                   selectedId:p->keys[SHENG_PEN_KEY_FOCUS].shortTargetProfileId
                      visible:(p->keys[SHENG_PEN_KEY_FOCUS].shortAction == SHENG_ACT_SWITCH_PROFILE_TARGET)];
    [self populateTargetPopup:self.focusLongTargetPopup
                   selectedId:p->keys[SHENG_PEN_KEY_FOCUS].longTargetProfileId
                      visible:(p->keys[SHENG_PEN_KEY_FOCUS].longAction == SHENG_ACT_SWITCH_PROFILE_TARGET)];

    self.longPressSlider.doubleValue = (double)p->longPressMs;
    self.longPressValueLabel.stringValue = [NSString stringWithFormat:@"%u ms", p->longPressMs];

    // Tab 2: Scroll & Touch
    self.modeOffRadio.state   = (p->scrollMode == SHENG_PEN_SCROLL_OFF) ? NSControlStateValueOn : NSControlStateValueOff;
    self.modeHoldRadio.state  = (p->scrollMode == SHENG_PEN_SCROLL_HOLD_BUTTON) ? NSControlStateValueOn : NSControlStateValueOff;
    self.modeSmartRadio.state = (p->scrollMode == SHENG_PEN_SCROLL_TOUCH_DRAG) ? NSControlStateValueOn : NSControlStateValueOff;
    self.naturalScrollCheck.state = p->naturalScroll ? NSControlStateValueOn : NSControlStateValueOff;
    self.momentumCheck.state      = p->momentumEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.scrollSpeedSlider.doubleValue = p->scrollSpeed;
    self.scrollSpeedValueLabel.stringValue = [NSString stringWithFormat:@"%.1f×", p->scrollSpeed];
    self.thresholdSlider.doubleValue = p->dragThresholdPx;
    self.thresholdValueLabel.stringValue = [NSString stringWithFormat:@"%.0f pt", round(p->dragThresholdPx)];
    if (self.window.firstResponder != self.bypassBundlesField.currentEditor) {
        self.bypassBundlesField.stringValue = utf8StringOrEmpty(p->bypassBundles);
    }

    // Tab 3: Kernel Feel (respect M-1 busy lock!)
    self.kernelSyncCheck.state = p->kernelFeel.syncEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.hoverMoveCheck.state  = (p->kernelFeel.hoverMove != 0) ? NSControlStateValueOn : NSControlStateValueOff;
    if (!_isDraggingLiftDrop) {
        self.liftDropSlider.doubleValue = (double)p->kernelFeel.liftDrop;
        self.liftDropValueLabel.stringValue = (p->kernelFeel.liftDrop == 0)
            ? @"关闭" : [NSString stringWithFormat:@"%d", p->kernelFeel.liftDrop];
    }
    if (!_isDraggingTapSlop) {
        self.tapSlopSlider.doubleValue = (double)p->kernelFeel.tapSlop;
        self.tapSlopValueLabel.stringValue = [NSString stringWithFormat:@"%d", p->kernelFeel.tapSlop];
    }
    [self.pmaxPopup selectItemAtIndex:sheng_pen_sysctl_pmax_to_preset_index(p->kernelFeel.pmax)];

    BOOL canEditKernel = !_sysctlBusy;
    self.hoverMoveCheck.enabled = canEditKernel;
    self.liftDropSlider.enabled = canEditKernel;
    self.tapSlopSlider.enabled  = canEditKernel;
    self.pmaxPopup.enabled      = canEditKernel;
    self.writeKernelBtn.enabled = canEditKernel;

    _syncingUi = NO;
}

- (void)showWindowWithStore:(const ShengPenProfileStore *)store
              storeRevision:(uint64_t)storeRevision {
    // L-3: Reset slider drag flags cleanly when opening the preferences window
    _isDraggingTapSlop = NO;
    _isDraggingLiftDrop = NO;
    if (store) {
        _store = *store;
        sheng_pen_store_sanitize(&_store);
        _selectedProfileId = utf8StringOrEmpty(_store.activeProfileId);
        _lastSyncedStoreRev = storeRevision;
        _hasSyncedStoreRev = YES;
    }
    [self.profileTableView reloadData];
    int idx = [self selectedProfileIndex];
    if (idx >= 0) {
        [self.profileTableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)idx] byExtendingSelection:NO];
    }
    [self refreshDetailPaneForSelectedProfile];
    [NSApp activate];
    [self.window makeKeyAndOrderFront:nil];
    [self.window orderFrontRegardless];
}

- (void)syncFromStore:(const ShengPenProfileStore *)store
        storeRevision:(uint64_t)storeRevision
          showPercent:(BOOL)showPercent
            autoStart:(BOOL)autoStart
        engineRunning:(BOOL)engineRunning
     hidInputObserved:(BOOL)hidObserved
      sysctlWriteBusy:(BOOL)sysctlBusy
         sysctlStatus:(NSString *)sysctlStatus {
    BOOL isTrackingMenu = [[NSRunLoop currentRunLoop].currentMode isEqualToString:NSEventTrackingRunLoopMode];
    BOOL storeChanged = (!_hasSyncedStoreRev || _lastSyncedStoreRev != storeRevision);
    BOOL busyChanged = (_sysctlBusy != sysctlBusy);

    _sysctlBusy = sysctlBusy;
    if (sysctlStatus && sysctlStatus.length > 0) {
        self.kernelSysctlStatusLabel.stringValue = sysctlStatus;
    }

    // M-3: Never tear down open NSPopUpButton menus or reload the profile table on
    // periodic 2s telemetry polls when the profile store revision has not changed
    // or while NSEventTrackingRunLoopMode is active.
    if (store && storeChanged && !isTrackingMenu) {
        _store = *store;
        sheng_pen_store_sanitize(&_store);
        _lastSyncedStoreRev = storeRevision;
        _hasSyncedStoreRev = YES;

        _syncingUi = YES;
        [self.profileTableView reloadData];
        int idx = [self selectedProfileIndex];
        if (idx >= 0) {
            [self.profileTableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)idx] byExtendingSelection:NO];
        }
        _syncingUi = NO;
        [self refreshDetailPaneForSelectedProfile];
    } else if (busyChanged) {
        BOOL canEditKernel = !_sysctlBusy;
        self.hoverMoveCheck.enabled = canEditKernel;
        self.liftDropSlider.enabled = canEditKernel;
        self.tapSlopSlider.enabled  = canEditKernel;
        self.pmaxPopup.enabled      = canEditKernel;
        self.writeKernelBtn.enabled = canEditKernel;
    }

    self.showPercentCheck.state   = showPercent ? NSControlStateValueOn : NSControlStateValueOff;
    self.focusAirMouseCheck.state = (store ? store->enableFocusAirMouse : _store.enableFocusAirMouse)
        ? NSControlStateValueOn : NSControlStateValueOff;
    self.autoStartCheck.state     = autoStart ? NSControlStateValueOn : NSControlStateValueOff;

    BOOL axTrusted = AXIsProcessTrusted();
    BOOL listenGranted = CGPreflightListenEventAccess() ? YES : NO;
    if (axTrusted) {
        if (listenGranted) {
            if (engineRunning) {
                self.permStatusLabel.stringValue = hidObserved
                    ? @"✓ 辅助功能已授权 · ✓ 输入监控已授权（HID 隔离与隔空锁止运行中）"
                    : @"✓ 辅助功能已授权 · ✓ 输入监控已授权（事件引擎运行中）";
            } else {
                self.permStatusLabel.stringValue = @"✓ 辅助功能已授权 · ✓ 输入监控已授权（事件引擎零开销待机）";
            }
            self.permStatusLabel.textColor = [NSColor systemGreenColor];
        } else {
            if (engineRunning) {
                self.permStatusLabel.stringValue = @"✓ 辅助功能已授权 · ⚠ 输入监控未授权（焦点键锁止可用，授权更精准）";
            } else {
                self.permStatusLabel.stringValue = @"✓ 辅助功能已授权 · ⚠ 输入监控未授权（事件引擎零开销待机）";
            }
            self.permStatusLabel.textColor = [NSColor systemOrangeColor];
        }
    } else {
        self.permStatusLabel.stringValue = listenGranted
            ? @"⚠ 辅助功能未授权 · ✓ 输入监控已授权（需授权辅助功能以启用引擎）"
            : @"⚠ 辅助功能未授权 · ⚠ 输入监控未授权（请先授予辅助功能权限）";
        self.permStatusLabel.textColor = [NSColor systemOrangeColor];
    }
    self.permStatusLabel.toolTip =
        @"辅助功能：驱动情景按键映射、笔触滚动与按住焦点键时的指针视觉锁止。\n"
        @"输入监控：被动监听 0022:4D80 HID 报文（绝不独占设备），可精确捕获焦点键按下前后的隔空鼠标报点并零延迟隔离磁吸键盘。";
}

// --- NSTableViewDataSource & NSTableViewDelegate ---

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    (void)tableView;
    return (NSInteger)_store.count;
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    (void)tableColumn;
    if (row < 0 || (uint32_t)row >= _store.count) return nil;
    const ShengPenProfile *p = &_store.profiles[row];
    BOOL isActive = (strcmp(_store.activeProfileId, p->id) == 0);

    NSTableCellView *cell = [tableView makeViewWithIdentifier:@"ProfileCell" owner:self];
    if (!cell) {
        cell = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, 180, 26)];
        cell.identifier = @"ProfileCell";
        NSTextField *tf = [NSTextField labelWithString:@""];
        tf.frame = NSMakeRect(6, 4, 168, 18);
        tf.autoresizingMask = NSViewWidthSizable;
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        cell.textField = tf;
        [cell addSubview:tf];
    }

    NSString *prefix = isActive ? @"● " : @"   ";
    NSString *suffix = p->builtin ? @"（内置）" : @"";
    cell.textField.stringValue = [NSString stringWithFormat:@"%@%@%@", prefix, utf8StringOrEmpty(p->name), suffix];
    cell.textField.font = isActive
        ? [NSFont boldSystemFontOfSize:12.5]
        : [NSFont systemFontOfSize:12.5];
    cell.textField.textColor = isActive ? [NSColor controlAccentColor] : [NSColor labelColor];
    return cell;
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    (void)notification;
    if (_syncingUi) return;
    NSInteger row = self.profileTableView.selectedRow;
    if (row >= 0 && (uint32_t)row < _store.count) {
        _selectedProfileId = utf8StringOrEmpty(_store.profiles[row].id);
        [self refreshDetailPaneForSelectedProfile];
    }
}

// --- Commit & CRUD Actions ---

- (void)commitStoreToDelegateProfileSwitched:(BOOL)switched {
    sheng_pen_store_sanitize(&_store);
    [self.delegate settingsDidUpdateProfileStore:&_store profileSwitched:switched];
}

- (void)tabSegmentChanged:(NSSegmentedControl *)sender {
    NSInteger idx = sender.selectedSegment;
    if (idx >= 0 && idx < self.detailTabView.numberOfTabViewItems) {
        [self.detailTabView selectTabViewItemAtIndex:idx];
    }
}

- (void)addProfileAction:(id)sender {
    (void)sender;
    // L-2: Commit any active text field edit into the current profile before switching selection
    [self.window makeFirstResponder:nil];
    char newId[SHENG_PEN_PROFILE_ID_CAP];
    int newIdx = sheng_pen_store_add_custom(&_store,
                                            _selectedProfileId ? _selectedProfileId.UTF8String : NULL,
                                            NULL,
                                            newId,
                                            sizeof(newId));
    if (newIdx >= 0) {
        _selectedProfileId = [NSString stringWithUTF8String:newId];
        [self commitStoreToDelegateProfileSwitched:NO];
    }
}

- (void)deleteProfileAction:(id)sender {
    (void)sender;
    [self.window makeFirstResponder:nil];
    if (!_selectedProfileId) return;
    BOOL wasActive = (strcmp(_store.activeProfileId, _selectedProfileId.UTF8String) == 0);
    if (sheng_pen_store_delete(&_store, _selectedProfileId.UTF8String)) {
        _selectedProfileId = utf8StringOrEmpty(_store.activeProfileId);
        [self commitStoreToDelegateProfileSwitched:wasActive];
    }
}

- (void)resetBuiltinAction:(id)sender {
    (void)sender;
    [self.window makeFirstResponder:nil];
    if (!_selectedProfileId) return;
    BOOL isActive = (strcmp(_store.activeProfileId, _selectedProfileId.UTF8String) == 0);
    if (sheng_pen_store_reset_builtin(&_store, _selectedProfileId.UTF8String)) {
        [self commitStoreToDelegateProfileSwitched:isActive];
    }
}

- (void)activateSelectedProfileAction:(id)sender {
    (void)sender;
    [self.window makeFirstResponder:nil];
    if (!_selectedProfileId) return;
    [self.delegate settingsDidRequestActivateProfileId:_selectedProfileId];
}

- (void)ensureDefaultTargetForProfile:(ShengPenProfile *)p targetBuf:(char *)buf cap:(size_t)cap {
    if (buf[0] && sheng_pen_store_find_index(&_store, buf) >= 0) return;
    for (uint32_t i = 0u; i < _store.count; ++i) {
        if (strcmp(_store.profiles[i].id, p->id) != 0) {
            sheng_pen_copy_str(buf, cap, _store.profiles[i].id);
            return;
        }
    }
    sheng_pen_copy_str(buf, cap, SHENG_PEN_PROFILE_ID_TABLET);
}

- (void)buttonActionChanged:(NSPopUpButton *)sender {
    if (_syncingUi) return;
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    ShengPenProfile *p = &_store.profiles[idx];

    ShengPenAction act = sheng_pen_sanitize_action((int)sender.indexOfSelectedItem);
    NSInteger tag = sender.tag;
    ShengPenKeySlot slot = (tag / 10 == 1) ? SHENG_PEN_KEY_LOWER :
                           (tag / 10 == 2) ? SHENG_PEN_KEY_UPPER : SHENG_PEN_KEY_FOCUS;
    BOOL isLong = ((tag % 10) == 1);

    if (isLong) {
        p->keys[slot].longAction = act;
        if (act == SHENG_ACT_SWITCH_PROFILE_TARGET) {
            [self ensureDefaultTargetForProfile:p
                                      targetBuf:p->keys[slot].longTargetProfileId
                                            cap:sizeof(p->keys[slot].longTargetProfileId)];
        }
    } else {
        p->keys[slot].shortAction = act;
        if (act == SHENG_ACT_SWITCH_PROFILE_TARGET) {
            [self ensureDefaultTargetForProfile:p
                                      targetBuf:p->keys[slot].shortTargetProfileId
                                            cap:sizeof(p->keys[slot].shortTargetProfileId)];
        }
    }

    [self commitStoreToDelegateProfileSwitched:NO];
}

- (void)targetProfileChanged:(NSPopUpButton *)sender {
    if (_syncingUi) return;
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    ShengPenProfile *p = &_store.profiles[idx];

    NSString *targetId = sender.selectedItem.representedObject;
    if (![targetId isKindOfClass:[NSString class]]) return;

    NSInteger tag = sender.tag;
    ShengPenKeySlot slot = (tag / 10 == 1) ? SHENG_PEN_KEY_LOWER :
                           (tag / 10 == 2) ? SHENG_PEN_KEY_UPPER : SHENG_PEN_KEY_FOCUS;
    BOOL isLong = ((tag % 10) == 1);

    if (isLong) {
        sheng_pen_copy_str(p->keys[slot].longTargetProfileId,
                           sizeof(p->keys[slot].longTargetProfileId),
                           targetId.UTF8String);
    } else {
        sheng_pen_copy_str(p->keys[slot].shortTargetProfileId,
                           sizeof(p->keys[slot].shortTargetProfileId),
                           targetId.UTF8String);
    }
    [self commitStoreToDelegateProfileSwitched:NO];
}

- (void)longPressSliderChanged:(NSSlider *)sender {
    if (_syncingUi) return;
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    uint32_t ms = (uint32_t)(llround(sender.doubleValue / 10.0) * 10);
    ms = sheng_pen_clamp_u32(ms, SHENG_PEN_LONG_PRESS_MIN_MS, SHENG_PEN_LONG_PRESS_MAX_MS);
    _store.profiles[idx].longPressMs = ms;
    self.longPressValueLabel.stringValue = [NSString stringWithFormat:@"%u ms", ms];
    [self commitStoreToDelegateProfileSwitched:NO];
}

- (void)scrollModeRadioChanged:(NSButton *)sender {
    if (_syncingUi) return;
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    ShengPenProfile *p = &_store.profiles[idx];
    p->scrollMode = sheng_pen_sanitize_scroll_mode((int)sender.tag);
    if (p->scrollMode == SHENG_PEN_SCROLL_HOLD_BUTTON && !sheng_pen_profile_has_hold_scroll_button(p)) {
        p->keys[SHENG_PEN_KEY_LOWER].shortAction = SHENG_ACT_HOLD_SCROLL;
        p->keys[SHENG_PEN_KEY_LOWER].longAction  = SHENG_ACT_NONE;
    }
    [self commitStoreToDelegateProfileSwitched:NO];
}

- (void)scrollOptionChanged:(id)sender {
    (void)sender;
    if (_syncingUi) return;
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    _store.profiles[idx].naturalScroll   = (self.naturalScrollCheck.state == NSControlStateValueOn) ? 1u : 0u;
    _store.profiles[idx].momentumEnabled = (self.momentumCheck.state == NSControlStateValueOn) ? 1u : 0u;
    [self commitStoreToDelegateProfileSwitched:NO];
}

- (void)scrollSliderChanged:(id)sender {
    (void)sender;
    if (_syncingUi) return;
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    _store.profiles[idx].scrollSpeed     = round(self.scrollSpeedSlider.doubleValue * 10.0) / 10.0;
    _store.profiles[idx].dragThresholdPx = round(self.thresholdSlider.doubleValue);
    self.scrollSpeedValueLabel.stringValue = [NSString stringWithFormat:@"%.1f×", _store.profiles[idx].scrollSpeed];
    self.thresholdValueLabel.stringValue   = [NSString stringWithFormat:@"%.0f pt", _store.profiles[idx].dragThresholdPx];
    [self commitStoreToDelegateProfileSwitched:NO];
}

- (void)resetBypassList:(id)sender {
    (void)sender;
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    sheng_pen_copy_str(_store.profiles[idx].bypassBundles,
                       sizeof(_store.profiles[idx].bypassBundles),
                       SHENG_PEN_DEFAULT_BYPASS_BUNDLES);
    self.bypassBundlesField.stringValue = @SHENG_PEN_DEFAULT_BYPASS_BUNDLES;
    [self commitStoreToDelegateProfileSwitched:NO];
}

- (void)applyKernelFeelIfActiveProfile:(int)idx label:(NSString *)label {
    if (idx < 0 || _sysctlBusy) return;
    const ShengPenProfile *p = &_store.profiles[idx];
    if (strcmp(_store.activeProfileId, p->id) == 0 && p->kernelFeel.syncEnabled) {
        [self.delegate settingsDidRequestWriteKernelFeel:&p->kernelFeel forLabel:label];
    }
}

- (void)kernelSyncCheckChanged:(NSButton *)sender {
    if (_syncingUi) return;
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    _store.profiles[idx].kernelFeel.syncEnabled = (sender.state == NSControlStateValueOn) ? 1u : 0u;
    [self commitStoreToDelegateProfileSwitched:NO];
}

- (void)kernelHoverMoveChanged:(NSButton *)sender {
    if (_syncingUi || _sysctlBusy) return;
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    _store.profiles[idx].kernelFeel.hoverMove = (sender.state == NSControlStateValueOn) ? 1 : 0;
    [self commitStoreToDelegateProfileSwitched:NO];
    [self applyKernelFeelIfActiveProfile:idx label:@"hover_move"];
}

- (void)kernelLiftDropChanged:(NSSlider *)sender {
    if (_syncingUi || _sysctlBusy) return;
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    int32_t val = sheng_pen_clamp_i32((int32_t)llround(sender.doubleValue),
                                      SHENG_PEN_SYSCTL_LIFT_DROP_MIN,
                                      SHENG_PEN_SYSCTL_LIFT_DROP_MAX);
    self.liftDropValueLabel.stringValue = (val == 0) ? @"关闭" : [NSString stringWithFormat:@"%d", val];
    NSEvent *ev = [NSApp currentEvent];
    if (ev && (ev.type == NSEventTypeLeftMouseDragged || ev.type == NSEventTypeLeftMouseDown)) {
        _isDraggingLiftDrop = YES;
        return;
    }
    _isDraggingLiftDrop = NO;
    _store.profiles[idx].kernelFeel.liftDrop = val;
    [self commitStoreToDelegateProfileSwitched:NO];
    [self applyKernelFeelIfActiveProfile:idx label:@"lift_drop"];
}

- (void)kernelTapSlopChanged:(NSSlider *)sender {
    if (_syncingUi || _sysctlBusy) return;
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    int32_t val = sheng_pen_clamp_i32((int32_t)llround(sender.doubleValue),
                                      SHENG_PEN_SYSCTL_TAP_SLOP_MIN,
                                      SHENG_PEN_SYSCTL_TAP_SLOP_MAX);
    self.tapSlopValueLabel.stringValue = [NSString stringWithFormat:@"%d", val];
    NSEvent *ev = [NSApp currentEvent];
    if (ev && (ev.type == NSEventTypeLeftMouseDragged || ev.type == NSEventTypeLeftMouseDown)) {
        _isDraggingTapSlop = YES;
        return;
    }
    _isDraggingTapSlop = NO;
    _store.profiles[idx].kernelFeel.tapSlop = val;
    [self commitStoreToDelegateProfileSwitched:NO];
    [self applyKernelFeelIfActiveProfile:idx label:@"tap_slop"];
}

- (void)kernelPmaxChanged:(NSPopUpButton *)sender {
    if (_syncingUi || _sysctlBusy) return;
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    _store.profiles[idx].kernelFeel.pmax = sheng_pen_sysctl_preset_index_to_pmax((int)sender.indexOfSelectedItem);
    [self commitStoreToDelegateProfileSwitched:NO];
    [self applyKernelFeelIfActiveProfile:idx label:@"pmax"];
}

- (void)readCurrentKernelAction:(id)sender {
    (void)sender;
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    ShengPenKernelFeelConfig cur;
    uint8_t mask = readCurrentKernelFeel(&cur);
    if (mask == 0u) {
        self.kernelSysctlStatusLabel.stringValue = @"当前内核未暴露 kern.unixnu_pen_* 接口。";
        return;
    }
    ShengPenKernelFeelConfig *dst = &_store.profiles[idx].kernelFeel;
    if (mask & SHENG_PEN_SYSCTL_MASK_HOVER_MOVE) dst->hoverMove = cur.hoverMove;
    if (mask & SHENG_PEN_SYSCTL_MASK_LIFT_DROP)  dst->liftDrop  = cur.liftDrop;
    if (mask & SHENG_PEN_SYSCTL_MASK_TAP_SLOP)   dst->tapSlop   = cur.tapSlop;
    if (mask & SHENG_PEN_SYSCTL_MASK_PMAX)       dst->pmax      = cur.pmax;
    sheng_pen_kernel_feel_sanitize(dst);
    NSString *readMsg = [NSString stringWithFormat:
        @"✓ 已读取内核：hover=%d, lift_drop=%d, tap_slop=%d, pmax=%d",
        dst->hoverMove, dst->liftDrop, dst->tapSlop, dst->pmax];
    [self commitStoreToDelegateProfileSwitched:NO];
    self.kernelSysctlStatusLabel.stringValue = readMsg;
}

- (void)writeCurrentKernelAction:(id)sender {
    (void)sender;
    if (_sysctlBusy) return;
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    [self.delegate settingsDidRequestWriteKernelFeel:&_store.profiles[idx].kernelFeel
                                            forLabel:utf8StringOrEmpty(_store.profiles[idx].name)];
}

- (void)globalToggleChanged:(NSButton *)sender {
    BOOL on = (sender.state == NSControlStateValueOn);
    if (sender == self.showPercentCheck) {
        [self.delegate settingsDidToggleShowPercent:on];
    } else if (sender == self.focusAirMouseCheck) {
        _store.enableFocusAirMouse = on ? 1u : 0u;
        [self.delegate settingsDidToggleFocusAirMouse:on];
    } else if (sender == self.autoStartCheck) {
        [self.delegate settingsDidToggleAutoStart:on];
    }
}

- (void)openAccessibilitySettings:(id)sender {
    (void)sender;
    NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
    (void)AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"];
    if (url) [[NSWorkspace sharedWorkspace] openURL:url];
}

- (void)openInputMonitoringSettings:(id)sender {
    (void)sender;
    (void)CGRequestListenEventAccess();
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"];
    if (url) [[NSWorkspace sharedWorkspace] openURL:url];
}

- (void)recheckPermissionsAction:(id)sender {
    (void)sender;
    [self.delegate settingsDidRequestRecheckPermissions];
}

- (void)controlTextDidEndEditing:(NSNotification *)obj {
    int idx = [self selectedProfileIndex];
    if (idx < 0) return;
    if (obj.object == self.profileNameField) {
        if (!_store.profiles[idx].builtin) {
            sheng_pen_store_rename(&_store, _store.profiles[idx].id, self.profileNameField.stringValue.UTF8String);
            [self commitStoreToDelegateProfileSwitched:NO];
        }
    } else if (obj.object == self.bypassBundlesField) {
        sheng_pen_copy_str(_store.profiles[idx].bypassBundles,
                           sizeof(_store.profiles[idx].bypassBundles),
                           self.bypassBundlesField.stringValue.UTF8String);
        [self commitStoreToDelegateProfileSwitched:NO];
    }
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    // L-3: Reset slider dragging state cleanly on window close
    _isDraggingTapSlop = NO;
    _isDraggingLiftDrop = NO;
    int idx = [self selectedProfileIndex];
    if (idx >= 0) {
        if (!_store.profiles[idx].builtin) {
            sheng_pen_store_rename(&_store, _store.profiles[idx].id, self.profileNameField.stringValue.UTF8String);
        }
        sheng_pen_copy_str(_store.profiles[idx].bypassBundles,
                           sizeof(_store.profiles[idx].bypassBundles),
                           self.bypassBundlesField.stringValue.UTF8String);
        [self commitStoreToDelegateProfileSwitched:NO];
    }
}

@end

// ============================================================================
// Native macOS Menu Bar App Delegate
// ============================================================================

@interface ShengPenMenuBarController : NSObject <NSApplicationDelegate, NSMenuDelegate, ShengPenBlePairDelegate, ShengPenSettingsDelegate, ShengPenEventEngineDelegate>
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSMenu *menu;
@property (nonatomic, strong) NSMenuItem *statusLineItem;
@property (nonatomic, strong) NSMenuItem *batteryDetailItem;
@property (nonatomic, strong) NSMenuItem *profilesHeaderItem;
@property (nonatomic, strong) NSMenuItem *profilesEndSeparator;
@property (nonatomic, strong) NSMenuItem *showPercentItem;
@property (nonatomic, strong) NSMenuItem *focusAirMouseItem;
@property (nonatomic, strong) NSMenuItem *notifyToggleItem;
@property (nonatomic, strong) NSMenuItem *autoStartItem;
@property (nonatomic, strong) NSMenuItem *pairNowItem;
@property (nonatomic, strong) NSMenuItem *diagHallItem;
@property (nonatomic, strong) NSMenuItem *diagChargeItem;
@property (nonatomic, strong) NSMenuItem *diagBleItem;
@property (nonatomic, strong) NSMenuItem *diagKernelItem;
@property (nonatomic, strong) ShengPenBleManager *ble;
@property (nonatomic, strong) ShengPenEventEngine *eventEngine;
@property (nonatomic, strong) ShengPenHudController *hudController;
@property (nonatomic, strong) ShengPenSettingsWindowController *settingsController;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) uint32_t currentPollMs;
@property (nonatomic, assign) ShengPenDockStateMachine sm;
@property (nonatomic, assign) ShengPenProfileStore profileStore;
@property (nonatomic, assign) ShengPenDockSnapshot lastSnap;
@property (nonatomic, assign) ShengPenDockViewState lastView;
@property (nonatomic, assign) BOOL inRefresh;
@property (nonatomic, assign) BOOL refreshPending;
@property (nonatomic, strong) dispatch_source_t sigIntSrc;
@property (nonatomic, strong) dispatch_source_t sigTermSrc;
@end

@implementation ShengPenMenuBarController {
    dispatch_queue_t        _sysctlQueue;
    dispatch_queue_t        _pollQueue;
    ShengPenSysctlCoalescer _sysctlCoalescer;
    os_unfair_lock          _sysctlCoalescerLock;
    NSInteger               _sysctlWriteInFlight;
    NSString               *_lastSysctlStatus;
    uint64_t                _profileStoreRevision;
    uint64_t                _menuBuiltRevision;
    BOOL                    _menuIsOpen;
    BOOL                    _terminating;
    BOOL                    _hasIconCache;
    ShengPenUiStatus        _cachedIconStatus;
    int32_t                 _cachedIconBatt;
    BOOL                    _cachedIconShowPct;
    NSMutableArray<NSMenuItem *> *_dynamicProfileMenuItems;
}

- (void)installMinimalEditMainMenu {
    NSMenu *mainMenu = [[NSMenu alloc] initWithTitle:@""];
    NSMenuItem *appItem = [[NSMenuItem alloc] initWithTitle:@"ShengPenDock" action:nil keyEquivalent:@""];
    NSMenu *appSub = [[NSMenu alloc] initWithTitle:@"ShengPenDock"];
    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"退出 ShengPenDock"
                                                      action:@selector(quitApp:)
                                               keyEquivalent:@"q"];
    quitItem.target = self;
    [appSub addItem:quitItem];
    appItem.submenu = appSub;
    [mainMenu addItem:appItem];

    NSMenuItem *editItem = [[NSMenuItem alloc] initWithTitle:@"编辑" action:nil keyEquivalent:@""];
    NSMenu *editSub = [[NSMenu alloc] initWithTitle:@"编辑"];
    [editSub addItemWithTitle:@"撤销" action:@selector(undo:) keyEquivalent:@"z"];
    [editSub addItemWithTitle:@"重做" action:@selector(redo:) keyEquivalent:@"Z"];
    [editSub addItem:[NSMenuItem separatorItem]];
    [editSub addItemWithTitle:@"剪切" action:@selector(cut:) keyEquivalent:@"x"];
    [editSub addItemWithTitle:@"拷贝" action:@selector(copy:) keyEquivalent:@"c"];
    [editSub addItemWithTitle:@"粘贴" action:@selector(paste:) keyEquivalent:@"v"];
    [editSub addItemWithTitle:@"全选" action:@selector(selectAll:) keyEquivalent:@"a"];
    editItem.submenu = editSub;
    [mainMenu addItem:editItem];

    [NSApp setMainMenu:mainMenu];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{
        kPrefShowBatteryPercent:  @YES,
        kPrefEnableNotifications: @YES,
        kPrefEnableFocusAirMouse: @NO
    }];

    _sysctlQueue = dispatch_queue_create("com.unixnu.sheng-pen-dock.sysctl",
                                         dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                                                 QOS_CLASS_USER_INITIATED, 0));
    _pollQueue = dispatch_queue_create("com.unixnu.sheng-pen-dock.poll",
                                       dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                                               QOS_CLASS_UTILITY, 0));
    _sysctlCoalescerLock = OS_UNFAIR_LOCK_INIT;
    sheng_pen_sysctl_coalescer_init(&_sysctlCoalescer);
    _profileStoreRevision = 1ull;
    _menuBuiltRevision = 0ull;
    _menuIsOpen = NO;
    _terminating = NO;
    _dynamicProfileMenuItems = [NSMutableArray array];

    loadProfileStoreFromDefaults(&_profileStore);
    sheng_pen_dock_sm_init(&_sm);

    ShengPenDockViewState initView;
    memset(&initView, 0, sizeof(initView));
    initView.status = SHENG_PEN_UI_DISCONNECTED;
    initView.bestBattery = -1;
    self.lastView = initView;

    self.ble = [[ShengPenBleManager alloc] initWithVerbose:NO];
    self.ble.delegate = self;

    const ShengPenProfile *active = sheng_pen_store_active_profile(&_profileStore);
    self.eventEngine = [[ShengPenEventEngine alloc] initWithProfile:active
                                                enableFocusAirMouse:(_profileStore.enableFocusAirMouse != 0u)];
    self.eventEngine.delegate = self;
    [self.eventEngine syncRunningState];

    self.hudController = [[ShengPenHudController alloc] init];

    [self installMinimalEditMainMenu];
    [self buildStatusBarAndMenu];
    requestNotificationPermissionIfBundled();

    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self
                                                           selector:@selector(handleSystemWake:)
                                                               name:NSWorkspaceDidWakeNotification
                                                             object:nil];

    __weak ShengPenMenuBarController *weakSelf = self;
    signal(SIGINT, SIG_IGN);
    signal(SIGTERM, SIG_IGN);
    self.sigIntSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(self.sigIntSrc, ^{ [weakSelf quitApp:nil]; });
    dispatch_resume(self.sigIntSrc);

    self.sigTermSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(self.sigTermSrc, ^{ [weakSelf quitApp:nil]; });
    dispatch_resume(self.sigTermSrc);

    [self refreshNow];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    _terminating = YES;
    [self.pollTimer invalidate];
    self.pollTimer = nil;
    [self.hudController dismissImmediately];
    [self.eventEngine stop];
    [self.ble stopScan];
    releaseSingleInstanceLock();
}

- (void)handleSystemWake:(NSNotification *)note {
    (void)note;
    __weak ShengPenMenuBarController *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        ShengPenMenuBarController *strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_terminating) return;
        [strongSelf.eventEngine syncRunningState];
        [strongSelf refreshNow];
    });
}

- (void)updateStatusBarIconForView:(const ShengPenDockViewState *)v {
    NSStatusBarButton *btn = self.statusItem.button;
    if (!btn || !v) return;

    BOOL showPct = [[NSUserDefaults standardUserDefaults] boolForKey:kPrefShowBatteryPercent];

    if (_hasIconCache &&
        _cachedIconStatus == v->status &&
        _cachedIconBatt == v->bestBattery &&
        _cachedIconShowPct == showPct) {
        return;
    }

    _hasIconCache      = YES;
    _cachedIconStatus  = v->status;
    _cachedIconBatt    = v->bestBattery;
    _cachedIconShowPct = showPct;

    btn.image = makeSchemeDStatusIcon(v->status, v->bestBattery, showPct);
}

- (void)syncSettingsWindowUi {
    if (!self.settingsController) return;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [self.settingsController syncFromStore:&_profileStore
                             storeRevision:_profileStoreRevision
                               showPercent:[ud boolForKey:kPrefShowBatteryPercent]
                                 autoStart:isLaunchAgentEnabled()
                             engineRunning:self.eventEngine.isRunning
                          hidInputObserved:self.eventEngine.hidInputObserved
                           sysctlWriteBusy:(_sysctlWriteInFlight > 0)
                              sysctlStatus:_lastSysctlStatus];
}

- (void)openPreferencesAction:(id)sender {
    (void)sender;
    if (!self.settingsController) {
        self.settingsController = [[ShengPenSettingsWindowController alloc] init];
        self.settingsController.delegate = self;
    }
    [self.eventEngine syncRunningState];
    [self syncSettingsWindowUi];
    [self.settingsController showWindowWithStore:&_profileStore
                                   storeRevision:_profileStoreRevision];
}

- (void)rebuildDynamicProfileMenuItemsIfNeeded {
    // M-3: Never tear down or mutate dynamic NSMenuItems while the menu is actively open
    // or when the profile store revision has not changed.
    if (_menuIsOpen || _menuBuiltRevision == _profileStoreRevision) return;

    for (NSMenuItem *oldItem in _dynamicProfileMenuItems) {
        if (oldItem.menu == self.menu) {
            [self.menu removeItem:oldItem];
        }
    }
    [_dynamicProfileMenuItems removeAllObjects];

    NSInteger insertIdx = [self.menu indexOfItem:self.profilesHeaderItem];
    if (insertIdx < 0) return;
    insertIdx++;

    for (uint32_t i = 0u; i < _profileStore.count; ++i) {
        const ShengPenProfile *p = &_profileStore.profiles[i];
        NSString *pid = utf8StringOrEmpty(p->id);
        NSString *title = utf8StringOrEmpty(p->name);
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title
                                                      action:@selector(selectProfileFromMenu:)
                                               keyEquivalent:@""];
        item.target = self;
        item.representedObject = pid;
        item.state = (strcmp(_profileStore.activeProfileId, p->id) == 0)
            ? NSControlStateValueOn : NSControlStateValueOff;
        [self.menu insertItem:item atIndex:insertIdx++];
        [_dynamicProfileMenuItems addObject:item];
    }
    _menuBuiltRevision = _profileStoreRevision;
}

- (void)buildStatusBarAndMenu {
    // Scheme D: Fixed-width 26 pt status bar item (22x18 pt @2x Retina vector image)
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:kStatusItemFixedLength];
    if (self.statusItem.button) {
        // Set static button layout properties once; never mutate them on periodic polls
        self.statusItem.button.title = @"";
        self.statusItem.button.imagePosition = NSImageOnly;
        self.statusItem.button.imageScaling = NSImageScaleNone;
        self.statusItem.button.toolTip = @"小米焦点触控笔（M80p）";
        [self updateStatusBarIconForView:&_lastView];
    }

    self.menu = [[NSMenu alloc] initWithTitle:@"ShengPenDock"];
    self.menu.delegate = self;
    self.menu.autoenablesItems = NO;

    // Header & status
    NSMenuItem *header = [[NSMenuItem alloc] initWithTitle:@"小米焦点触控笔（M80p）" action:nil keyEquivalent:@""];
    header.enabled = NO;
    header.attributedTitle = [[NSAttributedString alloc] initWithString:@"小米焦点触控笔（M80p）"
                                                             attributes:@{
        NSFontAttributeName: [NSFont boldSystemFontOfSize:13.0]
    }];
    [self.menu addItem:header];

    self.statusLineItem = [[NSMenuItem alloc] initWithTitle:@"小米焦点触控笔：读取中…" action:nil keyEquivalent:@""];
    self.statusLineItem.enabled = NO;
    [self.menu addItem:self.statusLineItem];

    self.batteryDetailItem = [[NSMenuItem alloc] initWithTitle:@"电量来源：读取中…" action:nil keyEquivalent:@""];
    self.batteryDetailItem.enabled = NO;
    [self.menu addItem:self.batteryDetailItem];

    [self.menu addItem:[NSMenuItem separatorItem]];

    // Active Profile Switcher Section
    self.profilesHeaderItem = [[NSMenuItem alloc] initWithTitle:@"情景模式" action:nil keyEquivalent:@""];
    self.profilesHeaderItem.enabled = NO;
    [self.menu addItem:self.profilesHeaderItem];

    self.profilesEndSeparator = [NSMenuItem separatorItem];
    [self.menu addItem:self.profilesEndSeparator];
    [self rebuildDynamicProfileMenuItemsIfNeeded];

    // Quick toggles
    self.showPercentItem = [[NSMenuItem alloc] initWithTitle:@"菜单栏显示电量数字"
                                                      action:@selector(toggleShowPercent:)
                                               keyEquivalent:@""];
    self.showPercentItem.target = self;
    [self.menu addItem:self.showPercentItem];

    self.focusAirMouseItem = [[NSMenuItem alloc] initWithTitle:@"焦点键隔空鼠标"
                                                        action:@selector(toggleFocusAirMouse:)
                                                 keyEquivalent:@""];
    self.focusAirMouseItem.target = self;
    [self.menu addItem:self.focusAirMouseItem];

    self.notifyToggleItem = [[NSMenuItem alloc] initWithTitle:@"磁吸与低电量提醒"
                                                       action:@selector(toggleNotifications:)
                                                keyEquivalent:@""];
    self.notifyToggleItem.target = self;
    [self.menu addItem:self.notifyToggleItem];

    self.autoStartItem = [[NSMenuItem alloc] initWithTitle:@"开机自动启动"
                                                    action:@selector(toggleAutoStart:)
                                             keyEquivalent:@""];
    self.autoStartItem.target = self;
    [self.menu addItem:self.autoStartItem];

    [self.menu addItem:[NSMenuItem separatorItem]];

    self.pairNowItem = [[NSMenuItem alloc] initWithTitle:@"立即配对 / 重新连接"
                                                  action:@selector(manualPairAction:)
                                           keyEquivalent:@""];
    self.pairNowItem.target = self;
    [self.menu addItem:self.pairNowItem];

    NSMenuItem *prefsItem = [[NSMenuItem alloc] initWithTitle:@"偏好设置…"
                                                       action:@selector(openPreferencesAction:)
                                                keyEquivalent:@","];
    prefsItem.target = self;
    [self.menu addItem:prefsItem];

    // Diagnostics submenu
    NSMenuItem *diagRoot = [[NSMenuItem alloc] initWithTitle:@"诊断信息" action:nil keyEquivalent:@""];
    NSMenu *diagSub = [[NSMenu alloc] initWithTitle:@"诊断信息"];
    diagSub.autoenablesItems = NO;

    self.diagHallItem   = [[NSMenuItem alloc] initWithTitle:@"磁吸霍尔：--" action:nil keyEquivalent:@""];
    self.diagChargeItem = [[NSMenuItem alloc] initWithTitle:@"无线充电：--" action:nil keyEquivalent:@""];
    self.diagBleItem    = [[NSMenuItem alloc] initWithTitle:@"蓝牙 HID：--" action:nil keyEquivalent:@""];
    self.diagKernelItem = [[NSMenuItem alloc] initWithTitle:@"内核驱动：--" action:nil keyEquivalent:@""];
    self.diagHallItem.enabled = NO;
    self.diagChargeItem.enabled = NO;
    self.diagBleItem.enabled = NO;
    self.diagKernelItem.enabled = NO;

    [diagSub addItem:self.diagHallItem];
    [diagSub addItem:self.diagChargeItem];
    [diagSub addItem:self.diagBleItem];
    [diagSub addItem:self.diagKernelItem];
    [diagSub addItem:[NSMenuItem separatorItem]];

    NSMenuItem *copyDiag = [[NSMenuItem alloc] initWithTitle:@"复制完整诊断报告"
                                                      action:@selector(copyDiagnosticsReport:)
                                               keyEquivalent:@""];
    copyDiag.target = self;
    [diagSub addItem:copyDiag];

    diagRoot.submenu = diagSub;
    [self.menu addItem:diagRoot];

    [self.menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"退出 ShengPenDock"
                                                      action:@selector(quitApp:)
                                               keyEquivalent:@"q"];
    quitItem.target = self;
    [self.menu addItem:quitItem];

    self.statusItem.menu = self.menu;
}

- (void)reschedulePollTimerIfNeeded:(uint32_t)intervalMs {
    if (intervalMs == self.currentPollMs && self.pollTimer != nil) return;
    [self.pollTimer invalidate];
    self.currentPollMs = intervalMs;
    NSTimeInterval sec = (double)intervalMs / 1000.0;
    __weak ShengPenMenuBarController *weakSelf = self;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:sec
                                                     repeats:YES
                                                       block:^(NSTimer *t) {
        (void)t;
        [weakSelf refreshNow];
    }];
    self.pollTimer.tolerance = 0.5;
    [[NSRunLoop mainRunLoop] addTimer:self.pollTimer forMode:NSRunLoopCommonModes];
}

- (void)applyCapturedSnapshot:(ShengPenDockSnapshot)snap {
    @autoreleasepool {
        snap.btPoweredOn = self.ble.isPoweredOn ? 1u : 0u;
        snap.pairingInProgress = self.ble.pairingActive ? 1u : 0u;
        if (snap.bleConnected && self.ble.pairingActive) {
            [self.ble notifyHidAttached];
            snap.pairingInProgress = 0u;
        }

        ShengPenDockViewState view;
        uint32_t notifyMask = SHENG_PEN_NOTIFY_NONE;
        int triggerAutoPair = 0;
        sheng_pen_dock_step(&_sm, &snap, &view, &notifyMask, &triggerAutoPair);

        if (triggerAutoPair) {
            NSString *msb = nil, *lsb = nil;
            formatDockMacPair(&snap, &msb, &lsb);
            if (msb) {
                [self.ble startPairingWithPrimaryMac:msb altMac:lsb timeoutSec:25.0];
                if (self.ble.pairingActive) {
                    snap.pairingInProgress = 1u;
                    view.canManualPair = 0u;
                }
            }
        }

        self.lastSnap = snap;
        self.lastView = view;

        if (self.eventEngine.needsTap || self.eventEngine.isRunning) {
            [self.eventEngine syncRunningState];
        }
        [self.eventEngine syncKernelR2BaselineFromDiag:&snap.diag nowMs:snap.nowMs];

        [self dispatchNotificationsForMask:notifyMask view:&view];
        [self updateUiFromSnapshot:&snap view:&view];
        if (self.settingsController && self.settingsController.window.isVisible) {
            [self syncSettingsWindowUi];
        }
        [self reschedulePollTimerIfNeeded:view.pollIntervalMs];
    }
    self.inRefresh = NO;
    if (self.refreshPending && !_terminating) {
        self.refreshPending = NO;
        __weak ShengPenMenuBarController *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf refreshNow];
        });
    }
}

- (void)refreshNow {
    if (_terminating) return;
    if (self.inRefresh) {
        self.refreshPending = YES;
        return;
    }
    self.inRefresh = YES;
    BOOL btOn = self.ble.isPoweredOn;
    BOOL pairing = self.ble.pairingActive;
    __weak ShengPenMenuBarController *weakSelf = self;
    dispatch_async(_pollQueue, ^{
        ShengPenDockSnapshot snap;
        @autoreleasepool {
            snap = captureSnapshot(btOn, pairing);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            ShengPenMenuBarController *strongSelf = weakSelf;
            if (!strongSelf || strongSelf->_terminating) return;
            [strongSelf applyCapturedSnapshot:snap];
        });
    });
}

- (void)dispatchNotificationsForMask:(uint32_t)mask view:(const ShengPenDockViewState *)view {
    if (mask == SHENG_PEN_NOTIFY_NONE) return;
    if (mask & SHENG_PEN_NOTIFY_CHARGING_STARTED) {
        NSString *body = (view->bestBattery >= 0)
            ? [NSString stringWithFormat:@"小米焦点触控笔已吸附充电，当前电量 %d%%。", view->bestBattery]
            : @"小米焦点触控笔已吸附至顶部磁吸槽并开始充电。";
        postLocalNotificationIfEnabled(@"sheng.pen.charging", @"触控笔开始充电", body);
    }
    if (mask & SHENG_PEN_NOTIFY_MISALIGNED) {
        postLocalNotificationIfEnabled(@"sheng.pen.misaligned",
                                       @"触控笔磁吸未对正",
                                       @"请将小米焦点触控笔平面居中贴合平板顶部磁吸槽。");
    }
    if (mask & SHENG_PEN_NOTIFY_LOW_BATTERY) {
        NSString *body = [NSString stringWithFormat:@"小米焦点触控笔电量仅剩 %d%%，请吸附至顶部磁吸槽充电。",
                          view->bestBattery];
        postLocalNotificationIfEnabled(@"sheng.pen.lowbatt", @"触控笔电量偏低", body);
    }
    if (mask & SHENG_PEN_NOTIFY_PAIRED_CONNECTED) {
        postLocalNotificationIfEnabled(@"sheng.pen.connected",
                                       @"触控笔已连接",
                                       @"小米焦点触控笔（M80p）蓝牙已连接，可直接使用压感与侧键。");
    }
}

- (void)updateUiFromSnapshot:(const ShengPenDockSnapshot *)s view:(const ShengPenDockViewState *)v {
    [self updateStatusBarIconForView:v];
    // M-3: Only rebuild dynamic profile menu items if revision changed and menu is closed
    [self rebuildDynamicProfileMenuItemsIfNeeded];

    NSString *statusText = nil;
    switch (v->status) {
        case SHENG_PEN_UI_MISALIGNED:
            statusText = @"⚠️ 磁吸未对正，请将笔平面居中贴合顶部磁吸槽";
            break;
        case SHENG_PEN_UI_CHARGING: {
            NSString *pct = (v->bestBattery >= 0) ? [NSString stringWithFormat:@"%d%%", v->bestBattery] : @"--";
            if (s->voutMv > 0u || s->ioutMa > 0u) {
                statusText = [NSString stringWithFormat:@"小米焦点触控笔：%@（磁吸充电中 · %.2fV / %umA）",
                              pct, (double)s->voutMv / 1000.0, s->ioutMa];
            } else {
                statusText = [NSString stringWithFormat:@"小米焦点触控笔：%@（磁吸充电中）", pct];
            }
            break;
        }
        case SHENG_PEN_UI_DOCKED_IDLE:
            statusText = (v->bestBattery >= 0)
                ? [NSString stringWithFormat:@"小米焦点触控笔：%d%%（磁吸在槽待机）", v->bestBattery]
                : @"小米焦点触控笔：磁吸在槽待机";
            break;
        case SHENG_PEN_UI_CONNECTED:
            statusText = (v->bestBattery >= 0)
                ? [NSString stringWithFormat:@"小米焦点触控笔：%d%%（离槽）", v->bestBattery]
                : @"小米焦点触控笔：已连接（离槽）";
            break;
        case SHENG_PEN_UI_PAIRING:
            statusText = @"正在配对连接小米焦点触控笔…";
            break;
        case SHENG_PEN_UI_DISCONNECTED:
        default:
            statusText = @"小米焦点触控笔：未连接（吸附顶部磁吸槽可充电与配对）";
            break;
    }
    self.statusLineItem.title = statusText;

    NSString *srcName = @"暂不可用";
    if (v->batterySource == SHENG_PEN_BATT_SRC_DOCK) srcName = @"磁吸底座";
    else if (v->batterySource == SHENG_PEN_BATT_SRC_BLE) srcName = @"蓝牙 HID";
    else if (v->batterySource == SHENG_PEN_BATT_SRC_CACHED) srcName = @"最近缓存";

    if (v->bestBattery >= 0 && v->status == SHENG_PEN_UI_CHARGING && v->powerMw > 0u) {
        self.batteryDetailItem.title = [NSString stringWithFormat:@"电量来源：%@ %d%% · 充电功率 %u mW",
                                        srcName, v->bestBattery, v->powerMw];
    } else if (v->bestBattery >= 0) {
        self.batteryDetailItem.title = [NSString stringWithFormat:@"电量来源：%@ %d%%",
                                        srcName, v->bestBattery];
    } else {
        self.batteryDetailItem.title = @"电量来源：暂不可用";
    }

    if (s->pairingInProgress) {
        self.pairNowItem.title = @"正在连接…";
        self.pairNowItem.enabled = NO;
    } else if (!s->btPoweredOn) {
        self.pairNowItem.title = @"立即配对 / 重新连接（请先开启蓝牙）";
        self.pairNowItem.enabled = NO;
    } else {
        self.pairNowItem.title = @"立即配对 / 重新连接";
        self.pairNowItem.enabled = YES;
    }

    BOOL showPct = [[NSUserDefaults standardUserDefaults] boolForKey:kPrefShowBatteryPercent];
    self.showPercentItem.state   = showPct ? NSControlStateValueOn : NSControlStateValueOff;
    self.focusAirMouseItem.state = _profileStore.enableFocusAirMouse ? NSControlStateValueOn : NSControlStateValueOff;
    self.autoStartItem.state     = isLaunchAgentEnabled() ? NSControlStateValueOn : NSControlStateValueOff;
    self.notifyToggleItem.state  = [[NSUserDefaults standardUserDefaults] boolForKey:kPrefEnableNotifications]
        ? NSControlStateValueOn : NSControlStateValueOff;

    if (s->dockFound) {
        self.diagHallItem.title = [NSString stringWithFormat:@"磁吸霍尔：Hall3=%u / Hall4=%u / PlaceErr=%u (seq=%u)",
                                   s->hall3, s->hall4, s->placeErr, s->sequence];
        NSString *socStr = (s->soc >= 0) ? [NSString stringWithFormat:@"%d%%", s->soc] : @"--";
        self.diagChargeItem.title = [NSString stringWithFormat:@"无线充电：Vout=%umV / Iout=%umA / TxState=%u / Dock SOC=%@",
                                     s->voutMv, s->ioutMa, s->txState, socStr];
    } else {
        self.diagHallItem.title = @"磁吸霍尔：未发布 ShengPenState（需启用 touch-pen）";
        self.diagChargeItem.title = @"无线充电：不可用";
    }

    NSString *msb = nil;
    formatDockMacPair(s, &msb, NULL);
    NSString *bleBattStr = (s->bleBattery >= 0) ? [NSString stringWithFormat:@"%d%%", s->bleBattery] : @"--";
    self.diagBleItem.title = [NSString stringWithFormat:@"蓝牙 HID：%@ · MAC %@ · 0022:%04X 电量 %@",
                              s->bleConnected ? @"已连接" : @"未连接",
                              msb ?: @"未知",
                              s->bleConnected ? s->blePid : kPenPidM80p,
                              bleBattStr];

    if (s->diag.present) {
        self.diagKernelItem.title = [NSString stringWithFormat:@"内核驱动：mode=%u · svc=%u · ble=%u/%u · r5=%u / r2=%u / pmax=%u",
                                     s->diag.mode, s->diag.svcActive, s->diag.bleSeen, s->diag.bleAttached,
                                     s->diag.r5Count, s->diag.r2Count, s->diag.pMax];
    } else {
        self.diagKernelItem.title = @"内核驱动：未检测到 [pen] 诊断行";
    }
}

// ============================================================================
// Serialized Per-Profile Kernel Feel Sync & Profile Activation
// ============================================================================

- (void)syncKernelFeelAsync:(const ShengPenKernelFeelConfig *)targetFeel
     allowInteractivePrompt:(BOOL)allowPrompt
                   hudTitle:(NSString *)hudTitle
                statusLabel:(NSString *)statusLabel {
    if (!targetFeel) return;

    // M-2: Submit desired target to the coalescer on main thread; read live kernel
    // state and build the diff batch strictly INSIDE the serial _sysctlQueue so rapid
    // profile switches (e.g. tablet -> drawing -> tablet) always see post-write state
    // and converge cleanly to the final active profile without stale overwrites.
    os_unfair_lock_lock(&_sysctlCoalescerLock);
    uint64_t reqGen = sheng_pen_sysctl_coalescer_submit(&_sysctlCoalescer, targetFeel);
    os_unfair_lock_unlock(&_sysctlCoalescerLock);

    // M-1 (v2.2): Serialize sysctl writes and disable manual UI controls while write is in flight
    _sysctlWriteInFlight++;
    if (allowPrompt) {
        _lastSysctlStatus = [NSString stringWithFormat:@"正在写入内核参数（%@）…", statusLabel ?: @"批量"];
        [self syncSettingsWindowUi];
    }

    NSString *hudCopy = [hudTitle copy];
    __weak ShengPenMenuBarController *weakSelf = self;
    dispatch_async(_sysctlQueue, ^{
        ShengPenMenuBarController *workerSelf = weakSelf;
        if (!workerSelf) return;

        os_unfair_lock_lock(&workerSelf->_sysctlCoalescerLock);
        BOOL preCheckCurrent = (workerSelf->_sysctlCoalescer.latestGen == reqGen);
        os_unfair_lock_unlock(&workerSelf->_sysctlCoalescerLock);

        BOOL ok = YES;
        uint32_t wroteCount = 0u;
        if (preCheckCurrent) {
            ShengPenKernelFeelConfig currentFeel;
            uint8_t validMask = readCurrentKernelFeel(&currentFeel);
            ShengPenSysctlBatch batch;
            os_unfair_lock_lock(&workerSelf->_sysctlCoalescerLock);
            int stillCurrent = sheng_pen_sysctl_coalescer_prepare_batch(
                &workerSelf->_sysctlCoalescer, reqGen, &currentFeel, validMask, &batch);
            os_unfair_lock_unlock(&workerSelf->_sysctlCoalescerLock);

            if (stillCurrent && batch.count > 0u) {
                wroteCount = batch.count;
                ok = executeSysctlBatchBlocking(&batch, allowPrompt);
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            ShengPenMenuBarController *strongSelf = weakSelf;
            if (!strongSelf) return;
            if (strongSelf->_sysctlWriteInFlight > 0) {
                strongSelf->_sysctlWriteInFlight--;
            }

            os_unfair_lock_lock(&strongSelf->_sysctlCoalescerLock);
            BOOL isLatest = (strongSelf->_sysctlCoalescer.latestGen == reqGen);
            os_unfair_lock_unlock(&strongSelf->_sysctlCoalescerLock);

            if (isLatest) {
                if (allowPrompt) {
                    if (wroteCount == 0u) {
                        strongSelf->_lastSysctlStatus = @"✓ 内核参数已与当前情景一致（无需写入）";
                    } else {
                        strongSelf->_lastSysctlStatus = ok
                            ? [NSString stringWithFormat:@"✓ 已实时同步 %u 项内核参数", wroteCount]
                            : @"未应用更改（已取消管理员授权或内核拒绝）";
                    }
                } else if (hudCopy.length > 0) {
                    NSString *msg = ok
                        ? hudCopy
                        : [NSString stringWithFormat:@"%@ · 内核参数需免密同步", hudCopy];
                    [strongSelf.hudController showMessage:msg duration:ok ? 1.2 : 1.8];
                }
            }
            [strongSelf syncSettingsWindowUi];
        });
    });
}

- (void)activateProfileById:(NSString *)profileId showHud:(BOOL)showHud {
    if (!profileId || profileId.length == 0) return;
    if (!sheng_pen_store_set_active(&_profileStore, profileId.UTF8String)) return;

    _profileStoreRevision++;
    saveProfileStoreToDefaults(&_profileStore);
    const ShengPenProfile *active = sheng_pen_store_active_profile(&_profileStore);
    if (!active) return;

    [self.eventEngine updateProfile:active
                enableFocusAirMouse:(_profileStore.enableFocusAirMouse != 0u)
                    profileSwitched:YES];
    [self syncSettingsWindowUi];
    [self updateUiFromSnapshot:&_lastSnap view:&_lastView];

    NSString *hudText = showHud
        ? [NSString stringWithFormat:@"已切换至 %@", utf8StringOrEmpty(active->name)]
        : nil;

    if (active->kernelFeel.syncEnabled) {
        [self syncKernelFeelAsync:&active->kernelFeel
           allowInteractivePrompt:NO
                         hudTitle:hudText
                      statusLabel:utf8StringOrEmpty(active->name)];
    } else {
        // Cancel any superseded queued kernel-feel sync from an earlier profile
        os_unfair_lock_lock(&_sysctlCoalescerLock);
        _sysctlCoalescer.latestGen++;
        _sysctlCoalescer.hasTarget = 0u;
        os_unfair_lock_unlock(&_sysctlCoalescerLock);
        if (hudText) {
            [self.hudController showMessage:hudText duration:1.2];
        }
    }
}

// ============================================================================
// NSMenuDelegate & Menu Actions
// ============================================================================

- (void)menuWillOpen:(NSMenu *)menu {
    (void)menu;
    // Rebuild cleanly right before opening, then mark open so 2s pollTimer never tears down items
    _menuIsOpen = NO;
    [self rebuildDynamicProfileMenuItemsIfNeeded];
    _menuIsOpen = YES;
    [self refreshNow];
}

- (void)menuDidClose:(NSMenu *)menu {
    (void)menu;
    _menuIsOpen = NO;
    [self rebuildDynamicProfileMenuItemsIfNeeded];
}

- (void)selectProfileFromMenu:(NSMenuItem *)sender {
    NSString *pid = sender.representedObject;
    if ([pid isKindOfClass:[NSString class]]) {
        [self activateProfileById:pid showHud:YES];
    }
}

- (void)manualPairAction:(id)sender {
    (void)sender;
    sheng_pen_dock_reset_backoff(&_sm);
    NSString *msb = nil, *lsb = nil;
    formatDockMacPair(&_lastSnap, &msb, &lsb);
    [self.ble startPairingWithPrimaryMac:msb altMac:lsb timeoutSec:30.0];
    [self refreshNow];
}

- (void)toggleAutoStart:(id)sender {
    (void)sender;
    BOOL target = !isLaunchAgentEnabled();
    setLaunchAgentEnabled(target);
    [self syncSettingsWindowUi];
    [self refreshNow];
}

- (void)toggleShowPercent:(id)sender {
    (void)sender;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:![ud boolForKey:kPrefShowBatteryPercent] forKey:kPrefShowBatteryPercent];
    _hasIconCache = NO;
    [self updateStatusBarIconForView:&_lastView];
    [self syncSettingsWindowUi];
    [self refreshNow];
}

- (void)toggleFocusAirMouse:(id)sender {
    (void)sender;
    BOOL nextVal = (_profileStore.enableFocusAirMouse == 0u);
    [self settingsDidToggleFocusAirMouse:nextVal];
}

- (void)toggleNotifications:(id)sender {
    (void)sender;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    BOOL nextVal = ![ud boolForKey:kPrefEnableNotifications];
    [ud setBool:nextVal forKey:kPrefEnableNotifications];
    if (nextVal) requestNotificationPermissionIfBundled();
    [self syncSettingsWindowUi];
    [self refreshNow];
}

// ============================================================================
// ShengPenSettingsDelegate & ShengPenEventEngineDelegate
// ============================================================================

- (void)settingsDidUpdateProfileStore:(const ShengPenProfileStore *)store
                      profileSwitched:(BOOL)profileSwitched {
    if (!store) return;
    _profileStore = *store;
    sheng_pen_store_sanitize(&_profileStore);
    _profileStoreRevision++;
    saveProfileStoreToDefaults(&_profileStore);

    const ShengPenProfile *active = sheng_pen_store_active_profile(&_profileStore);
    [self.eventEngine updateProfile:active
                enableFocusAirMouse:(_profileStore.enableFocusAirMouse != 0u)
                    profileSwitched:profileSwitched];
    [self syncSettingsWindowUi];
    [self updateUiFromSnapshot:&_lastSnap view:&_lastView];
}

- (void)settingsDidRequestActivateProfileId:(NSString *)profileId {
    [self activateProfileById:profileId showHud:YES];
}

- (void)settingsDidRequestWriteKernelFeel:(const ShengPenKernelFeelConfig *)feel
                                 forLabel:(NSString *)label {
    [self syncKernelFeelAsync:feel
       allowInteractivePrompt:YES
                     hudTitle:nil
                  statusLabel:label];
}

- (void)settingsDidToggleShowPercent:(BOOL)enabled {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kPrefShowBatteryPercent];
    _hasIconCache = NO;
    [self updateStatusBarIconForView:&_lastView];
    [self refreshNow];
    [self syncSettingsWindowUi];
}

- (void)settingsDidToggleFocusAirMouse:(BOOL)enabled {
    _profileStore.enableFocusAirMouse = enabled ? 1u : 0u;
    _profileStoreRevision++;
    saveProfileStoreToDefaults(&_profileStore);
    const ShengPenProfile *active = sheng_pen_store_active_profile(&_profileStore);
    [self.eventEngine updateProfile:active
                enableFocusAirMouse:enabled
                    profileSwitched:NO];
    [self refreshNow];
    [self syncSettingsWindowUi];
}

- (void)settingsDidToggleAutoStart:(BOOL)enabled {
    setLaunchAgentEnabled(enabled);
    [self refreshNow];
    [self syncSettingsWindowUi];
}

- (void)settingsDidRequestRecheckPermissions {
    [self.eventEngine syncRunningState];
    [self.eventEngine retryHidManagerIfNeeded];
    [self syncSettingsWindowUi];
    [self refreshNow];
}

- (void)eventEngineDidRequestNextProfile:(ShengPenEventEngine *)engine {
    (void)engine;
    const ShengPenProfile *next = sheng_pen_store_cycle_next(&_profileStore);
    if (next) {
        [self activateProfileById:utf8StringOrEmpty(next->id) showHud:YES];
    }
}

- (void)eventEngine:(ShengPenEventEngine *)engine didRequestTargetProfileId:(NSString *)profileId {
    (void)engine;
    [self activateProfileById:profileId showHud:YES];
}

- (void)writeDiagnosticsReportToPasteboardFromSnapshot:(const ShengPenDockSnapshot *)s
                                                  view:(const ShengPenDockViewState *)v {
    if (!s || !v) return;
    const ShengPenProfile *active = sheng_pen_store_active_profile(&_profileStore);
    NSString *msb = nil, *lsb = nil;
    formatDockMacPair(s, &msb, &lsb);

    NSMutableString *rep = [NSMutableString string];
    [rep appendString:@"=== ShengPenDock v1.0.0 Diagnostic Report ===\n"];
    [rep appendFormat:@"Status: %d | DockPresent: %u | BestBattery: %d%% (src=%d) | Power: %u mW\n",
     (int)v->status, v->dockPresent, v->bestBattery, (int)v->batterySource, v->powerMw];
    [rep appendFormat:@"Bluetooth: poweredOn=%u pairing=%u autoPairFails=%u exhausted=%u\n",
     s->btPoweredOn, s->pairingInProgress, _sm.consecutiveFailures, _sm.autoPairExhausted];
    [rep appendFormat:@"Dock: found=%u seq=%u valid=0x%x hall3=%u hall4=%u soc=%d txState=%u placeErr=%u vout=%umV iout=%umA err=%u lastRes=%d\n",
     s->dockFound, s->sequence, s->validMask, s->hall3, s->hall4, s->soc, s->txState, s->placeErr,
     s->voutMv, s->ioutMa, s->errors, s->lastResult];
    [rep appendFormat:@"DockMAC: msb=%@ lsb=%@\n", msb ?: @"none", lsb ?: @"none"];
    [rep appendFormat:@"BLE HID: connected=%u vid=0x%04x pid=0x%04x batt=%d transport=\"%s\" product=\"%s\" serial=\"%s\"\n",
     s->bleConnected, s->bleVid, s->blePid, s->bleBattery, s->bleTransport, s->bleProduct, s->bleSerial];
    if (active) {
        [rep appendFormat:@"ActiveProfile: id=%s count=%u focusAirMouse=%u axTrusted=%d listenAccess=%d needsTap=%d running=%d hidObs=%d\n",
         active->id, _profileStore.count, _profileStore.enableFocusAirMouse,
         AXIsProcessTrusted() ? 1 : 0, CGPreflightListenEventAccess() ? 1 : 0,
         self.eventEngine.needsTap ? 1 : 0,
         self.eventEngine.isRunning ? 1 : 0, self.eventEngine.hidInputObserved ? 1 : 0];
        [rep appendFormat:@"ProfileConfig: longPressMs=%u scrollMode=%d natural=%u momentum=%u speed=%.1f thresh=%.0f keys=[(s=%d,l=%d),(s=%d,l=%d),(s=%d,l=%d)]\n",
         active->longPressMs, (int)active->scrollMode, active->naturalScroll, active->momentumEnabled,
         active->scrollSpeed, active->dragThresholdPx,
         (int)active->keys[SHENG_PEN_KEY_LOWER].shortAction, (int)active->keys[SHENG_PEN_KEY_LOWER].longAction,
         (int)active->keys[SHENG_PEN_KEY_UPPER].shortAction, (int)active->keys[SHENG_PEN_KEY_UPPER].longAction,
         (int)active->keys[SHENG_PEN_KEY_FOCUS].shortAction, (int)active->keys[SHENG_PEN_KEY_FOCUS].longAction];
        [rep appendFormat:@"KernelFeelTarget: sync=%u hover=%d liftDrop=%d tapSlop=%d pmax=%d\n",
         active->kernelFeel.syncEnabled, active->kernelFeel.hoverMove,
         active->kernelFeel.liftDrop, active->kernelFeel.tapSlop, active->kernelFeel.pmax];
    }
    if (s->diag.present) {
        [rep appendFormat:@"Kernel [pen]: mode=%u init=%u model=%u cmd=%d svc=%u ev=%u f1d=%u dec=%u rng=%u tip=%u palm=%u ble=%u/%u r5=%u r2=%u key=0x%x p=%u pmax=%u dt=%ums\n",
         s->diag.mode, s->diag.initMode, s->diag.model, s->diag.cmdRc,
         s->diag.svcActive, s->diag.svcEvents, s->diag.frames1d, s->diag.decoded,
         s->diag.inRange, s->diag.tip, s->diag.palmDrops,
         s->diag.bleSeen, s->diag.bleAttached, s->diag.r5Count, s->diag.r2Count,
         s->diag.lastKey, s->diag.pressure, s->diag.pMax, s->diag.bleDtMs];
    } else {
        [rep appendString:@"Kernel [pen]: unavailable\n"];
    }

    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:rep forType:NSPasteboardTypeString];
}

- (void)copyDiagnosticsReport:(id)sender {
    (void)sender;
    if (_terminating) return;
    BOOL btOn = self.ble.isPoweredOn;
    BOOL pairing = self.ble.pairingActive;
    __weak ShengPenMenuBarController *weakSelf = self;
    dispatch_async(_pollQueue, ^{
        ShengPenDockSnapshot snap;
        @autoreleasepool {
            snap = captureSnapshot(btOn, pairing);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            ShengPenMenuBarController *strongSelf = weakSelf;
            if (!strongSelf || strongSelf->_terminating) return;
            if (!strongSelf.inRefresh) {
                strongSelf.inRefresh = YES;
                [strongSelf applyCapturedSnapshot:snap];
                [strongSelf writeDiagnosticsReportToPasteboardFromSnapshot:&strongSelf->_lastSnap
                                                                      view:&strongSelf->_lastView];
            } else {
                [strongSelf writeDiagnosticsReportToPasteboardFromSnapshot:&snap
                                                                      view:&strongSelf->_lastView];
            }
        });
    });
}

- (void)quitApp:(id)sender {
    (void)sender;
    [NSApp terminate:nil];
}

// ============================================================================
// ShengPenBlePairDelegate
// ============================================================================

- (void)blePairingStateDidChange:(BOOL)btPoweredOn pairing:(BOOL)pairing {
    (void)btPoweredOn;
    (void)pairing;
    [self refreshNow];
}

- (void)blePairingDidFinish:(BOOL)succeeded message:(NSString *)message {
    (void)message;
    sheng_pen_dock_record_pair_result(&_sm, succeeded ? 1 : 0, monotonicNowMs());
    [self refreshNow];
}

@end

// ============================================================================
// Headless CLI Pairing / Daemon Runner (100% Backwards Compatible)
// ============================================================================

static volatile sig_atomic_t gCliStopRequested = 0;

static void handleCliSignal(int sig) {
    (void)sig;
    gCliStopRequested = 1;
    CFRunLoopStop(CFRunLoopGetMain());
}

@interface ShengPenCliRunner : NSObject <ShengPenBlePairDelegate>
@property (nonatomic, strong) ShengPenBleManager *ble;
@property (nonatomic, copy) NSString *explicitMac;
@property (nonatomic, assign) BOOL daemonMode;
@property (nonatomic, assign) NSTimeInterval deadline;
@property (nonatomic, assign) BOOL done;
@property (nonatomic, assign) int exitCode;
@property (nonatomic, assign) ShengPenDockStateMachine sm;
@property (nonatomic, strong) NSTimer *pollTimer;
@end

@implementation ShengPenCliRunner

- (instancetype)initWithMac:(NSString *)explicitMac daemon:(BOOL)daemon timeoutSec:(NSTimeInterval)timeoutSec {
    self = [super init];
    if (self) {
        _explicitMac = explicitMac;
        _daemonMode = daemon;
        _deadline = daemon ? 0.0 : ([NSDate timeIntervalSinceReferenceDate] + timeoutSec);
        sheng_pen_dock_sm_init(&_sm);
        _ble = [[ShengPenBleManager alloc] initWithVerbose:YES];
        _ble.delegate = self;
    }
    return self;
}

- (void)finishWithCode:(int)code {
    [self.ble stopScan];
    [self.pollTimer invalidate];
    self.pollTimer = nil;
    self.exitCode = code;
    self.done = YES;
    CFRunLoopStop(CFRunLoopGetMain());
}

- (void)pollTick:(NSTimer *)timer {
    (void)timer;
    if (self.done) return;
    @autoreleasepool {
        ShengPenDockSnapshot snap = captureSnapshot(self.ble.isPoweredOn, self.ble.pairingActive);
        if (snap.bleConnected) {
            [self.ble notifyHidAttached];
            if (!self.daemonMode) {
                printf("dock-pair: 0022:%04x IOHIDUserDevice attached (\"%s\")\n",
                       snap.blePid, snap.bleProduct);
                fflush(stdout);
                [self finishWithCode:0];
                return;
            }
            return;
        }

        if (!self.daemonMode && self.deadline > 0.0 && [NSDate timeIntervalSinceReferenceDate] >= self.deadline) {
            printf("dock-pair: timed out waiting for Focus Pen pairing/HID attachment\n");
            fflush(stdout);
            [self finishWithCode:1];
            return;
        }

        if (self.daemonMode) {
            ShengPenDockViewState view;
            uint32_t notify = 0u;
            int triggerAuto = 0;
            sheng_pen_dock_step(&_sm, &snap, &view, &notify, &triggerAuto);
            if (triggerAuto) {
                NSString *msb = nil, *lsb = nil;
                formatDockMacPair(&snap, &msb, &lsb);
                if (msb) {
                    [self.ble startPairingWithPrimaryMac:msb altMac:lsb timeoutSec:25.0];
                }
            }
        } else if (!self.ble.pairingActive && self.ble.isPoweredOn) {
            NSString *msb = self.explicitMac;
            NSString *lsb = nil;
            if (!msb) formatDockMacPair(&snap, &msb, &lsb);
            if (msb) {
                NSTimeInterval rem = self.deadline - [NSDate timeIntervalSinceReferenceDate];
                [self.ble startPairingWithPrimaryMac:msb altMac:lsb timeoutSec:(rem > 2.0 ? rem : 2.0)];
            }
        }
    }
}

- (void)blePairingStateDidChange:(BOOL)btPoweredOn pairing:(BOOL)pairing {
    (void)btPoweredOn;
    (void)pairing;
    [self pollTick:nil];
}

- (void)blePairingDidFinish:(BOOL)succeeded message:(NSString *)message {
    (void)message;
    sheng_pen_dock_record_pair_result(&_sm, succeeded ? 1 : 0, monotonicNowMs());
}

@end

// ============================================================================
// Entry Point
// ============================================================================

static void printUsage(void) {
    printf("Usage:\n"
           "  ShengPenDock                                     Launch native macOS Menu Bar app\n"
           "  sheng-pen-dock --status | --once                 Print dock, BLE HID, and kernel [pen] status\n"
           "  sheng-pen-dock --pair [--mac XX:XX:XX:XX:XX:XX] [--timeout N]\n"
           "  sheng-pen-dock --daemon                          Run headless auto-pair daemon\n"
           "  sheng-pen-dock --help                            Show this help\n");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        BOOL modeStatus = NO;
        BOOL modePair   = NO;
        BOOL modeDaemon = NO;
        BOOL modeGui    = NO;
        NSString *explicitMac = nil;
        NSTimeInterval timeoutSec = 30.0;

        for (int i = 1; i < argc; ++i) {
            if (strncmp(argv[i], "-psn_", 5) == 0) {
                continue;
            } else if (strcmp(argv[i], "--status") == 0 || strcmp(argv[i], "--once") == 0) {
                modeStatus = YES;
            } else if (strcmp(argv[i], "--pair") == 0) {
                modePair = YES;
            } else if (strcmp(argv[i], "--daemon") == 0) {
                modeDaemon = YES;
            } else if (strcmp(argv[i], "--ui") == 0 || strcmp(argv[i], "--menubar") == 0) {
                modeGui = YES;
            } else if (strcmp(argv[i], "--mac") == 0 && i + 1 < argc) {
                explicitMac = normalizeMacString([NSString stringWithUTF8String:argv[++i]]);
                if (!explicitMac) {
                    fprintf(stderr, "ERROR: invalid --mac format (expected XX:XX:XX:XX:XX:XX)\n");
                    return 2;
                }
            } else if (strcmp(argv[i], "--timeout") == 0 && i + 1 < argc) {
                double t = atof(argv[++i]);
                if (t >= 3.0 && t <= 600.0) timeoutSec = t;
            } else if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
                printUsage();
                return 0;
            } else {
                fprintf(stderr, "ERROR: unknown argument: %s\n", argv[i]);
                printUsage();
                return 2;
            }
        }

        if (!modeStatus && !modePair && !modeDaemon && !modeGui) {
            modeGui = YES;
        }

        if (modeStatus && !modePair && !modeDaemon && !modeGui) {
            printStatus();
            return 0;
        }

        if (modeGui) {
            if (!acquireSingleInstanceLock()) {
                return 0;
            }
            NSApplication *app = [NSApplication sharedApplication];
            [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
            ShengPenMenuBarController *delegate = [[ShengPenMenuBarController alloc] init];
            app.delegate = delegate;
            [app run];
            releaseSingleInstanceLock();
            return 0;
        }

        if (modeDaemon && !acquireSingleInstanceLock()) {
            printf("dock-daemon: another ShengPenDock instance is already running; exiting\n");
            fflush(stdout);
            return 0;
        }

        signal(SIGINT, handleCliSignal);
        signal(SIGTERM, handleCliSignal);

        ShengPenCliRunner *runner = [[ShengPenCliRunner alloc] initWithMac:explicitMac
                                                                    daemon:modeDaemon
                                                                timeoutSec:timeoutSec];
        runner.pollTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                            target:runner
                                                          selector:@selector(pollTick:)
                                                          userInfo:nil
                                                           repeats:YES];
        [runner pollTick:runner.pollTimer];

        while (!runner.done && !gCliStopRequested) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, false);
        }
        releaseSingleInstanceLock();
        return gCliStopRequested ? 0 : runner.exitCode;
    }
}
