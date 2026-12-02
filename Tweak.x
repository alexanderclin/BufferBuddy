/*
 * Tweak.x — BufferBuddy 0.3.0
 *
 * STATUS: production hook installed (0.3). The probe identified the
 * interception point: MLOnesieUMPController -didReceiveData: hands the
 * native SABR player whole UMP parts (see docs/PROBE.md).
 * 0.1 probe (YouTube 21.02.3, iOS 27.2.1) found MLOnesieUMPController
 * -didReceiveData: and MLABRPolicy -onNextRequestPolicy: as candidates.
 * 0.2 adds log-only runtime observation of both (probe2.txt) to confirm
 * what objects they actually receive, using pure ObjC runtime swaps —
 * still no CydiaSubstrate link, still no mutation of playback data.
 * 0.3 (probe2.txt confirmed OS_dispatch_data UMP parts, type 35 with
 * 60 s targets): the production hook — per-controller reassembly +
 * engine rewrite on didReceiveData:, flush on didCompleteWithError:.
 *
 * What IS implemented:
 *  - BBPolicyEngine (BBPolicyEngine.c): the full UMP/NextRequestPolicy
 *    rewrite, host-tested (see tests/). BBProcessUMPChunk() below is the
 *    integration seam: hand it a chunk, get the rewritten chunk back.
 *  - BBProbe: dumps the ObjC classes/methods that look SABR/UMP-related
 *    to Documents/BufferBuddy/probe.txt so the hook can be found from a
 *    real device instead of guessed from the outside.
 *
 * When the probe identifies the chunk handler, the work is: hook it,
 * call BBProcessUMPChunk() on each chunk before the original code reads
 * it, and wire the quality/scope preferences (currently read but only
 * the floor + byte cap reach the engine). Done in 0.3 for the floor +
 * byte cap; quality/scope/Wi-Fi gating remain preference-layer TODOs.
 */

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/lock.h>

#import "BBPolicyEngine.h"

/* ------------------------------------------------------------------ */
/* Preferences (NSUserDefaults, keys shared with prefs/Root.plist)    */
/* ------------------------------------------------------------------ */

static NSString *const BBEnabledKey = @"BBEnabled";
static NSString *const BBTargetSecondsKey = @"BBTargetSeconds";
static NSString *const BBMemoryCapMBKey = @"BBMemoryCapMB";
static NSString *const BBProbeEnabledKey = @"BBProbeEnabled";

static void BBRegisterDefaults(void) {
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{
        BBEnabledKey: @YES,
        BBTargetSecondsKey: @300,
        BBMemoryCapMBKey: @0, /* 0 = Auto (100 MiB) */
        BBProbeEnabledKey: @YES,
    }];
}

static bb_settings_t BBSettingsFromPrefs(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    bb_settings_t settings;
    memset(&settings, 0, sizeof(settings));
    settings.enabled = [defaults boolForKey:BBEnabledKey];
    settings.target_ms = (int64_t)[defaults integerForKey:BBTargetSecondsKey] * 1000;
    if (settings.target_ms <= 0) settings.target_ms = 300000;
    NSInteger capMB = [defaults integerForKey:BBMemoryCapMBKey];
    settings.cap_bytes = capMB > 0 ? capMB * 1024 * 1024 : 0;
    return settings;
}

/* ------------------------------------------------------------------ */
/* Integration seam: one UMP chunk in, one UMP chunk out.             */
/* The future hook calls this on every SABR response chunk before    */
/* the original implementation reads it. Thread-safe.                  */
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

/* Visible load confirmation (0.1.1 diagnostic): if the dylib loads at
 * all, the user sees this alert — no log tooling needed to tell "loaded"
 * apart from "probe write failed". Never crashes the host app. */
