//
//  AVFoundationHooks.m
//  LiveContainer
//
//  Block camera / microphone for guest apps at runtime when the Dock
//  toggles are OFF. DEFAULT (enabled): everything transparent, original
//  behavior untouched. DISABLED: deny at every entry point so no
//  AVCaptureDevice / AVCaptureDeviceInput can be created.
//
//  Four APIs are hooked — ALL are required:
//    1. +authorizationStatusForMediaType:      → denied
//    2. +requestAccessForMediaType:completion:  → fake NO
//    3. +defaultDeviceWithMediaType:            → nil   (key!)
//    4. -[AVCaptureDeviceInput initWithDevice:error:] → nil + error (key!)
//
//  All AVFoundation-specific types are routed through void* opaque
//  pointers so that SDK type changes (AVMediaType, enums) cannot break
//  the ABI. We only care that the calling convention matches.
//
//  Swift calls LCSetCameraEnabled() / LCSetMicrophoneEnabled() directly
//  via Tweaks.h exposed in the Bridging Header.
//

#import <AVFoundation/AVFoundation.h>
#import <dlfcn.h>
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
// Original IMPs — all ABI-opaque, no AVFoundation types leak in.
// 参考项目的 IMP 签名：全部用 void *，彻底绕开 SDK 类型变化。
// ---------------------------------------------------------------------------
typedef int (*LC_AVAuthStatusIMP)(id, SEL, void *);
typedef void (*LC_AVRequestAccessIMP)(id, SEL, void *, void (^)(BOOL));
typedef id  (*LC_AVDefaultDeviceIMP)(id, SEL, void *);

typedef id  (*LC_AVDeviceInputInitIMP)(id, SEL, id, NSError **);

static LC_AVAuthStatusIMP    orig_authStatus;
static LC_AVRequestAccessIMP orig_requestAccess;
static LC_AVDefaultDeviceIMP orig_defaultDevice;

static LC_AVDeviceInputInitIMP orig_deviceInputInit;

// ---------------------------------------------------------------------------
// Helpers — compare mediaType (opaque void*) against AVMediaTypeVideo/Audio
// ---------------------------------------------------------------------------
static inline BOOL LCIsMediaTypeVideo(void *mediaType) {
    return [((__bridge id)mediaType) isEqual:AVMediaTypeVideo];
}
static inline BOOL LCIsMediaTypeAudio(void *mediaType) {
    return [((__bridge id)mediaType) isEqual:AVMediaTypeAudio];
}

// AVAuthorizationStatusDenied == 2 on all iOS versions
#define LC_AV_DENIED 2

// ---------------------------------------------------------------------------
// Hook #1: +[AVCaptureDevice authorizationStatusForMediaType:]
// ---------------------------------------------------------------------------
static int hook_authStatus(id self, SEL _cmd, void *mediaType) {
    BOOL disabled = NO;
    if (LCIsMediaTypeVideo(mediaType) && !gLCameraEnabled) disabled = YES;
    if (LCIsMediaTypeAudio(mediaType) && !gLMicrophoneEnabled) disabled = YES;
    if (disabled) return LC_AV_DENIED;
    return orig_authStatus(self, _cmd, mediaType);
}

// ---------------------------------------------------------------------------
// Hook #2: +[AVCaptureDevice requestAccessForMediaType:completionHandler:]
// ---------------------------------------------------------------------------
static void hook_requestAccess(id self, SEL _cmd, void *mediaType, void (^handler)(BOOL)) {
    BOOL disabled = NO;
    if (LCIsMediaTypeVideo(mediaType) && !gLCameraEnabled) disabled = YES;
    if (LCIsMediaTypeAudio(mediaType) && !gLMicrophoneEnabled) disabled = YES;
    if (disabled) {
        if (handler) handler(NO);
        return;
    }
    orig_requestAccess(self, _cmd, mediaType, handler);
}

