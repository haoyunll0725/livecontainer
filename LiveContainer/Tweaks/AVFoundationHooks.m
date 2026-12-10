//
//  AVFoundationHooks.m
//  LiveContainer
//
//  Block camera / microphone for guest apps at runtime when the Dock
//  toggles are OFF. DEFAULT (enabled): everything transparent, original
//  behavior untouched. DISABLED: deny at entry points so no device can
//  be created.
//
//  Strategy: hook ONLY the class methods we need, using the SAME
//  object_getClass + class_replaceMethod approach that was proven to
//  keep ENABLED state working correctly for 2 hooks (commit 69dd662).
//  AVCaptureDeviceInput.initWithDevice:error: is NOT hooked here —
//  the reference project's DeviceInputInit hook breaks ENABLED state.
//
//  Three APIs hooked:
//    1. +authorizationStatusForMediaType:      → denied
//    2. +requestAccessForMediaType:completion:  → fake NO
//    3. +defaultDeviceWithMediaType:            → nil   (THE KEY ONE)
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

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------
static inline BOOL LCIsVideo(NSString *mt) {
    return [mt isEqualToString:AVMediaTypeVideo];
}
static inline BOOL LCIsAudio(NSString *mt) {
    return [mt isEqualToString:AVMediaTypeAudio];
}

// ---------------------------------------------------------------------------
// Hook #1: +[AVCaptureDevice authorizationStatusForMediaType:]
// ---------------------------------------------------------------------------
static AVAuthorizationStatus hook_authStatus(id self, SEL _cmd, NSString *mediaType) {
    BOOL disabled = (LCIsVideo(mediaType) && !gLCameraEnabled) ||
                    (LCIsAudio(mediaType) && !gLMicrophoneEnabled);
    if (disabled) return AVAuthorizationStatusDenied;
    return orig_authStatus(self, _cmd, mediaType);
}

// ---------------------------------------------------------------------------
// Hook #2: +[AVCaptureDevice requestAccessForMediaType:completionHandler:]
// ---------------------------------------------------------------------------
static void hook_requestAccess(id self, SEL _cmd, NSString *mediaType, void(^handler)(BOOL)) {
    BOOL disabled = (LCIsVideo(mediaType) && !gLCameraEnabled) ||
                    (LCIsAudio(mediaType) && !gLMicrophoneEnabled);
    if (disabled) {
        if (handler) handler(NO);
        return;
    }
    orig_requestAccess(self, _cmd, mediaType, handler);
}

// ---------------------------------------------------------------------------
// Hook #3: +[AVCaptureDevice defaultDeviceWithMediaType:]  ← THE KEY ONE
// Guest apps ALWAYS call this before creating AVCaptureSession.
// Return nil → no device → session cannot startRunning.
// ---------------------------------------------------------------------------
static AVCaptureDevice *hook_defaultDevice(id self, SEL _cmd, NSString *mediaType) {
    BOOL disabled = (LCIsVideo(mediaType) && !gLCameraEnabled) ||
                    (LCIsAudio(mediaType) && !gLMicrophoneEnabled);
    if (disabled) return nil;
    return orig_defaultDevice(self, _cmd, mediaType);
}

// ---------------------------------------------------------------------------
// Public init — use object_getClass(meta) + class_replaceMethod
// This exact approach was proven correct for ENABLED state.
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
            class_replaceMethod(meta,
                @selector(authorizationStatusForMediaType:),
                (IMP)hook_authStatus,
                method_getTypeEncoding(m));
        }

        // 2. +requestAccessForMediaType:completionHandler:
        {
            Method m = class_getInstanceMethod(meta, @selector(requestAccessForMediaType:completionHandler:));
            if (!m) return;
            orig_requestAccess = (void (*)(id, SEL, NSString *, void(^)(BOOL)))method_getImplementation(m);
            class_replaceMethod(meta,
                @selector(requestAccessForMediaType:completionHandler:),
                (IMP)hook_requestAccess,
                method_getTypeEncoding(m));
        }

        // 3. +defaultDeviceWithMediaType:
        {
            Method m = class_getInstanceMethod(meta, @selector(defaultDeviceWithMediaType:));
            if (!m) return;
            orig_defaultDevice = (AVCaptureDevice *(*)(id, SEL, NSString *))method_getImplementation(m);
            class_replaceMethod(meta,
                @selector(defaultDeviceWithMediaType:),
                (IMP)hook_defaultDevice,
                method_getTypeEncoding(m));
        }
    });
}
