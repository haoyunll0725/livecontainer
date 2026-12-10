//
//  AVFoundationHooks.m
//  LiveContainer
//
//  Hook AVCaptureDevice class methods so the Dock's camera/mic toggles
//  can deny permissions at runtime.
//
//  DEFAULT (permissions ON): hooks are fully transparent — every call
//  is forwarded to the original implementation. Nothing changes.
//  DISABLED via Dock toggle: authorizationStatusForMediaType returns
//  AVAuthorizationStatusDenied; requestAccessForMediaType: fakes NO.
//
//  Swift calls LCSetCameraEnabled() / LCSetMicrophoneEnabled() directly
//  (declared in Tweaks.h). NO NSNotificationCenter — direct C function
//  call to global BOOL is the fastest, simplest, most reliable path.
//

#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

// Permission flags — YES = allow (default, transparent), NO = deny
static BOOL gLCameraEnabled     = YES;
static BOOL gLMicrophoneEnabled = YES;

// Original implementations (captured once)
static AVAuthorizationStatus (*orig_authStatus)(id, SEL, NSString *);
static void (*orig_requestAccess)(id, SEL, NSString *, void(^)(BOOL));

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
// Hook: +[AVCaptureDevice authorizationStatusForMediaType:]
// ---------------------------------------------------------------------------
static AVAuthorizationStatus hook_authStatus(id self, SEL _cmd, NSString *mediaType) {
    BOOL *enabled = NULL;
    if ([mediaType isEqualToString:AVMediaTypeVideo])      enabled = &gLCameraEnabled;
    else if ([mediaType isEqualToString:AVMediaTypeAudio]) enabled = &gLMicrophoneEnabled;

    if (enabled && !*enabled) {
        return AVAuthorizationStatusDenied;
    }
    return orig_authStatus(self, _cmd, mediaType);
}

// ---------------------------------------------------------------------------
// Hook: +[AVCaptureDevice requestAccessForMediaType:completionHandler:]
// ---------------------------------------------------------------------------
static void hook_requestAccess(id self, SEL _cmd, NSString *mediaType, void(^handler)(BOOL)) {
    BOOL *enabled = NULL;
    if ([mediaType isEqualToString:AVMediaTypeVideo])      enabled = &gLCameraEnabled;
    else if ([mediaType isEqualToString:AVMediaTypeAudio]) enabled = &gLMicrophoneEnabled;

    if (enabled && !*enabled) {
        if (handler) dispatch_async(dispatch_get_main_queue(), ^{ handler(NO); });
        return;
    }
    orig_requestAccess(self, _cmd, mediaType, handler);
}

// ---------------------------------------------------------------------------
// Public init
// ---------------------------------------------------------------------------
void AVFoundationGuestHooksInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Force AVCaptureDevice class to load so object_getClass is non-nil
        [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];

        Class meta = object_getClass([AVCaptureDevice class]);
        if (!meta) return;

        // Hook +authorizationStatusForMediaType:
        {
            Method m = class_getInstanceMethod(meta, @selector(authorizationStatusForMediaType:));
            if (!m) return;
            orig_authStatus = (AVAuthorizationStatus (*)(id, SEL, NSString *))method_getImplementation(m);
            class_replaceMethod(meta,
                @selector(authorizationStatusForMediaType:),
                (IMP)hook_authStatus,
                method_getTypeEncoding(m));
        }

        // Hook +requestAccessForMediaType:completionHandler:
        {
            Method m = class_getInstanceMethod(meta, @selector(requestAccessForMediaType:completionHandler:));
            if (!m) return;
            orig_requestAccess = (void (*)(id, SEL, NSString *, void(^)(BOOL)))method_getImplementation(m);
            class_replaceMethod(meta,
                @selector(requestAccessForMediaType:completionHandler:),
                (IMP)hook_requestAccess,
                method_getTypeEncoding(m));
        }
    });
}
