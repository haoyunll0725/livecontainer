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
#import <CoreFoundation/CoreFoundation.h>
#import "LCSharedUtils.h"

// Darwin notification name — cross-process "flags changed" signal.
// Main process posts when Dock toggles; ALL processes listen and
// immediately re-read the on-disk App Group UserDefaults.
static NSString *const kLCNotifyAVFlagsChanged = @"LC_AV_FLAGS_CHANGED";

// App Group UserDefaults keys — match reference project exactly
static NSString *const kLCameraDisabledKey = @"LCVirtualCameraDisabled";
static NSString *const kLCMicDisabledKey    = @"LCVirtualMicDisabled";

// In-memory cache — updated by Darwin notification + on every hook call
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
// Cross-process sync: TWO layers so race conditions can never happen.
//
// LAYER 1 — DARWIN NOTIFICATION (instant, zero-latency):
//   Main process posts CFNotificationCenterPostNotification when Dock
//   toggles. Every process (main + LiveProcess extension) listens and
//   calls LCRefreshAVFlags immediately — BEFORE the next AVFoundation
//   hook fires. Eliminates the UserDefaults sync race where setCategory/
//   setActive ran before AVCaptureDevice queries and got stale flags.
//
// LAYER 2 — APP GROUP USERDEFAULTS (persistent):
//   Every hook call and every Darwin notification handler re-reads from
//   disk via initWithSuiteName (NOT the cached instance) so we bypass
//   NSUserDefaults per-process in-memory caching. This handles cold start
//   (process launched after toggle) and is the source of truth when no
//   Darwin notification has fired yet.
// ---------------------------------------------------------------------------
static void LCRefreshAVFlags(void) {
    // Force-fresh from disk — skip per-process NSUserDefaults cache.
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:LCSharedUtils.appGroupID];
    gLCameraDisabled = [d boolForKey:kLCameraDisabledKey];
    gLMicDisabled    = [d boolForKey:kLCMicDisabledKey];
}

// Darwin notification callback — fires in the posting process too!
// (CFNotificationCenterPostNotification is delivered synchronously to
// observers in the same process; for cross-process it's delivered on
// the runloop of the observer.)
static void LCNotifyAVFlagsChanged(CFNotificationCenterRef center,
                                    void *observer,
                                    CFNotificationName name,
                                    const void *object,
                                    CFDictionaryRef userInfo) {
    LCRefreshAVFlags();
}

// Post Darwin notification — call AFTER writing UserDefaults.
static void LCPostAVFlagsChanged(void) {
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFNotificationName)kLCNotifyAVFlagsChanged,
        NULL, NULL, YES);
}

