//
//  AVFoundationHooks.m
//  LiveContainer
//
//  Block camera / microphone for guest apps at runtime when the Dock
//  toggles are OFF. DEFAULT (enabled): everything transparent, original
//  behavior untouched. DISABLED: deny at every possible entry point so
//  no AVCaptureSession can be configured or started.
//
//  STATE SYNC: Dock UI runs in the main process but guest apps may run
//  in LiveProcess extension (SEPARATE PROCESS). A plain global BOOL does
//  NOT cross process boundaries. We use App Group NSUserDefaults
//  (lcSharedDefaults) as the single source of truth, with an in-memory
//  cache updated on every hook call (cheap, since AVFoundation APIs
//  aren't called per-frame).
//
//  Hook implementation: object_getClass + class_replaceMethod + STRONG
//  TYPES — the approach proven to keep ENABLED state working. NO
//  method_setImplementation, NO void* opaque signatures.
//

#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import "LCSharedUtils.h"

// App Group UserDefaults keys — match reference project exactly
static NSString *const kLCameraDisabledKey = @"LCVirtualCameraDisabled";
static NSString *const kLCMicDisabledKey    = @"LCVirtualMicDisabled";

// In-memory cache — updated EVERY hook call via refreshFlags()
static BOOL gLCameraDisabled = NO;
static BOOL gLMicDisabled    = NO;

// Cached App Group UserDefaults — created ONCE, shared by all readers/writers
static NSUserDefaults *gSharedDefaults = nil;

static inline NSUserDefaults *LCSharedDefaults(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName:LCSharedUtils.appGroupID];
    });
    return gSharedDefaults;
}

// ---------------------------------------------------------------------------
// Cross-process sync: read from App Group UserDefaults on every hook call.
// This is the reference project's approach — it works because Dock writes
// to the same App Group suite name that every process reads from.
// ---------------------------------------------------------------------------
static void LCRefreshAVFlags(void) {
    NSUserDefaults *d = LCSharedDefaults();
    BOOL newMicDisabled = [d boolForKey:kLCMicDisabledKey];
    gLCameraDisabled = [d boolForKey:kLCameraDisabledKey];

    // Mic just got disabled in THIS process — proactively deactivate any
    // already-active AVAudioSession. This is the only way to turn off the
    // Control Center mic indicator that lit up while mic was ON.
    //
    // Covers both processes: main app AND LiveProcess extension — each
    // process catches this transition independently when its hooks fire.
    if (!gLMicDisabled && newMicDisabled) {
        NSError *err = nil;
        [[AVAudioSession sharedInstance] setActive:NO error:&err];
    }
    gLMicDisabled = newMicDisabled;
}

// ---------------------------------------------------------------------------
// C setters — called from Swift via Bridging Header. Writes to App Group
// UserDefaults so ALL processes (main + LiveProcess extension) see it.
// ---------------------------------------------------------------------------
void LCSetCameraEnabled(BOOL enabled) {
    NSUserDefaults *d = LCSharedDefaults();
    [d setBool:!enabled forKey:kLCameraDisabledKey];
    [d synchronize];
    gLCameraDisabled = !enabled;
}
void LCSetMicrophoneEnabled(BOOL enabled) {
    NSUserDefaults *d = LCSharedDefaults();
    [d setBool:!enabled forKey:kLCMicDisabledKey];
    [d synchronize];
    gLMicDisabled = !enabled;

    // CRITICAL: if the guest app already has an AVAudioSession active
    // (mic was ON when app started), just intercepting future setActive:YES
    // won't turn off the Control Center indicator. We MUST deactivate the
    // session NOW so the indicator goes dark immediately.
    if (!enabled) {
        NSError *err = nil;
        [[AVAudioSession sharedInstance] setActive:NO error:&err];
    }
}

// ---------------------------------------------------------------------------
// Original implementations
// ---------------------------------------------------------------------------
static AVAuthorizationStatus (*orig_authStatus)(id, SEL, NSString *);
static void (*orig_requestAccess)(id, SEL, NSString *, void(^)(BOOL));
static AVCaptureDevice *(*orig_defaultDevice)(id, SEL, NSString *);
static NSArray<AVCaptureDevice *> *(*orig_devicesWithMedia)(id, SEL, NSString *);
// Hook #5 signature matches Apple exactly:
//   deviceType   = AVCaptureDeviceType (NSString *const, iOS 13+ string enum)
//   position     = AVCaptureDevicePosition (NS_ENUM(NSInteger))
//   videoQuality = AVCaptureDeviceVideoQuality (NS_ENUM(NSInteger))
static AVCaptureDevice *(*orig_defaultDeviceWithType)(id, SEL, NSString *, NSInteger, NSInteger);
static AVCaptureDeviceInput *(*orig_deviceInputInit)(id, SEL, AVCaptureDevice *, NSError **);

