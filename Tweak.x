/* BufferBuddy rewrites complete SABR policy parts before YouTube consumes them. */
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/lock.h>

#import "BBPolicyEngine.h"
#import "BBPreferences.h"

/* ------------------------------------------------------------------ */
/* Preferences (NSUserDefaults, keys shared with prefs/Root.plist)    */
/* ------------------------------------------------------------------ */

static NSString *const BBEnabledKey = @"BBEnabled";
NSString *const BBPresetKey = @"BBPlaybackBufferPreset";
NSString *const BBTargetSecondsKey = @"BBTargetSeconds";
NSString *const BBMemoryCapMBKey = @"BBMemoryCapMB";
static NSString *const BBProbeEnabledKey = @"BBProbeEnabled";

const BBBufferLimits BBPresetLimits[BBPresetCount] = {
    [BBPresetLow] = {90, 64},
    [BBPresetMedium] = {180, 100},
    [BBPresetMaximum] = {300, 128},
};

BBPlaybackBufferPreset BBSelectedPreset(void) {
    NSInteger preset = [NSUserDefaults.standardUserDefaults integerForKey:BBPresetKey];
    return preset >= BBPresetDefault && preset < BBPresetCount ? preset : BBPresetDefault;
}

static void BBRegisterDefaults(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSDictionary *stored = [defaults persistentDomainForName:NSBundle.mainBundle.bundleIdentifier];
    if (!stored[BBPresetKey]) {
        NSNumber *legacyEnabled = stored[BBEnabledKey];
        BOOL hasLegacySettings = legacyEnabled || stored[BBTargetSecondsKey] || stored[BBMemoryCapMBKey];
        if (hasLegacySettings) {
            BBPlaybackBufferPreset migrated = legacyEnabled && !legacyEnabled.boolValue ? BBPresetDefault : BBPresetCustom;
            [defaults setInteger:migrated forKey:BBPresetKey];
        }
    }
    [defaults registerDefaults:@{
        BBPresetKey: @(BBPresetDefault),
        BBTargetSecondsKey: @300,
        BBMemoryCapMBKey: @0, /* 0 = Auto (100 MiB) */
        BBProbeEnabledKey: @NO,
    }];
}

static bb_settings_t BBSettingsFromPrefs(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BBPlaybackBufferPreset preset = BBSelectedPreset();
    BBBufferLimits limits = BBPresetLimits[preset];
    if (preset == BBPresetCustom) {
        limits.seconds = [defaults integerForKey:BBTargetSecondsKey];
        if (limits.seconds <= 0) limits.seconds = BBPresetLimits[BBPresetMaximum].seconds;
        limits.budgetMiB = [defaults integerForKey:BBMemoryCapMBKey];
    }
    return (bb_settings_t){
        .enabled = preset != BBPresetDefault,
        .target_ms = (int64_t)limits.seconds * 1000,
        .cap_bytes = limits.budgetMiB > 0 ? (int64_t)limits.budgetMiB * 1024 * 1024 : 0,
    };
}

/* ------------------------------------------------------------------ */
/* Integration seam: one UMP chunk in, one UMP chunk out.             */
/* The receive hook passes complete media headers and policies here. */
/* ------------------------------------------------------------------ */

static bb_state_t BBState;
static os_unfair_lock BBStateLock = OS_UNFAIR_LOCK_INIT;
static BOOL BBStateInitialized = NO;

NSData *BBProcessUMPChunk(NSData *chunk) {
    if (!chunk) return nil;
    bb_settings_t settings = BBSettingsFromPrefs();
    if (!settings.enabled) return chunk;

    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    uint64_t now_ms = (uint64_t)ts.tv_sec * 1000 + (uint64_t)ts.tv_nsec / 1000000;

    os_unfair_lock_lock(&BBStateLock);
    if (!BBStateInitialized) {
        bb_state_init(&BBState);
        BBStateInitialized = YES;
    }
    uint8_t *out = NULL;
    size_t out_len = 0;
    int changed = 0;
    int rc = bb_process_ump(&BBState, &settings, (const uint8_t *)chunk.bytes,
                            chunk.length, now_ms, &out, &out_len, &changed);
    os_unfair_lock_unlock(&BBStateLock);
    if (rc != 0 || !out) return chunk; /* allocation failure: fail-open */
    return [NSData dataWithBytesNoCopy:out length:out_len freeWhenDone:YES];
}