// ---------------------------------------------------------------------------
// C setters — called from Swift via Bridging Header. Writes to App Group
// UserDefaults so ALL processes (main + LiveProcess extension) see it,
// then immediately posts a Darwin notification so every process updates
// its in-memory gLMicDisabled / gLCameraDisabled cache before the next
// AVFoundation API call.
// ---------------------------------------------------------------------------
void LCSetCameraEnabled(BOOL enabled) {
    NSUserDefaults *d = LCSharedDefaults();
    [d setBool:!enabled forKey:kLCameraDisabledKey];
    [d synchronize];
    gLCameraDisabled = !enabled;
    LCPostAVFlagsChanged();  // notify ALL processes instantly
}
void LCSetMicrophoneEnabled(BOOL enabled) {
    NSUserDefaults *d = LCSharedDefaults();
    [d setBool:!enabled forKey:kLCMicDisabledKey];
    [d synchronize];
    gLMicDisabled = !enabled;
    LCPostAVFlagsChanged();  // notify ALL processes instantly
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
//
// AVAudioSession has MULTIPLE overloaded setActive/setCategory methods.
// We must hook EVERY variant or apps will use an unhooked one:
//   setActive:error:              iOS 2+   ← original
//   setActive:withOptions:error:  iOS 11+  ← MODERN APPS USE THIS!
//   setCategory:error:            iOS 2+   ← simplified
//   setCategory:mode:options:error: iOS 10+ ← original
static BOOL (*orig_setActive)(id, SEL, BOOL, NSError **);
static BOOL (*orig_setActiveWithOptions)(id, SEL, BOOL, NSUInteger, NSError **);
static BOOL (*orig_setCategorySimple)(id, SEL, NSString *, NSError **);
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
// Shared: pure-playback categories that MUST pass through unconditionally.
// Used by ALL setActive variants (regardless of which original method
// the app calls — we check category uniformly).
// soloAmbient is intentionally NOT whitelisted — it's the DEFAULT value
// before any setCategory call, and a real pure-playback app would have
// explicitly set Playback or Ambient first.
// ---------------------------------------------------------------------------
static inline BOOL LCIsPurePlaybackCategory(NSString *category) {
    if (category.length == 0) return NO;
    return [category isEqualToString:AVAudioSessionCategoryPlayback]
        || [category isEqualToString:AVAudioSessionCategoryAmbient];
}

// Shared: called by ALL setActive:YES hook variants. If returns YES the
// hook should block; if NO the hook should let through.
static inline BOOL LCShouldBlockSetActive(BOOL active) {
    if (!active || !gLMicDisabled) return NO;
    NSString *currentCategory = [AVAudioSession sharedInstance].category;
    return !LCIsPurePlaybackCategory(currentCategory);
}

// Shared: called by ALL setCategory hook variants.
static inline BOOL LCShouldBlockSetCategory(NSString *category) {
    return gLMicDisabled && LCCategoryNeedsMicrophone(category);
}

// ---------------------------------------------------------------------------
// Hook #7a: -[AVAudioSession setActive:error:]  (iOS 2+)
// ---------------------------------------------------------------------------
static BOOL hook_setActive(id self, SEL _cmd, BOOL active, NSError **errorOut) {
    LCRefreshAVFlags();
    if (LCShouldBlockSetActive(active)) {
        if (errorOut) *errorOut = [NSError errorWithDomain:@"LiveContainer.AVFoundation"
                                                      code:-1
                                                  userInfo:@{NSLocalizedDescriptionKey: @"Microphone disabled by LiveContainer"}];
        return NO;
    }
    return orig_setActive(self, _cmd, active, errorOut);
}

// ---------------------------------------------------------------------------
// Hook #7b: -[AVAudioSession setActive:withOptions:error:]  (iOS 11+)
// MODERN APPS PREFER THIS — with "notifyOthersOnDeactivation" option.
// Without hooking this, setActive:YES bypasses all our hooks on iOS 11+.
// ---------------------------------------------------------------------------
static BOOL hook_setActiveWithOptions(id self, SEL _cmd, BOOL active, NSUInteger options, NSError **errorOut) {
    LCRefreshAVFlags();
    if (LCShouldBlockSetActive(active)) {
        if (errorOut) *errorOut = [NSError errorWithDomain:@"LiveContainer.AVFoundation"
                                                      code:-1
                                                  userInfo:@{NSLocalizedDescriptionKey: @"Microphone disabled by LiveContainer"}];
        return NO;
    }
    return orig_setActiveWithOptions(self, _cmd, active, options, errorOut);
}

// ---------------------------------------------------------------------------
// Hook #8a: -[AVAudioSession setCategory:mode:options:error:]  (iOS 10+)
// ---------------------------------------------------------------------------
static BOOL hook_setCategory(id self, SEL _cmd, NSString *category, NSString *mode, NSUInteger options, NSError **errorOut) {
    LCRefreshAVFlags();
    if (LCShouldBlockSetCategory(category)) {
        if (errorOut) *errorOut = [NSError errorWithDomain:@"LiveContainer.AVFoundation"
                                                      code:-1
                                                  userInfo:@{NSLocalizedDescriptionKey: @"Microphone disabled by LiveContainer"}];
        return NO;
    }
    return orig_setCategory(self, _cmd, category, mode, options, errorOut);
}

// ---------------------------------------------------------------------------
// Hook #8b: -[AVAudioSession setCategory:error:]  (iOS 2+, simplified)
// Older apps or apps that don't need mode/options use this.
// Without hooking this, setCategory:PlayAndRecord bypasses hook #8a.
// ---------------------------------------------------------------------------
static BOOL hook_setCategorySimple(id self, SEL _cmd, NSString *category, NSError **errorOut) {
    LCRefreshAVFlags();
    if (LCShouldBlockSetCategory(category)) {
        if (errorOut) *errorOut = [NSError errorWithDomain:@"LiveContainer.AVFoundation"
                                                      code:-1
                                                  userInfo:@{NSLocalizedDescriptionKey: @"Microphone disabled by LiveContainer"}];
        return NO;
    }
    return orig_setCategorySimple(self, _cmd, category, errorOut);
}

// ---------------------------------------------------------------------------
// Public init — object_getClass(meta) + class_replaceMethod
// ---------------------------------------------------------------------------
void AVFoundationGuestHooksInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // FORCE LOAD both classes BEFORE NSClassFromString.
        // NSClassFromString cannot find an ObjC class that hasn't been
        // +loaded yet — it returns nil. AVCaptureDevice loads on its
        // own when we call authorizationStatusForMediaType:, but
        // AVAudioSession is lazy and stays unloaded until sharedInstance
        // is touched. Without this, hooks #7/#8 silently never install
        // and orig_setActive stays NULL.
        [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
        (void)[AVAudioSession sharedInstance];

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
            Class inputClass = [AVCaptureDeviceInput class];
            if (inputClass) {
                Method m = class_getInstanceMethod(inputClass, @selector(initWithDevice:error:));
                if (m) {
                    orig_deviceInputInit = (AVCaptureDeviceInput *(*)(id, SEL, AVCaptureDevice *, NSError **))method_getImplementation(m);
                    class_replaceMethod(inputClass, @selector(initWithDevice:error:),
                        (IMP)hook_deviceInputInit, method_getTypeEncoding(m));
                }
            }
        }

        // 7a. -[AVAudioSession setActive:error:]  (iOS 2+)
        {
            Method m = class_getInstanceMethod([AVAudioSession class], @selector(setActive:error:));
            if (m) {
                orig_setActive = (BOOL (*)(id, SEL, BOOL, NSError **))method_getImplementation(m);
                class_replaceMethod([AVAudioSession class], @selector(setActive:error:),
                    (IMP)hook_setActive, method_getTypeEncoding(m));
            }
        }

        // 7b. -[AVAudioSession setActive:withOptions:error:]  (iOS 11+)
        // MODERN APPS USE THIS — unhooked = 100% bypass on iOS 11+
        {
            SEL sel = NSSelectorFromString(@"setActive:withOptions:error:");
            Method m = class_getInstanceMethod([AVAudioSession class], sel);
            if (m) {
                orig_setActiveWithOptions = (BOOL (*)(id, SEL, BOOL, NSUInteger, NSError **))method_getImplementation(m);
                class_replaceMethod([AVAudioSession class], sel,
                    (IMP)hook_setActiveWithOptions, method_getTypeEncoding(m));
            }
        }

        // 8a. -[AVAudioSession setCategory:mode:options:error:]  (iOS 10+)
        {
            Method m = class_getInstanceMethod([AVAudioSession class], @selector(setCategory:mode:options:error:));
            if (m) {
                orig_setCategory = (BOOL (*)(id, SEL, NSString *, NSString *, NSUInteger, NSError **))method_getImplementation(m);
                class_replaceMethod([AVAudioSession class], @selector(setCategory:mode:options:error:),
                    (IMP)hook_setCategory, method_getTypeEncoding(m));
            }
        }

        // 8b. -[AVAudioSession setCategory:error:]  (iOS 2+, simplified)
        {
            Method m = class_getInstanceMethod([AVAudioSession class], @selector(setCategory:error:));
            if (m) {
                orig_setCategorySimple = (BOOL (*)(id, SEL, NSString *, NSError **))method_getImplementation(m);
                class_replaceMethod([AVAudioSession class], @selector(setCategory:error:),
                    (IMP)hook_setCategorySimple, method_getTypeEncoding(m));
            }
        }

        // Darwin notification listener — cross-process instant sync.
        // Main process posts this from LCSetCameraEnabled / LCSetMicrophoneEnabled.
        // Every process (including this one) gets notified and re-reads flags
        // from disk. This closes the race where setCategory/setActive fired
        // before AVCaptureDevice queries and got stale gLMicDisabled=NO.
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,                                       // observer = NULL → no target
            LCNotifyAVFlagsChanged,                     // callback
            (__bridge CFNotificationName)kLCNotifyAVFlagsChanged,
            NULL,                                       // object filter = NULL → all
            CFNotificationSuspensionBehaviorDrop);      // drop while suspended

        // Initial refresh — cache current state before any hook fires
        LCRefreshAVFlags();
    });
}