// AVAudioSession hooks — block audio session activation when mic disabled.
// This prevents the Control Center "microphone in use" indicator from
// lighting up even when all AVCaptureDevice paths are already blocked.
static BOOL (*orig_setActive)(id, SEL, BOOL, NSError **);
static BOOL (*orig_setCategory)(id, SEL, NSString *, NSString *, NSUInteger, NSError **);

// ---------------------------------------------------------------------------
// Helpers — call LCRefreshAVFlags() on entry so cross-process state
// is always up-to-date before we check anything.
// ---------------------------------------------------------------------------
static inline BOOL LCIsVideo(NSString *mt) { return [mt isEqualToString:AVMediaTypeVideo]; }
static inline BOOL LCIsAudio(NSString *mt) { return [mt isEqualToString:AVMediaTypeAudio]; }

// ---------------------------------------------------------------------------
// Hook #1: +[AVCaptureDevice authorizationStatusForMediaType:]
// ---------------------------------------------------------------------------
static AVAuthorizationStatus hook_authStatus(id self, SEL _cmd, NSString *mediaType) {
    LCRefreshAVFlags();
    if ((LCIsVideo(mediaType) && gLCameraDisabled) ||
        (LCIsAudio(mediaType) && gLMicDisabled)) return AVAuthorizationStatusDenied;
    return orig_authStatus(self, _cmd, mediaType);
}

// ---------------------------------------------------------------------------
// Hook #2: +[AVCaptureDevice requestAccessForMediaType:completionHandler:]
// ---------------------------------------------------------------------------
static void hook_requestAccess(id self, SEL _cmd, NSString *mediaType, void(^handler)(BOOL)) {
    LCRefreshAVFlags();
    if ((LCIsVideo(mediaType) && gLCameraDisabled) ||
        (LCIsAudio(mediaType) && gLMicDisabled)) {
        if (handler) handler(NO);
        return;
    }
    orig_requestAccess(self, _cmd, mediaType, handler);
}

// ---------------------------------------------------------------------------
// Hook #3: +[AVCaptureDevice defaultDeviceWithMediaType:]
// ---------------------------------------------------------------------------
static AVCaptureDevice *hook_defaultDevice(id self, SEL _cmd, NSString *mediaType) {
    LCRefreshAVFlags();
    if ((LCIsVideo(mediaType) && gLCameraDisabled) ||
        (LCIsAudio(mediaType) && gLMicDisabled)) return nil;
    return orig_defaultDevice(self, _cmd, mediaType);
}

// ---------------------------------------------------------------------------
// Hook #4: +[AVCaptureDevice devicesWithMediaType:]  (PLURAL enumerate)
// ---------------------------------------------------------------------------
static NSArray<AVCaptureDevice *> *hook_devicesWithMedia(id self, SEL _cmd, NSString *mediaType) {
    LCRefreshAVFlags();
    if ((LCIsVideo(mediaType) && gLCameraDisabled) ||
        (LCIsAudio(mediaType) && gLMicDisabled)) return @[];
    return orig_devicesWithMedia(self, _cmd, mediaType);
}

// ---------------------------------------------------------------------------
// Hook #5: +[AVCaptureDevice defaultDeviceWithDeviceType:position:videoQuality:]
// ---------------------------------------------------------------------------
static AVCaptureDevice *hook_defaultDeviceWithType(id self, SEL _cmd, NSString *deviceType, NSInteger position, NSInteger videoQuality) {
    LCRefreshAVFlags();
    if (gLCameraDisabled) return nil;
    if (orig_defaultDeviceWithType) return orig_defaultDeviceWithType(self, _cmd, deviceType, position, videoQuality);
    // hook not installed on this iOS — fall through to defaultDeviceWithMediaType:
    return nil;
}

