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
    NSLog(@"[LC] camera permission set to %d", enabled);
}

void LCSetMicrophoneEnabled(BOOL enabled) {
    gLMicrophoneEnabled = enabled;
    NSLog(@"[LC] microphone permission set to %d", enabled);
}

// ---------------------------------------------------------------------------
// Hook: +[AVCaptureDevice authorizationStatusForMediaType:]
// ---------------------------------------------------------------------------
static AVAuthorizationStatus hook_authStatus(id self, SEL _cmd, NSString *mediaType) {
    BOOL *enabled = NULL;
    if ([mediaType isEqualToString:AVMediaTypeVideo])      enabled = &gLCameraEnabled;
    else if ([mediaType isEqualToString:AVMediaTypeAudio]) enabled = &gLMicrophoneEnabled;

    if (enabled && !*enabled) {
        NSLog(@"[LC] AVFoundation hook: DENY authorizationStatus for %@", mediaType);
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
        NSLog(@"[LC] AVFoundation hook: DENY requestAccess for %@", mediaType);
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
        NSLog(@"[LC] AVFoundationHooksInit: starting…");

        // 1. Force AVCaptureDevice class to load from the runtime.
        //    Without this, object_getClass([AVCaptureDevice class]) may
        //    return nil if AVFoundation hasn't been touched yet, and
        //    class_replaceMethod would silently fail.
        [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];

        Class meta = object_getClass([AVCaptureDevice class]);
        NSLog(@"[LC] AVCaptureDevice meta-class = %@", meta);
        if (!meta) {
            NSLog(@"[LC] ERROR: AVCaptureDevice meta-class is nil, cannot hook");
            return;
        }

        // 2. Hook +authorizationStatusForMediaType:
        {
            Method m = class_getInstanceMethod(meta, @selector(authorizationStatusForMediaType:));
            if (!m) {
                NSLog(@"[LC] ERROR: authorizationStatusForMediaType: not found on meta-class");
            } else {
                orig_authStatus = (AVAuthorizationStatus (*)(id, SEL, NSString *))method_getImplementation(m);
                BOOL ok = class_replaceMethod(meta,
                    @selector(authorizationStatusForMediaType:),
                    (IMP)hook_authStatus,
                    method_getTypeEncoding(m));
                NSLog(@"[LC] hook authorizationStatusForMediaType: %@ (ok=%d)", m ? @"found" : @"NOT FOUND", ok);
            }
        }

        // 3. Hook +requestAccessForMediaType:completionHandler:
        {
            Method m = class_getInstanceMethod(meta, @selector(requestAccessForMediaType:completionHandler:));
            if (!m) {
                NSLog(@"[LC] ERROR: requestAccessForMediaType:completionHandler: not found on meta-class");
            } else {
                orig_requestAccess = (void (*)(id, SEL, NSString *, void(^)(BOOL)))method_getImplementation(m);
                BOOL ok = class_replaceMethod(meta,
                    @selector(requestAccessForMediaType:completionHandler:),
                    (IMP)hook_requestAccess,
                    method_getTypeEncoding(m));
                NSLog(@"[LC] hook requestAccessForMediaType: %@ (ok=%d)", m ? @"found" : @"NOT FOUND", ok);
            }
        }

        NSLog(@"[LC] AVFoundationHooksInit: done.");
    });
}
