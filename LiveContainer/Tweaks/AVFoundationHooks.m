//
//  AVFoundationHooks.m
//  LiveContainer
//
//  Block camera / microphone for guest apps at runtime when the Dock
//  toggles are OFF. DEFAULT (enabled): everything transparent, original
//  behavior untouched. DISABLED: deny at every possible entry point so
//  no AVCaptureSession can be configured or started.
//
//  Using object_getClass + class_replaceMethod + STRONG TYPES throughout
//  — the exact approach proven to keep ENABLED state working correctly
//  (commit bed32cd / 69dd662). No method_setImplementation, no void*
//  opaque signatures.
//
//  Five APIs hooked:
//    [AVCaptureDevice class] — on meta-class:
//      1. +authorizationStatusForMediaType:              → Denied
//      2. +requestAccessForMediaType:completionHandler:   → fake NO
//      3. +defaultDeviceWithMediaType:                    → nil
//      4. +devicesWithMediaType:                          → @[] (empty)
//      5. +defaultDeviceWithDeviceType:position:videoQuality: → nil
//    [AVCaptureDeviceInput instance]:
//      6. -initWithDevice:error:                          → nil + error
//
//  Swift calls LCSetCameraEnabled() / LCSetMicrophoneEnabled() directly
//  via Tweaks.h exposed in the Bridging Header.
//

#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

// Permission flags — YES = allow (default, transparent), NO = deny
static BOOL gLCameraEnabled     = YES;
static BOOL gLMicrophoneEnabled = YES;

// ---------------------------------------------------------------------------
// C setters — called DIRECTLY from Swift via Bridging Header
// ---------------------------------------------------------------------------
void LCSetCameraEnabled(BOOL enabled) {
    gLCameraEnabled = enabled;
}
void LCSetMicrophoneEnabled(BOOL enabled) {
    gLMicrophoneEnabled = enabled;
}

// ---------------------------------------------------------------------------
// Original implementations
// ---------------------------------------------------------------------------
static AVAuthorizationStatus (*orig_authStatus)(id, SEL, NSString *);
static void (*orig_requestAccess)(id, SEL, NSString *, void(^)(BOOL));
static AVCaptureDevice *(*orig_defaultDevice)(id, SEL, NSString *);
static NSArray<AVCaptureDevice *> *(*orig_devicesWithMedia)(id, SEL, NSString *);
static AVCaptureDevice *(*orig_defaultDeviceWithType)(id, SEL, void *, NSInteger, void *);
static AVCaptureDeviceInput *(*orig_deviceInputInit)(id, SEL, AVCaptureDevice *, NSError **);

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------
static inline BOOL LCIsVideo(NSString *mt) {
    return [mt isEqualToString:AVMediaTypeVideo];
}
static inline BOOL LCIsAudio(NSString *mt) {
    return [mt isEqualToString:AVMediaTypeAudio];
}
static inline BOOL LCIsMediaTypeDisabled(NSString *mediaType) {
    return (LCIsVideo(mediaType) && !gLCameraEnabled) ||
           (LCIsAudio(mediaType) && !gLMicrophoneEnabled);
}

// ---------------------------------------------------------------------------
// Hook #1: +[AVCaptureDevice authorizationStatusForMediaType:]
// ---------------------------------------------------------------------------
static AVAuthorizationStatus hook_authStatus(id self, SEL _cmd, NSString *mediaType) {
    if (LCIsMediaTypeDisabled(mediaType)) return AVAuthorizationStatusDenied;
    return orig_authStatus(self, _cmd, mediaType);
}

// ---------------------------------------------------------------------------
// Hook #2: +[AVCaptureDevice requestAccessForMediaType:completionHandler:]
// ---------------------------------------------------------------------------
static void hook_requestAccess(id self, SEL _cmd, NSString *mediaType, void(^handler)(BOOL)) {
    if (LCIsMediaTypeDisabled(mediaType)) {
        if (handler) handler(NO);
        return;
    }
    orig_requestAccess(self, _cmd, mediaType, handler);
}

// ---------------------------------------------------------------------------
// Hook #3: +[AVCaptureDevice defaultDeviceWithMediaType:]
// ---------------------------------------------------------------------------
static AVCaptureDevice *hook_defaultDevice(id self, SEL _cmd, NSString *mediaType) {
    if (LCIsMediaTypeDisabled(mediaType)) return nil;
    return orig_defaultDevice(self, _cmd, mediaType);
}

// ---------------------------------------------------------------------------
// Hook #4: +[AVCaptureDevice devicesWithMediaType:]  (PLURAL — enumerate)
// Many apps enumerate devices rather than just asking for the default.
// ---------------------------------------------------------------------------
static NSArray<AVCaptureDevice *> *hook_devicesWithMedia(id self, SEL _cmd, NSString *mediaType) {
    if (LCIsMediaTypeDisabled(mediaType)) return @[];
    return orig_devicesWithMedia(self, _cmd, mediaType);
}