/* ------------------------------------------------------------------ */
/* Probe: find the SABR/UMP surface from inside the running app.      */
/* Writes Documents/BufferBuddy/probe.txt. Class and method names    */
/* only — no account, video, or playback data.                       */
/* ------------------------------------------------------------------ */

static BOOL BBClassNameMatches(NSString *name) {
    /* Tightened in 0.2: bare "ump"/"abr" matched every Dump class and
     * every library/brightness name (254 noisy rows in the 0.1 probe). */
    NSString *lower = [name lowercaseString];
    static const char *needles[] = {
        "sabr", "onesie", "ustream", "hamplayer", "hamabr", "mlabr",
        "mlonesie", "mlserverabr", "mlplatypus", "nextrequestpolicy",
        "readahead", "umpcontroller", "umpfetcher",
    };
    for (size_t i = 0; i < sizeof(needles) / sizeof(needles[0]); i++) {
        if ([lower containsString:[NSString stringWithUTF8String:needles[i]]]) return YES;
    }
    return NO;
}

static void BBProbeDump(void) {
    @autoreleasepool {
        unsigned int count = 0;
        Class *classes = objc_copyClassList(&count);
        NSMutableString *report = [NSMutableString string];
        NSString *appVersion = [[NSBundle mainBundle]
            objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        [report appendFormat:@"BufferBuddy probe\nYouTube: %@\niOS: %@\nclasses scanned: %u\n\n",
            appVersion ?: @"?", [[UIDevice currentDevice] systemVersion], count];
        unsigned int matched = 0;
        for (unsigned int i = 0; i < count && matched < 1000; i++) {
            NSString *name = NSStringFromClass(classes[i]);
            if (!BBClassNameMatches(name)) continue;
            matched++;
            [report appendFormat:@"CLASS %@\n", name];
            unsigned int methodCount = 0;
            Method *methods = class_copyMethodList(classes[i], &methodCount);
            for (unsigned int m = 0; m < methodCount && m < 200; m++) {
                [report appendFormat:@"  - %@ [%s]\n",
                    NSStringFromSelector(method_getName(methods[m])),
                    method_getTypeEncoding(methods[m]) ?: "?"];
            }
            free(methods);
            Method *classMethods = class_copyMethodList(object_getClass(classes[i]), &methodCount);
            for (unsigned int m = 0; m < methodCount && m < 200; m++) {
                [report appendFormat:@"  + %@ [%s]\n",
                    NSStringFromSelector(method_getName(classMethods[m])),
                    method_getTypeEncoding(classMethods[m]) ?: "?"];
            }
            free(classMethods);
        }
        free(classes);
        [report appendFormat:@"\nmatched classes: %u\n", matched];

        NSString *dir = [NSHomeDirectory()
            stringByAppendingPathComponent:@"Documents/BufferBuddy"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        NSString *path = [dir stringByAppendingPathComponent:@"probe.txt"];
        NSError *writeError = nil;
        [report writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&writeError];
        /* Redundant copy: if the Documents write fails (or the user opens
         * the wrong container), the tmp copy is a second place to look. */
        NSString *tmpPath = [NSTemporaryDirectory()
            stringByAppendingPathComponent:@"BufferBuddy-probe.txt"];
        [report writeToFile:tmpPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        NSLog(@"[BufferBuddy] probe wrote %@ (%u matched classes, error: %@); tmp copy %@; home=%@",
              path, matched, writeError, tmpPath, NSHomeDirectory());
    }
}

static const char BBAssocPendingKey;

static IMP BBOrigDidReceiveData = NULL;
static IMP BBOrigDidCompleteWithError = NULL;
static NSString *BBLastPolicy;
static BOOL BBHookInstalled;
static NSMutableArray<NSString *> *trace;
static BOOL collecting;
static double traceStart;
static NSArray *installedObservers;
static NSUInteger receiveCalls, completeParts, policyParts;
static NSMutableDictionary<NSString *, NSNumber *> *lastSampleTimes;
static NSString *lastServerABR;

void BBCollect(BOOL enabled) {
    @synchronized ([NSDate class]) {
        if (enabled) {
            trace = [NSMutableArray array];
            lastSampleTimes = [NSMutableDictionary dictionary];
            lastServerABR = nil;
            receiveCalls = completeParts = policyParts = 0;
            traceStart = NSProcessInfo.processInfo.systemUptime;
            bb_settings_t settings = BBSettingsFromPrefs();
            [trace addObject:[NSString stringWithFormat:@"BufferBuddy | YouTube %@ | policy hook %@ | observers %@\nEnabled: %@ | Target: %lld ms | Budget preference: %lld MiB (0 = automatic)",
                [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"],
                BBHookInstalled ? @"active" : @"unavailable", [installedObservers componentsJoinedByString:@", "],
                settings.enabled ? @"YES" : @"NO", (long long)settings.target_ms,
                (long long)(settings.cap_bytes / (1024 * 1024))]];
        }
        collecting = enabled;
    }
}

BOOL BBCollecting(void) {
    @synchronized ([NSDate class]) { return collecting; }
}

NSString *BBLogSnapshot(void) {
    @synchronized ([NSDate class]) {
        if (!trace) return nil;
        return [NSString stringWithFormat:@"%@\nUMP receive calls: %lu | complete parts: %lu | policy parts: %lu\n%@",
            trace.firstObject, (unsigned long)receiveCalls, (unsigned long)completeParts,
            (unsigned long)policyParts, [[trace subarrayWithRange:NSMakeRange(1, trace.count - 1)] componentsJoinedByString:@"\n"]];
    }
}

static void BBRecord(NSString *event) {
    @synchronized ([NSDate class]) {
        if (!collecting) return;
        if (trace.count >= 2001) [trace removeObjectAtIndex:1];
        [trace addObject:[NSString stringWithFormat:@"+%.3fs %@", NSProcessInfo.processInfo.systemUptime - traceStart, event]];
    }
}

static void BBRecordServerABR(BOOL enabled) {
    @synchronized ([NSDate class]) {
        if (!collecting) return;
        NSString *value = enabled ? @"YES" : @"NO";
        if ([lastServerABR isEqualToString:value]) return;
        lastServerABR = value;
        BBRecord([NSString stringWithFormat:@"MLHAMPlayerItem usingServerABR = %@", value]);
    }
}

static BOOL BBShouldSample(NSString *name) {
    @synchronized ([NSDate class]) {
        if (!collecting) return NO;
        double now = NSProcessInfo.processInfo.systemUptime;
        NSNumber *last = lastSampleTimes[name];
        if (last && now - last.doubleValue < 1.0) return NO;
        lastSampleTimes[name] = @(now);
        return YES;
    }
}

static void BBRecordSample(NSString *name, NSString *(^message)(void)) {
    if (BBShouldSample(name)) BBRecord(message());
}

typedef struct HAMReadaheadPolicyResult {
    double value;
    BOOL flag;
} BBReadaheadResult;

static void BBObservePolicyEvaluations(NSMutableArray *installed) {
    for (NSString *name in @[@"MLServerReadaheadPolicy", @"HAMDynamicReadaheadPolicy"]) {
        Class cls = NSClassFromString(name);
        SEL sel = @selector(evaluate);
        Method method = class_getInstanceMethod(cls, sel);
        if (!method) continue;
        NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
        if (signature.numberOfArguments != 2 || strcmp(signature.methodReturnType, @encode(BBReadaheadResult)))
            continue;
        IMP original = method_getImplementation(method);
        IMP observer = imp_implementationWithBlock(^BBReadaheadResult(id receiver) {
            BBReadaheadResult result = ((BBReadaheadResult (*)(id, SEL))original)(receiver, sel);
            BBRecordSample(name, ^NSString *{
                return [NSString stringWithFormat:@"%@ evaluate returned %.6g, flag=%d (raw)", name, result.value, result.flag];
            });
            return result;
        });
        if (!class_addMethod(cls, sel, observer, method_getTypeEncoding(method)))
            method_setImplementation(method, observer);
        [installed addObject:[name stringByAppendingString:@" evaluate"]];
    }
}

static void BBObservePlatypusLoader(NSMutableArray *installed) {
    Class cls = NSClassFromString(@"MLPlatypusABRLoader");
    for (NSString *name in @[@"continueLoading", @"playbackControllerCallbacksGetAbrState:", @"onChunkStartLoading:"]) {
        SEL sel = NSSelectorFromString(name);
        Method method = class_getInstanceMethod(cls, sel);
        if (!method) continue;
        NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
        if (strcmp(signature.methodReturnType, @encode(void))) continue;
        NSString *label = [@"MLPlatypusABRLoader " stringByAppendingString:name];
        IMP original = method_getImplementation(method);
        IMP observer = NULL;
        if (sel == @selector(continueLoading) && signature.numberOfArguments == 2) {
            observer = imp_implementationWithBlock(^(id receiver) {
                BBRecordSample(label, ^NSString *{ return label; });
                ((void (*)(id, SEL))original)(receiver, sel);
            });
        } else if (signature.numberOfArguments == 3) {
            const char *argType = [signature getArgumentTypeAtIndex:2];
            if (sel == @selector(playbackControllerCallbacksGetAbrState:) && !strcmp(argType, "^v")) {
                observer = imp_implementationWithBlock(^(id receiver, void *state) {
                    BBRecordSample(label, ^NSString *{ return label; });
                    ((void (*)(id, SEL, void *))original)(receiver, sel, state);
                });
            } else if (sel == @selector(onChunkStartLoading:) && !strcmp(argType, "@")) {
                observer = imp_implementationWithBlock(^(id receiver, id chunk) {
                    BBRecordSample(label, ^NSString *{ return label; });
                    ((void (*)(id, SEL, id))original)(receiver, sel, chunk);
                });
            }
        }
        if (!observer) continue;
        if (!class_addMethod(cls, sel, observer, method_getTypeEncoding(method)))
            method_setImplementation(method, observer);
        [installed addObject:label];
    }
}

typedef struct {
    double first, second, third;
} BBPlayerTime;

static BOOL BBMatchesGetter(Method method, const char *returnType) {
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    return signature.numberOfArguments == 2 && !strcmp(signature.methodReturnType, returnType);
}

static void BBObserveBufferedMediaTime(NSMutableArray *installed) {
    Class cls = NSClassFromString(@"MLHAMPlayerItem");
    SEL sel = @selector(bufferedMediaTime);
    Method method = class_getInstanceMethod(cls, sel);
    if (!BBMatchesGetter(method, @encode(double))) return;
    SEL current = @selector(currentTime);
    Method currentMethod = class_getInstanceMethod(cls, current);
    BOOL hasCurrentTime = BBMatchesGetter(currentMethod, @encode(BBPlayerTime));
    IMP original = method_getImplementation(method);
    NSString *label = hasCurrentTime ? @"MLHAMPlayerItem bufferedMediaTime + currentTime"
                                     : @"MLHAMPlayerItem bufferedMediaTime";
    IMP observer = imp_implementationWithBlock(^double(id receiver) {
        double value = ((double (*)(id, SEL))original)(receiver, sel);
        BBRecordSample(label, ^NSString *{
            Method runtimeCurrent = hasCurrentTime ? class_getInstanceMethod(object_getClass(receiver), current) : NULL;
            if (BBMatchesGetter(runtimeCurrent, @encode(BBPlayerTime))) {
                BBPlayerTime time = ((BBPlayerTime (*)(id, SEL))method_getImplementation(runtimeCurrent))(receiver, current);
                return [NSString stringWithFormat:@"%@ | buffered=%.6g | current=(%.6g, %.6g, %.6g) (raw)",
                    label, value, time.first, time.second, time.third];
            }
            return [NSString stringWithFormat:@"%@ %.6g (raw)", label, value];
        });
        return value;
    });
    if (!class_addMethod(cls, sel, observer, method_getTypeEncoding(method)))
        method_setImplementation(method, observer);
    [installed addObject:label];
}

static void BBObserveTrackBuffer(NSMutableArray *installed) {
    Class cls = NSClassFromString(@"MLServerABRController");
    SEL sel = @selector(bufferedTime);
    SEL current = @selector(currentMediaTimeSeconds);
    SEL contentType = @selector(mediaContentType);
    Method method = class_getInstanceMethod(cls, sel);
    Method currentMethod = class_getInstanceMethod(cls, current);
    Method typeMethod = class_getInstanceMethod(cls, contentType);
    if ((!BBMatchesGetter(method, @encode(CMTime)) && !BBMatchesGetter(method, "{?=qiIq}")) ||
        !BBMatchesGetter(currentMethod, @encode(double)) || !BBMatchesGetter(typeMethod, @encode(int))) return;
    IMP original = method_getImplementation(method);
    IMP currentGetter = method_getImplementation(currentMethod);
    IMP typeGetter = method_getImplementation(typeMethod);
    NSString *label = @"MLServerABRController track buffer";
    IMP observer = imp_implementationWithBlock(^CMTime(id receiver) {
        CMTime value = ((CMTime (*)(id, SEL))original)(receiver, sel);
        if (CMTIME_IS_NUMERIC(value) && BBCollecting()) {
            int type = ((int (*)(id, SEL))typeGetter)(receiver, contentType);
            NSString *trackLabel = [NSString stringWithFormat:@"%@ type=%d", label, type];
            BBRecordSample(trackLabel, ^NSString *{
                double end = CMTimeGetSeconds(value);
                double playhead = ((double (*)(id, SEL))currentGetter)(receiver, current);
                return [NSString stringWithFormat:@"%@ | buffered=%.3fs | playhead=%.3fs | delta=%.3fs",
                    trackLabel, end, playhead, end - playhead];
            });
        }
        return value;
    });
    if (!class_addMethod(cls, sel, observer, method_getTypeEncoding(method)))
        method_setImplementation(method, observer);
    [installed addObject:label];
}

static void BBObservePlayerPath(NSMutableArray *installed) {
    NSDictionary *entryPoints = @{
        @"MLPlatypusABRLoader": @"loadVideo",
        @"MLServerABRController": @"prepare",
        @"MLHAMPlayerItem": @"usingServerABR"
    };
    for (NSString *name in entryPoints) {
        Class cls = NSClassFromString(name);
        SEL sel = NSSelectorFromString(entryPoints[name]);
        Method method = class_getInstanceMethod(cls, sel);
        if (!method) continue;
        NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
        if (signature.numberOfArguments != 2) continue;
        IMP original = method_getImplementation(method);
        IMP observer;
        if ([name isEqualToString:@"MLPlatypusABRLoader"]) {
            if (strcmp(signature.methodReturnType, @encode(void))) continue;
            observer = imp_implementationWithBlock(^(id receiver) {
                if (BBCollecting()) BBRecord(@"MLPlatypusABRLoader loadVideo");
                ((void (*)(id, SEL))original)(receiver, sel);
            });
        } else {
            if (strcmp(signature.methodReturnType, @encode(BOOL))) continue;
            observer = imp_implementationWithBlock(^BOOL(id receiver) {
                BOOL result = ((BOOL (*)(id, SEL))original)(receiver, sel);
                if ([name isEqualToString:@"MLHAMPlayerItem"]) BBRecordServerABR(result);
                else if (BBCollecting()) BBRecord([NSString stringWithFormat:@"%@ %@ = %@",
                    name, NSStringFromSelector(sel), result ? @"YES" : @"NO"]);
                return result;
            });
        }
        if (!class_addMethod(cls, sel, observer, method_getTypeEncoding(method)))
            method_setImplementation(method, observer);
        [installed addObject:[NSString stringWithFormat:@"%@ %@", name, NSStringFromSelector(sel)]];
    }
}

static void BBObserveReadahead(void) {
    NSMutableArray *installed = [NSMutableArray array];
    NSDictionary *selectors = @{@"MLABRPolicy": @"setReadaheadCap:",
        @"MLServerReadaheadPolicy": @"setPreferredTargetReadahead:",
        @"HAMDynamicReadaheadPolicy": @"setPreferredTargetReadahead:",
        @"MLHAMPlayerItem": @"setPreferredMaxReadahead:"};
    for (NSString *name in selectors) {
        SEL sel = NSSelectorFromString(selectors[name]);
        Class cls = NSClassFromString(name);
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) continue;
        NSMethodSignature *sig = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(m)];
        if (sig.numberOfArguments != 3 || strcmp(sig.methodReturnType, "v") ||
            strcmp([sig getArgumentTypeAtIndex:2], "d")) continue;
        IMP previous = method_getImplementation(m);
        IMP observer = imp_implementationWithBlock(^(id receiver, double value) {
            if (BBCollecting()) BBRecord([NSString stringWithFormat:@"%@ %@ %.6g (raw)", name, NSStringFromSelector(sel), value]);
            ((void (*)(id, SEL, double))previous)(receiver, sel, value);
        });
        if (!class_addMethod(cls, sel, observer, method_getTypeEncoding(m))) method_setImplementation(m, observer);
        [installed addObject:name];
    }
    BBObservePlayerPath(installed);
    BBObservePolicyEvaluations(installed);
    BBObservePlatypusLoader(installed);
    BBObserveBufferedMediaTime(installed);
    BBObserveTrackBuffer(installed);
    installedObservers = [installed copy];
}

NSString *BBPolicyStatus(void) {
    @synchronized ([NSUserDefaults class]) {
        return BBLastPolicy ?: (BBHookInstalled ? @"Waiting for a playback policy" : @"Playback hook unavailable");
    }
}

static NSString *BBTargetText(int64_t ms) {
    return ms < 0 ? @"absent" : [NSString stringWithFormat:@"%lld ms", (long long)ms];
}

static int BBReadVarint(const uint8_t *p, size_t avail, uint64_t *value, size_t *consumed) {
    uint64_t result = 0;
    size_t i = 0;
    for (; i < avail && i < 10; i++) {
        uint8_t byte = p[i];
        if (i == 9 && byte > 1) return 0;
        result |= (uint64_t)(byte & 0x7F) << (7 * i);
        if (!(byte & 0x80)) {
            *value = result;
            *consumed = i + 1;
            return 1;
        }
    }
    return 0;
}

/* Split one UMP part into type + payload. */
static int BBPartSplit(NSData *part, uint64_t *typeOut,
                       const uint8_t **payloadOut, size_t *payloadLenOut) {
    const uint8_t *bytes = part.bytes;
    size_t len = part.length;
    uint64_t type = 0, size = 0;
    size_t n = bb_ump_read_int(bytes, len, &type);
    if (n == 0) return 0;
    size_t m = bb_ump_read_int(bytes + n, len - n, &size);
    if (m == 0) return 0;
    if (size > len - n - m) return 0;
    *typeOut = type;
    *payloadOut = bytes + n + m;
    *payloadLenOut = (size_t)size;
    return 1;
}

/* Fields 1/2 (target audio/video readahead ms) of a NextRequestPolicy
 * payload; -1 when a field is absent or the message is unparseable. */
static void BBPolicyTargets(const uint8_t *p, size_t len,
                            int64_t *audioMs, int64_t *videoMs) {
    *audioMs = -1;
    *videoMs = -1;
    size_t pos = 0;
    while (pos < len) {
        uint64_t tag = 0, value = 0;
        size_t used = 0;
        if (!BBReadVarint(p + pos, len - pos, &tag, &used)) return;
        pos += used;
        uint32_t field = (uint32_t)(tag >> 3);
        uint32_t wire = (uint32_t)(tag & 7);
        if (wire == 0) {
            if (!BBReadVarint(p + pos, len - pos, &value, &used)) return;
            pos += used;
            if (field == 1) *audioMs = (int64_t)value;
            else if (field == 2) *videoMs = (int64_t)value;
        } else if (wire == 1) {
            if (len - pos < 8) return;
            pos += 8;
        } else if (wire == 2) {
            uint64_t sz = 0;
            if (!BBReadVarint(p + pos, len - pos, &sz, &used)) return;
            pos += used;
            if (sz > len - pos) return;
            pos += (size_t)sz;
        } else if (wire == 5) {
            if (len - pos < 4) return;
            pos += 4;
        } else {
            return;
        }
    }
}

// Preserve dispatch_data semantics for the native consumer of these callbacks.
static id BBDispatchBytes(NSData *data) {
    return dispatch_data_create(data.bytes, data.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
}

static NSData *BBProcessPart(NSData *part) {
    uint64_t type;
    const uint8_t *payload;
    size_t length;
    if (!BBPartSplit(part, &type, &payload, &length) || (type != 35 && type != 20)) return part;
    NSData *output = BBProcessUMPChunk(part);
    if (type == 35) {
        int64_t beforeA, beforeV, afterA, afterV;
        BBPolicyTargets(payload, length, &beforeA, &beforeV);
        if (BBPartSplit(output, &type, &payload, &length)) {
            BBPolicyTargets(payload, length, &afterA, &afterV);
            NSString *audio = [NSString stringWithFormat:@"Audio %@ → %@", BBTargetText(beforeA), BBTargetText(afterA)];
            NSString *video = [NSString stringWithFormat:@"Video %@ → %@", BBTargetText(beforeV), BBTargetText(afterV)];
            @synchronized ([NSUserDefaults class]) {
                BBLastPolicy = [NSString stringWithFormat:@"%@\n%@", audio, video];
            }
            BBRecord([NSString stringWithFormat:@"UMP policy | %@ | %@", audio, video]);
        }
    }
    return output;
}

static void BBHookedDidReceiveData(id self, SEL cmd, id arg) {
    @synchronized ([NSDate class]) {
        if (collecting) receiveCalls++;
    }
    NSUInteger partsInCall = 0, policiesInCall = 0;
    void (*receive)(id, SEL, id) = (void (*)(id, SEL, id))BBOrigDidReceiveData;
    @synchronized (self) {
        NSData *tail = objc_getAssociatedObject(self, &BBAssocPendingKey);
        if ((id)tail == NSNull.null) { receive(self, cmd, arg); return; }
        id forward = nil;
        @try {
            if (![arg isKindOfClass:NSData.class]) {
                // Fall back for the rest of this response if delivery format changes.
                @throw [NSException exceptionWithName:@"BBUnexpectedData" reason:nil userInfo:nil];
            }
            NSData *input = arg;
            if (tail) {
                NSMutableData *joined = [tail mutableCopy];
                [joined appendData:input];
                input = joined;
            }
            NSMutableData *out = nil;
            NSUInteger offset = 0, copied = 0;
            const uint8_t *bytes = input.bytes;
            while (offset < input.length) {
                size_t size = bb_ump_part_total_length(bytes + offset, input.length - offset);
                if (!size) break;
                partsInCall++;
                if (bytes[offset] == 35) policiesInCall++;
                if (bytes[offset] == 20 || bytes[offset] == 35) {
                    NSData *part = [input subdataWithRange:NSMakeRange(offset, size)];
                    NSData *result = BBProcessPart(part);
                    if (![part isEqualToData:result]) {
                        if (!out) out = [NSMutableData data];
                        [out appendBytes:bytes + copied length:offset - copied];
                        [out appendData:result];
                        copied = offset + size;
                    }
                }
                offset += size;
            }
            NSData *nextTail = nil;
            NSUInteger remaining = input.length - offset;
            BOOL bypass = remaining > 4 * 1024 * 1024;
            if (bypass) offset = input.length;
            else if (remaining) nextTail = [input subdataWithRange:NSMakeRange(offset, remaining)];
            if (out) {
                [out appendBytes:bytes + copied length:offset - copied];
                forward = BBDispatchBytes(out);
            } else if (!tail && offset == input.length) forward = arg;
            else if (offset) forward = BBDispatchBytes([input subdataWithRange:NSMakeRange(0, offset)]);
            objc_setAssociatedObject(self, &BBAssocPendingKey, bypass ? (id)NSNull.null : nextTail,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } @catch (NSException *e) {
            objc_setAssociatedObject(self, &BBAssocPendingKey, NSNull.null, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (tail.length) receive(self, cmd, BBDispatchBytes(tail));
            forward = arg;
        }
        @synchronized ([NSDate class]) {
            if (collecting) {
                completeParts += partsInCall;
                policyParts += policiesInCall;
            }
        }
        if (forward) receive(self, cmd, forward);
    }
}

static void BBHookedDidCompleteWithError(id self, SEL cmd, id error) {
    @synchronized (self) {
        NSData *rest = objc_getAssociatedObject(self, &BBAssocPendingKey);
        objc_setAssociatedObject(self, &BBAssocPendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if ((id)rest != NSNull.null && rest.length)
            ((void (*)(id, SEL, id))BBOrigDidReceiveData)(self, @selector(didReceiveData:), BBDispatchBytes(rest));
        ((void (*)(id, SEL, id))BBOrigDidCompleteWithError)(self, cmd, error);
    }
}

static BOOL BBMatchesCallback(Method method) {
    if (!method) return NO;
    NSMethodSignature *sig = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    return sig.numberOfArguments == 3 && !strcmp(sig.methodReturnType, "v") &&
           !strcmp([sig getArgumentTypeAtIndex:2], "@");
}

static void BBInstallHooks(void) {
    Class cls = NSClassFromString(@"MLOnesieUMPController");
    Method receive = class_getInstanceMethod(cls, @selector(didReceiveData:));
    Method finish = class_getInstanceMethod(cls, @selector(didCompleteWithError:));
    if (!BBMatchesCallback(receive) || !BBMatchesCallback(finish)) return;
    BBOrigDidCompleteWithError = method_setImplementation(finish, (IMP)BBHookedDidCompleteWithError);
    BBOrigDidReceiveData = method_setImplementation(receive, (IMP)BBHookedDidReceiveData);
    BBHookInstalled = YES;
}

extern void BBInstallSettings(void);

%ctor {
    NSLog(@"[BufferBuddy] ctor running");
    BBInstallSettings();
    BBRegisterDefaults();
    if ([[NSUserDefaults standardUserDefaults] boolForKey:BBProbeEnabledKey]) {
        /* Class enumeration can take a moment; keep it off the launch path. */
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
            BBProbeDump();
        });
    }
    BBInstallHooks();
    BBObserveReadahead();
}
