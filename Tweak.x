/*
 * Tweak.x — BufferBuddy 0.1.0
 *
 * STATUS: probe + engine only. No production hook is installed yet: the
 * interception point where the iOS YouTube app hands UMP chunks to its
 * native SABR player has not been identified. See docs/PROBE.md.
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
 * the floor + byte cap reach the engine).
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
    NSString *lower = [name lowercaseString];
    return [lower containsString:@"sabr"] ||
           [lower containsString:@"ump"] ||
           [lower containsString:@"ustream"] ||
           [lower containsString:@"abr"];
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
                [report appendFormat:@"  - %@\n",
                    NSStringFromSelector(method_getName(methods[m]))];
            }
            free(methods);
            Method *classMethods = class_copyMethodList(object_getClass(classes[i]), &methodCount);
            for (unsigned int m = 0; m < methodCount && m < 200; m++) {
                [report appendFormat:@"  + %@\n",
                    NSStringFromSelector(method_getName(classMethods[m]))];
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
/* Hook installation — TODO pending the probe (docs/PROBE.md).        */
/* Candidate interception points, in order of preference:            */
/*  1. The native UMP chunk callback that Morphe hooks on Android     */
/*     (the "native callbacks of a SABR media request" in            */
/*     SabrReadaheadLimit::onRequest) — the iOS equivalent is what    */
/*     the probe is looking for.                                      */
/*  2. A protobuf-object setter for the parsed NextRequestPolicy.     */
/*  3. The network layer that delivers SABR responses, if it hands    */
/*     the player complete UMP buffers.                               */
/* Until one is confirmed, installing a guessed hook would risk       */
/* breaking playback, so this function installs nothing.              */
/* ------------------------------------------------------------------ */

static void BBInstallHooks(void) {
    NSLog(@"[BufferBuddy] loaded (engine v0.1, hooks pending probe — see docs/PROBE.md)");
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