// ---------------------------------------------------------------------------
// Hook #6: -[AVCaptureDeviceInput initWithDevice:error:]
// ---------------------------------------------------------------------------
static AVCaptureDeviceInput *hook_deviceInputInit(id self, SEL _cmd, AVCaptureDevice *device, NSError **errorOut) {
    LCRefreshAVFlags();
    if (device && [device respondsToSelector:@selector(hasMediaType:)]) {
        BOOL blocked = (gLCameraDisabled && [device hasMediaType:AVMediaTypeVideo]) ||
                       (gLMicDisabled    && [device hasMediaType:AVMediaTypeAudio]);
        if (blocked) {
            if (errorOut) *errorOut = [NSError errorWithDomain:@"LiveContainer.AVFoundation"
                                                          code:-1
                                                      userInfo:@{NSLocalizedDescriptionKey: @"Camera or microphone disabled by LiveContainer"}];
            return nil;
        }
    }
    return orig_deviceInputInit(self, _cmd, device, errorOut);
}

// ---------------------------------------------------------------------------
// Shared helper: YES = AVAudioSession category can capture from the mic.
// Used by BOTH hook #7 (setActive) and hook #8 (setCategory).
// Keep in sync with Apple's docs — when iOS adds a new record-capable category,
// add it here too. Pure-playback categories always return NO.
// ---------------------------------------------------------------------------
static inline BOOL LCCategoryNeedsMicrophone(NSString *category) {
    if (category.length == 0) return NO;
    return [category isEqualToString:AVAudioSessionCategoryRecord]          // 2.0
        || [category isEqualToString:AVAudioSessionCategoryPlayAndRecord]   // 2.0
        || [category isEqualToString:AVAudioSessionCategoryMultiRoute]       // 6.0
        || [category isEqualToString:@"AVAudioSessionCategoryVoiceChat"]    // 7.0 — VoIP (const removed iOS 17+ SDK)
        || [category isEqualToString:@"AVAudioSessionCategoryVideoChat"]     // 10.0 — FaceTime (const removed iOS 17+ SDK)
        || [category isEqualToString:@"AVAudioSessionCategoryMeasurement"];  // 6.0 — audio analysis (const removed iOS 17+ SDK)
}

// ---------------------------------------------------------------------------
// Hook #7: -[AVAudioSession setActive:error:]
// Block session activation when mic disabled — but ONLY if the current
// session category actually needs the mic. If the app is using a pure-
// playback category (.playback, .ambient, .soloAmbient) we MUST let
// setActive:YES through or music/video playback breaks.
// ---------------------------------------------------------------------------
static BOOL hook_setActive(id self, SEL _cmd, BOOL active, NSError **errorOut) {
    LCRefreshAVFlags();
    if (active && gLMicDisabled) {
        NSString *currentCategory = [AVAudioSession sharedInstance].category;
        if (LCCategoryNeedsMicrophone(currentCategory)) {
            if (errorOut) *errorOut = [NSError errorWithDomain:@"LiveContainer.AVFoundation"
                                                          code:-1
                                                      userInfo:@{NSLocalizedDescriptionKey: @"Microphone disabled by LiveContainer"}];
            return NO;
        }
    }
    return orig_setActive(self, _cmd, active, errorOut);
}

// ---------------------------------------------------------------------------
// Hook #8: -[AVAudioSession setCategory:mode:options:error:]
// Block ALL record-capable categories when mic disabled — prevents apps from
// silently switching to a record-capable category after we denied setActive.
// Pure-playback categories (.playback, .ambient, .soloAmbient) pass through
// regardless of mic state — music/video playback must never break.
// ---------------------------------------------------------------------------
static BOOL hook_setCategory(id self, SEL _cmd, NSString *category, NSString *mode, NSUInteger options, NSError **errorOut) {
    LCRefreshAVFlags();
    if (gLMicDisabled && LCCategoryNeedsMicrophone(category)) {
        if (errorOut) *errorOut = [NSError errorWithDomain:@"LiveContainer.AVFoundation"
                                                      code:-1
                                                  userInfo:@{NSLocalizedDescriptionKey: @"Microphone disabled by LiveContainer"}];
        return NO;
    }
    return orig_setCategory(self, _cmd, category, mode, options, errorOut);
}