static void BBShowLoadedAlert(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            UIWindow *window = nil;
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    if (w.isKeyWindow) { window = w; break; }
                }
                if (window) break;
            }
            if (!window) return;
            UIViewController *vc = window.rootViewController;
            while (vc.presentedViewController) vc = vc.presentedViewController;
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"BufferBuddy loaded"
                                 message:@"Probe file: Documents/BufferBuddy/probe.txt in this app's data folder (LiveContainer: Open Data Folder)."
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                                                      style:UIAlertActionStyleDefault
                                                    handler:nil]];
            [vc presentViewController:alert animated:YES completion:nil];
        } @catch (NSException *e) {
            NSLog(@"[BufferBuddy] alert failed: %@", e);
        }
    });
}

/* ------------------------------------------------------------------ */
/* v0.2 observation hooks (log-only, no mutation, pure ObjC runtime — */
/* no CydiaSubstrate link, so the dylib keeps loading as 0.1 did).    */
/* Answers the two questions probe.txt could not: what object does    */
/* didReceiveData: actually receive (raw UMP bytes?), and what class  */
/* is the argument to onNextRequestPolicy: (mutable policy object?).  */
/* Only the first 3 invocations of each are logged; everything is     */
/* forwarded to the original implementation unmodified.              */
/* ------------------------------------------------------------------ */

static os_unfair_lock BBProbe2Lock = OS_UNFAIR_LOCK_INIT;

