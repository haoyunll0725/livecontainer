//
//  AVFoundationHooks.m
//  LiveContainer
//
//  Hook AVCaptureDevice authorizationStatusForMediaType: and
//  requestAccessForMediaType:completionHandler: so that the Dock's
//  camera/microphone toggle buttons can deny permissions at runtime.
//
//  DEFAULT BEHAVIOR: both toggles default to YES, so the hooks are
//  fully transparent — every call is forwarded to the original
//  implementation. Nothing changes from stock LiveContainer behavior.
//  Only when a user explicitly disables a permission via the Dock
//  does the hook start returning denied.
//
//  Native window mode (non-multitask) is unaffected because the
//  Dock does not appear there, so toggles are never flipped.
//

#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

// Permission flags — YES = allow (default, transparent), NO = deny
static BOOL gLCameraEnabled    = YES;
static BOOL gLMicrophoneEnabled = YES;

// Notification names posted from the Dock SwiftUI layer
static NSString *const kLCameraToggleNotification    = @"LCameraToggleNotification";
static NSString *const kLMicrophoneToggleNotification = @"LMicrophoneToggleNotification";

// Original implementations (captured once)
static AVAuthorizationStatus (*orig_authStatus)(id, SEL, NSString *);
static void (*orig_requestAccess)(id, SEL, NSString *, void(^)(BOOL));

// ---------------------------------------------------------------------------
// Hook: +[AVCaptureDevice authorizationStatusForMediaType:]
// ---------------------------------------------------------------------------
static AVAuthorizationStatus hook_authStatus(id self, SEL _cmd, NSString *mediaType) {
    BOOL *enabled = NULL;
    if ([mediaType isEqualToString:AVMediaTypeVideo])      enabled = &gLCameraEnabled;
    else if ([mediaType isEqualToString:AVMediaTypeAudio]) enabled = &gLMicrophoneEnabled;

    // User explicitly denied → return denied, bypass system check
    if (enabled && !*enabled) {
        return AVAuthorizationStatusDenied;
    }
    // Default (enabled) → fully transparent, call original
    return orig_authStatus(self, _cmd, mediaType);
}

// ---------------------------------------------------------------------------
// Hook: +[AVCaptureDevice requestAccessForMediaType:completionHandler:]
// ---------------------------------------------------------------------------
static void hook_requestAccess(id self, SEL _cmd, NSString *mediaType, void(^handler)(BOOL)) {
    BOOL *enabled = NULL;
    if ([mediaType isEqualToString:AVMediaTypeVideo])      enabled = &gLCameraEnabled;
    else if ([mediaType isEqualToString:AVMediaTypeAudio]) enabled = &gLMicrophoneEnabled;

    // User explicitly denied → fake a denied result without ever
    // showing the system permission prompt
    if (enabled && !*enabled) {
        if (handler) {
            dispatch_async(dispatch_get_main_queue(), ^{ handler(NO); });
        }
        return;
    }
    // Default (enabled) → fully transparent, call original
    orig_requestAccess(self, _cmd, mediaType, handler);
}

// ---------------------------------------------------------------------------
// Public init — called from LCBootstrap hooks init sections
// ---------------------------------------------------------------------------
void AVFoundationGuestHooksInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = [AVCaptureDevice class];

        // --- Hook +authorizationStatusForMediaType: ---
        // class_getClassMethod 从元类上拿到 Method，直接替换 IMP 即可
        Method m1 = class_getClassMethod(cls, @selector(authorizationStatusForMediaType:));
        orig_authStatus = (void *)method_getImplementation(m1);
        method_setImplementation(m1, (IMP)hook_authStatus);

        // --- Hook +requestAccessForMediaType:completionHandler: ---
        Method m2 = class_getClassMethod(cls, @selector(requestAccessForMediaType:completionHandler:));
        orig_requestAccess = (void *)method_getImplementation(m2);
        method_setImplementation(m2, (IMP)hook_requestAccess);

        // --- Subscribe to toggle notifications from Dock ---
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:kLCameraToggleNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            gLCameraEnabled = [note.userInfo[@"enabled"] boolValue];
        }];
        [nc addObserverForName:kLMicrophoneToggleNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            gLMicrophoneEnabled = [note.userInfo[@"enabled"] boolValue];
        }];
    });
}