// ---------------------------------------------------------------------------
// Hook #3: +[AVCaptureDevice defaultDeviceWithMediaType:]  ← THE KEY ONE
// Guest apps ALWAYS call this before creating AVCaptureSession.
// Return nil → no device to configure → session cannot startRunning.
// ---------------------------------------------------------------------------
static id hook_defaultDevice(id self, SEL _cmd, void *mediaType) {
    BOOL disabled = NO;
    if (LCIsMediaTypeVideo(mediaType) && !gLCameraEnabled) disabled = YES;
    if (LCIsMediaTypeAudio(mediaType) && !gLMicrophoneEnabled) disabled = YES;
    if (disabled) return nil;
    return orig_defaultDevice(self, _cmd, mediaType);
}

// ---------------------------------------------------------------------------
// Hook #4: -[AVCaptureDeviceInput initWithDevice:error:]  ← KEY #2
// Blocks the direct-init path when a caller already has an AVCaptureDevice.
// ---------------------------------------------------------------------------
static id hook_deviceInputInit(id self, SEL _cmd, id device, NSError **errorOut) {
    if (device && [device respondsToSelector:@selector(hasMediaType:)]) {
        BOOL blocked = NO;
        if (!gLCameraEnabled && [device hasMediaType:AVMediaTypeVideo]) blocked = YES;
        if (!gLMicrophoneEnabled && [device hasMediaType:AVMediaTypeAudio]) blocked = YES;
        if (blocked) {
            if (errorOut) *errorOut = [NSError errorWithDomain:@"LiveContainer.AVFoundation"
                                                          code:-1
                                                      userInfo:@{NSLocalizedDescriptionKey: @"Camera / microphone disabled by LiveContainer"}];
            return nil;
        }
    }
    return orig_deviceInputInit(self, _cmd, device, errorOut);
}

// ---------------------------------------------------------------------------
// Public init
// ---------------------------------------------------------------------------
void AVFoundationGuestHooksInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Force framework to load (critical — NSClassFromString needs the class registered)
        dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation",
               RTLD_LAZY | RTLD_GLOBAL);

        Class AVCaptureDeviceClass    = NSClassFromString(@"AVCaptureDevice");
        Class AVCaptureDeviceInputClass = NSClassFromString(@"AVCaptureDeviceInput");
        if (!AVCaptureDeviceClass) return;

        // ---- Class method hooks (on meta-class, use class_getClassMethod) ----

        // 1. +authorizationStatusForMediaType:
        orig_authStatus = (LC_AVAuthStatusIMP)
            [AVCaptureDeviceClass methodForSelector:@selector(authorizationStatusForMediaType:)];
        method_setImplementation(
            class_getClassMethod(AVCaptureDeviceClass, @selector(authorizationStatusForMediaType:)),
            (IMP)hook_authStatus);

        // 2. +requestAccessForMediaType:completionHandler:
        orig_requestAccess = (LC_AVRequestAccessIMP)
            [AVCaptureDeviceClass methodForSelector:@selector(requestAccessForMediaType:completionHandler:)];
        method_setImplementation(
            class_getClassMethod(AVCaptureDeviceClass, @selector(requestAccessForMediaType:completionHandler:)),
            (IMP)hook_requestAccess);

        // 3. +defaultDeviceWithMediaType:
        orig_defaultDevice = (LC_AVDefaultDeviceIMP)
            [AVCaptureDeviceClass methodForSelector:@selector(defaultDeviceWithMediaType:)];
        method_setImplementation(
            class_getClassMethod(AVCaptureDeviceClass, @selector(defaultDeviceWithMediaType:)),
            (IMP)hook_defaultDevice);

        // ---- Instance method hook (normal class, use class_getInstanceMethod) ----
        if (AVCaptureDeviceInputClass) {
            orig_deviceInputInit = (LC_AVDeviceInputInitIMP)
                [AVCaptureDeviceInputClass methodForSelector:@selector(initWithDevice:error:)];
            method_setImplementation(
                class_getInstanceMethod(AVCaptureDeviceInputClass, @selector(initWithDevice:error:)),
                (IMP)hook_deviceInputInit);
        }
    });
}