static void BBAppendProbe2(NSString *line) {
    os_unfair_lock_lock(&BBProbe2Lock);
    @autoreleasepool {
        NSString *dir = [NSHomeDirectory()
            stringByAppendingPathComponent:@"Documents/BufferBuddy"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES
                                                   attributes:nil error:nil];
        NSString *path = [dir stringByAppendingPathComponent:@"probe2.txt"];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
        } else {
            [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
    }
    os_unfair_lock_unlock(&BBProbe2Lock);
}

/* ------------------------------------------------------------------ */
/* v0.3 production hook: MLOnesieUMPController -didReceiveData:.     */
/* Chunks arrive as OS_dispatch_data (an NSData subclass) carrying   */
/* whole UMP parts, but a part may straddle two calls, so bytes are   */
/* accumulated per controller instance and only complete parts are   */
/* forwarded — a split part is held, never passed through unrewritten */
/* (the engine would otherwise copy it verbatim and lose the rewrite).*/
/* Incomplete tails flush verbatim on didCompleteWithError:. Any      */
/* exception anywhere forwards the original chunk untouched.         */
/* ------------------------------------------------------------------ */

static const char BBAssocPendingKey;

static IMP BBOrigDidReceiveData = NULL;
static IMP BBOrigDidCompleteWithError = NULL;
static int BBHookChunkCount = 0;
static int BBHookRewriteCount = 0;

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

static void BBHookedDidReceiveData(id self, SEL _cmd, id arg) {
    NSData *forward = nil;
    BOOL forwardOriginal = NO;
    NSMutableData *pending = nil;
    NSUInteger pendingBefore = 0;
    @try {
        if ([arg isKindOfClass:[NSData class]]) {
            if (BBHookChunkCount < 3) {
                BBHookChunkCount++;
                NSData *d = (NSData *)arg;
                NSMutableString *line = [NSMutableString stringWithFormat:
                    @"didReceiveData #%d class=%@ ", BBHookChunkCount,
                    NSStringFromClass([arg class])];
                const uint8_t *bytes = d.bytes;
                NSUInteger n = d.length < 16 ? d.length : 16;
                [line appendFormat:@"length=%lu firstBytes=", (unsigned long)d.length];
                for (NSUInteger i = 0; i < n; i++) [line appendFormat:@"%02x", bytes[i]];
                [line appendString:@"\n"];
                BBAppendProbe2(line);
            }
            pending = objc_getAssociatedObject(self, &BBAssocPendingKey);
            if (!pending) {
                pending = [NSMutableData data];
                objc_setAssociatedObject(self, &BBAssocPendingKey, pending,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            @synchronized (pending) {
                pendingBefore = pending.length;
                [pending appendData:(NSData *)arg];
                NSMutableData *out = [NSMutableData data];
                while (pending.length > 0) {
                    size_t total = bb_ump_part_total_length(pending.bytes, pending.length);
                    if (total == 0) break;
                    NSData *part = [NSData dataWithBytes:pending.bytes length:total];
                    uint64_t ptype = 0;
                    const uint8_t *pp = NULL;
                    size_t plen = 0;
                    BOOL isPolicy = BBPartSplit(part, &ptype, &pp, &plen) && ptype == 35;
                    int64_t beforeA = -1, beforeV = -1;
                    if (isPolicy) BBPolicyTargets(pp, plen, &beforeA, &beforeV);
                    NSData *rewritten = BBProcessUMPChunk(part);
                    if (isPolicy && BBHookRewriteCount < 5) {
                        BBHookRewriteCount++;
                        int64_t afterA = -1, afterV = -1;
                        uint64_t ptype2 = 0;
                        const uint8_t *pp2 = NULL;
                        size_t plen2 = 0;
                        if (BBPartSplit(rewritten, &ptype2, &pp2, &plen2) && ptype2 == 35)
                            BBPolicyTargets(pp2, plen2, &afterA, &afterV);
                        BBAppendProbe2([NSString stringWithFormat:
                            @"rewrite #%d audio %lld->%lld video %lld->%lld\n",
                            BBHookRewriteCount,
                            (long long)beforeA, (long long)afterA,
                            (long long)beforeV, (long long)afterV]);
                    }
                    [out appendData:rewritten];
                    [pending replaceBytesInRange:NSMakeRange(0, total)
                                        withBytes:NULL length:0];
                }
                forward = out;
            }
        } else {
            forwardOriginal = YES;
        }
    } @catch (NSException *e) {
        NSLog(@"[BufferBuddy] hook failed: %@ — forwarding original", e);
        if (pending) {
            @try { [pending setLength:pendingBefore]; } @catch (NSException *e2) {}
        }
        forwardOriginal = YES;
    }
    if (forwardOriginal) {
        ((void (*)(id, SEL, id))BBOrigDidReceiveData)(self, _cmd, arg);
    } else if (forward && forward.length > 0) {
        ((void (*)(id, SEL, id))BBOrigDidReceiveData)(self, _cmd, forward);
    }
    /* Empty forward means every byte is held as an incomplete part; it
     * goes out with the next chunk, or verbatim on completion. */
}

static void BBHookedDidCompleteWithError(id self, SEL _cmd, id arg) {
    @try {
        NSMutableData *pending = objc_getAssociatedObject(self, &BBAssocPendingKey);
        if (pending.length > 0) {
            NSData *rest = [pending copy];
            [pending setLength:0];
            ((void (*)(id, SEL, id))BBOrigDidReceiveData)(self, _cmd, rest);
        }
    } @catch (NSException *e) {
        NSLog(@"[BufferBuddy] flush failed: %@", e);
    }
    ((void (*)(id, SEL, id))BBOrigDidCompleteWithError)(self, _cmd, arg);
}

static IMP BBOrigOnNextRequestPolicy = NULL;
static int BBObsPolicyCount = 0;

static void BBLogOnNextRequestPolicy(id self, SEL _cmd, id arg) {
    @try {
        if (BBObsPolicyCount < 3) {
            BBObsPolicyCount++;
            NSMutableString *line = [NSMutableString stringWithFormat:
                @"onNextRequestPolicy #%d class=%@ methods:\n", BBObsPolicyCount,
                NSStringFromClass([arg class])];
            unsigned int mc = 0;
            Method *methods = class_copyMethodList([arg class], &mc);
            for (unsigned int i = 0; i < mc && i < 200; i++) {
                [line appendFormat:@"  - %@ [%s]\n",
                    NSStringFromSelector(method_getName(methods[i])),
                    method_getTypeEncoding(methods[i]) ?: "?"];
            }
            free(methods);
            BBAppendProbe2(line);
        }
    } @catch (NSException *e) {
        NSLog(@"[BufferBuddy] onNextRequestPolicy log failed: %@", e);
    }
    ((void (*)(id, SEL, id))BBOrigOnNextRequestPolicy)(self, _cmd, arg);
}

/* Encoding must be: void return, object self, SEL, one object argument
 * (e.g. "v24@0:8@16" with frame offsets). Anything else: do not hook. */
static BOOL BBEncodingIsVoidObjectArg(const char *enc) {
    if (!enc || enc[0] != 'v') return NO;
    const char *p = enc + 1;
    while (*p >= '0' && *p <= '9') p++;
    if (*p != '@') return NO;
    p++;
    while (*p >= '0' && *p <= '9') p++;
    if (*p != ':') return NO;
    p++;
    while (*p >= '0' && *p <= '9') p++;
    return *p == '@';
}

static void BBInstallProductionHooks(void) {
    Class umpCtl = NSClassFromString(@"MLOnesieUMPController");
    if (umpCtl) {
        Method m = class_getInstanceMethod(umpCtl, @selector(didReceiveData:));
        if (m && BBEncodingIsVoidObjectArg(method_getTypeEncoding(m))) {
            BBOrigDidReceiveData = method_setImplementation(m, (IMP)BBHookedDidReceiveData);
            BBAppendProbe2(@"install didReceiveData: production hook installed\n");
        } else {
            BBAppendProbe2([NSString stringWithFormat:
                @"install didReceiveData: SKIPPED encoding=%s\n",
                m ? method_getTypeEncoding(m) : "(no method)"]);
        }
        Method mc = class_getInstanceMethod(umpCtl, @selector(didCompleteWithError:));
        if (mc && BBEncodingIsVoidObjectArg(method_getTypeEncoding(mc))) {
            BBOrigDidCompleteWithError = method_setImplementation(mc, (IMP)BBHookedDidCompleteWithError);
            BBAppendProbe2(@"install didCompleteWithError: flush hook installed\n");
        } else {
            BBAppendProbe2([NSString stringWithFormat:
                @"install didCompleteWithError: SKIPPED encoding=%s\n",
                mc ? method_getTypeEncoding(mc) : "(no method)"]);
        }
    } else {
        BBAppendProbe2(@"install didReceiveData: MLOnesieUMPController class not found\n");
    }
    Class policy = NSClassFromString(@"MLABRPolicy");
    if (policy) {
        Method m = class_getInstanceMethod(policy, @selector(onNextRequestPolicy:));
        if (m && BBEncodingIsVoidObjectArg(method_getTypeEncoding(m))) {
            BBOrigOnNextRequestPolicy = method_setImplementation(m, (IMP)BBLogOnNextRequestPolicy);
            BBAppendProbe2(@"install onNextRequestPolicy: observation installed\n");
        } else {
            BBAppendProbe2([NSString stringWithFormat:
                @"install onNextRequestPolicy: SKIPPED encoding=%s\n",
                m ? method_getTypeEncoding(m) : "(no method)"]);
        }
    } else {
        BBAppendProbe2(@"install onNextRequestPolicy: MLABRPolicy class not found\n");
    }
}

/* ------------------------------------------------------------------ */
/* Hook installation (v0.3): the probe confirmed the interception    */
/* point — MLOnesieUMPController -didReceiveData: receives whole UMP  */
/* parts, including NextRequestPolicy (type 35) with 60 s targets.    */
/* The production hook above rewrites those targets to the floor;    */
/* onNextRequestPolicy: stays log-only observation.                   */
/* ------------------------------------------------------------------ */

static void BBInstallHooks(void) {
    NSLog(@"[BufferBuddy] loaded (engine v0.3, production hook on didReceiveData:)");
    BBInstallProductionHooks();
}

%ctor {
    NSLog(@"[BufferBuddy] ctor running");
    BBShowLoadedAlert();
    BBRegisterDefaults();
    if ([[NSUserDefaults standardUserDefaults] boolForKey:BBProbeEnabledKey]) {
        /* Class enumeration can take a moment; keep it off the launch path. */
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
            BBProbeDump();
        });
    }
    BBInstallHooks();
}