// ---------------------------------------------------------------------------
// Public init — object_getClass(meta) + class_replaceMethod
// ---------------------------------------------------------------------------
void AVFoundationGuestHooksInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];

        Class meta = object_getClass([AVCaptureDevice class]);
        if (!meta) return;

        // 1. +authorizationStatusForMediaType:
        {
            Method m = class_getInstanceMethod(meta, @selector(authorizationStatusForMediaType:));
            if (m) {
                orig_authStatus = (AVAuthorizationStatus (*)(id, SEL, NSString *))method_getImplementation(m);
                class_replaceMethod(meta, @selector(authorizationStatusForMediaType:),
                    (IMP)hook_authStatus, method_getTypeEncoding(m));
            }
        }

        // 2. +requestAccessForMediaType:completionHandler:
        {
            Method m = class_getInstanceMethod(meta, @selector(requestAccessForMediaType:completionHandler:));
            if (m) {
                orig_requestAccess = (void (*)(id, SEL, NSString *, void(^)(BOOL)))method_getImplementation(m);
                class_replaceMethod(meta, @selector(requestAccessForMediaType:completionHandler:),
                    (IMP)hook_requestAccess, method_getTypeEncoding(m));
            }
        }

        // 3. +defaultDeviceWithMediaType:
        {
            Method m = class_getInstanceMethod(meta, @selector(defaultDeviceWithMediaType:));
            if (m) {
                orig_defaultDevice = (AVCaptureDevice *(*)(id, SEL, NSString *))method_getImplementation(m);
                class_replaceMethod(meta, @selector(defaultDeviceWithMediaType:),
                    (IMP)hook_defaultDevice, method_getTypeEncoding(m));
            }
        }

        // 4. +devicesWithMediaType:
        {
            Method m = class_getInstanceMethod(meta, @selector(devicesWithMediaType:));
            if (m) {
                orig_devicesWithMedia = (NSArray<AVCaptureDevice *> *(*)(id, SEL, NSString *))method_getImplementation(m);
                class_replaceMethod(meta, @selector(devicesWithMediaType:),
                    (IMP)hook_devicesWithMedia, method_getTypeEncoding(m));
            }
        }

        // 5. +defaultDeviceWithDeviceType:position:videoQuality:  (iOS 10+)
        {
            SEL sel = NSSelectorFromString(@"defaultDeviceWithDeviceType:position:videoQuality:");
            if ([AVCaptureDevice respondsToSelector:sel]) {
                Method m = class_getInstanceMethod(meta, sel);
                if (m) {
                    orig_defaultDeviceWithType = (AVCaptureDevice *(*)(id, SEL, NSString *, NSInteger, NSInteger))method_getImplementation(m);
                    class_replaceMethod(meta, sel, (IMP)hook_defaultDeviceWithType, method_getTypeEncoding(m));
                }
            }
        }

        // 6. -[AVCaptureDeviceInput initWithDevice:error:]
        {
            Class inputClass = NSClassFromString(@"AVCaptureDeviceInput");
            if (inputClass) {
                Method m = class_getInstanceMethod(inputClass, @selector(initWithDevice:error:));
                if (m) {
                    orig_deviceInputInit = (AVCaptureDeviceInput *(*)(id, SEL, AVCaptureDevice *, NSError **))method_getImplementation(m);
                    class_replaceMethod(inputClass, @selector(initWithDevice:error:),
                        (IMP)hook_deviceInputInit, method_getTypeEncoding(m));
                }
            }
        }

        // 7. -[AVAudioSession setActive:error:]  (instance method on AVAudioSession)
        {
            Class sessClass = NSClassFromString(@"AVAudioSession");
            if (sessClass) {
                Method m = class_getInstanceMethod(sessClass, @selector(setActive:error:));
                if (m) {
                    orig_setActive = (BOOL (*)(id, SEL, BOOL, NSError **))method_getImplementation(m);
                    class_replaceMethod(sessClass, @selector(setActive:error:),
                        (IMP)hook_setActive, method_getTypeEncoding(m));
                }
            }
        }

        // 8. -[AVAudioSession setCategory:mode:options:error:]  (instance method)
        {
            Class sessClass = NSClassFromString(@"AVAudioSession");
            if (sessClass) {
                Method m = class_getInstanceMethod(sessClass, @selector(setCategory:mode:options:error:));
                if (m) {
                    orig_setCategory = (BOOL (*)(id, SEL, NSString *, NSString *, NSUInteger, NSError **))method_getImplementation(m);
                    class_replaceMethod(sessClass, @selector(setCategory:mode:options:error:),
                        (IMP)hook_setCategory, method_getTypeEncoding(m));
                }
            }
        }

        // Initial refresh — cache current state before any hook fires
        LCRefreshAVFlags();
    });
}