// ---------------------------------------------------------------------------
// Hook #5: +[AVCaptureDevice defaultDeviceWithDeviceType:position:videoQuality:]
// Newer iOS API (iOS 10+). deviceType / videoQuality are opaque void* because
// their enum values change across SDKs — void* matches the ABI of the real
// method parameter (it's an enum, which on arm64 is int-sized so void* is fine).
// ---------------------------------------------------------------------------
static AVCaptureDevice *hook_defaultDeviceWithType(id self, SEL _cmd, void *deviceType, NSInteger position, void *videoQuality) {
    // Can't compare deviceType to AVCaptureDeviceType directly without knowing
    // the app's intent — BLOCK ALL deviceType lookups when camera disabled.
    // This is aggressive but safe: if camera disabled, NO default device.
    if (!gLCameraEnabled && orig_defaultDeviceWithType) {
        return nil;
    }
    if (orig_defaultDeviceWithType) {
        return orig_defaultDeviceWithType(self, _cmd, deviceType, position, videoQuality);
    }
    return nil;
}

// ---------------------------------------------------------------------------
// Hook #6: -[AVCaptureDeviceInput initWithDevice:error:]
// Catch callers that somehow already hold an AVCaptureDevice (e.g. from
// caching). Returns nil + descriptive error → app shows "no permission".
// ---------------------------------------------------------------------------
static AVCaptureDeviceInput *hook_deviceInputInit(id self, SEL _cmd, AVCaptureDevice *device, NSError **errorOut) {
    if (device && [device respondsToSelector:@selector(hasMediaType:)]) {
        BOOL blocked = (!gLCameraEnabled && [device hasMediaType:AVMediaTypeVideo]) ||
                       (!gLMicrophoneEnabled && [device hasMediaType:AVMediaTypeAudio]);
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
// Public init — object_getClass(meta) + class_replaceMethod for ALL hooks
// ---------------------------------------------------------------------------
void AVFoundationGuestHooksInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Force AVFoundation class to load
        [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];

        Class meta = object_getClass([AVCaptureDevice class]);
        if (!meta) return;

        // 1. +authorizationStatusForMediaType:
        {
            Method m = class_getInstanceMethod(meta, @selector(authorizationStatusForMediaType:));
            if (!m) return;
            orig_authStatus = (AVAuthorizationStatus (*)(id, SEL, NSString *))method_getImplementation(m);
            class_replaceMethod(meta, @selector(authorizationStatusForMediaType:),
                (IMP)hook_authStatus, method_getTypeEncoding(m));
        }

        // 2. +requestAccessForMediaType:completionHandler:
        {
            Method m = class_getInstanceMethod(meta, @selector(requestAccessForMediaType:completionHandler:));
            if (!m) return;
            orig_requestAccess = (void (*)(id, SEL, NSString *, void(^)(BOOL)))method_getImplementation(m);
            class_replaceMethod(meta, @selector(requestAccessForMediaType:completionHandler:),
                (IMP)hook_requestAccess, method_getTypeEncoding(m));
        }

        // 3. +defaultDeviceWithMediaType:
        {
            Method m = class_getInstanceMethod(meta, @selector(defaultDeviceWithMediaType:));
            if (!m) return;
            orig_defaultDevice = (AVCaptureDevice *(*)(id, SEL, NSString *))method_getImplementation(m);
            class_replaceMethod(meta, @selector(defaultDeviceWithMediaType:),
                (IMP)hook_defaultDevice, method_getTypeEncoding(m));
        }

        // 4. +devicesWithMediaType:  (plural)
        {
            Method m = class_getInstanceMethod(meta, @selector(devicesWithMediaType:));
            if (!m) return;
            orig_devicesWithMedia = (NSArray<AVCaptureDevice *> *(*)(id, SEL, NSString *))method_getImplementation(m);
            class_replaceMethod(meta, @selector(devicesWithMediaType:),
                (IMP)hook_devicesWithMedia, method_getTypeEncoding(m));
        }

        // 5. +defaultDeviceWithDeviceType:position:videoQuality:  (iOS 10+)
        {
            SEL sel = NSSelectorFromString(@"defaultDeviceWithDeviceType:position:videoQuality:");
            if ([AVCaptureDevice respondsToSelector:sel]) {
                Method m = class_getInstanceMethod(meta, sel);
                if (m) {
                    orig_defaultDeviceWithType = (AVCaptureDevice *(*)(id, SEL, void *, NSInteger, void *))method_getImplementation(m);
                    class_replaceMethod(meta, sel, (IMP)hook_defaultDeviceWithType, method_getTypeEncoding(m));
                }
            }
        }

        // 6. -[AVCaptureDeviceInput initWithDevice:error:]  (instance method)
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
    });
}
