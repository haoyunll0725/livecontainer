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
//  NOTE on hooking class methods:
//  AVCaptureDevice's class methods live on its METACLASS. We must call
//  object_getClass([AVCaptureDevice class]) to target the meta-class,
//  then use class_getInstanceMethod (which on a meta-class looks up
//  class methods) + class_replaceMethod. Using class_getClassMethod +
//  method_setImplementation silently fails on some iOS versions.
//

#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

// Permission flags — YES = allow (default, transparent), NO = deny
static BOOL gLCameraEnabled     = YES;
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

    if (enabled && !*enabled) {
        NSLog(@"[LiveContainer] AVFoundationHooks: DENIED authorizationStatus for %@", mediaType);
        return AVAuthorizationStatusDenied;
    }
    return orig_authStatus(self, _cmd, mediaType); // transparent (default)
}

// ---------------------------------------------------------------------------
// Hook: +[AVCaptureDevice requestAccessForMediaType:completionHandler:]
// ---------------------------------------------------------------------------
static void hook_requestAccess(id self, SEL _cmd, NSString *mediaType, void(^handler)(BOOL)) {
    BOOL *enabled = NULL;
    if ([mediaType isEqualToString:AVMediaTypeVideo])      enabled = &gLCameraEnabled;
    else if ([mediaType isEqualToString:AVMediaTypeAudio]) enabled = &gLMicrophoneEnabled;

    if (enabled && !*enabled) {
        NSLog(@"[LiveContainer] AVFoundationHooks: DENIED requestAccess for %@", mediaType);
        if (handler) {
            dispatch_async(dispatch_get_main_queue(), ^{ handler(NO); });
        }
        return;
    }
    orig_requestAccess(self, _cmd, mediaType, handler); // transparent (default)
}

// ---------------------------------------------------------------------------
// Public init — called from LCBootstrap hooks init sections
// ---------------------------------------------------------------------------
void AVFoundationGuestHooksInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class meta = object_getClass([AVCaptureDevice class]);

        // --- Hook +authorizationStatusForMediaType: ---
        {
            Method m = class_getInstanceMethod(meta, @selector(authorizationStatusForMediaType:));
            orig_authStatus = (AVAuthorizationStatus (*)(id, SEL, NSString *))method_getImplementation(m);
            class_replaceMethod(meta,
                @selector(authorizationStatusForMediaType:),
                (IMP)hook_authStatus,
                method_getTypeEncoding(m));
        }

        // --- Hook +requestAccessForMediaType:completionHandler: ---
        {
            Method m = class_getInstanceMethod(meta, @selector(requestAccessForMediaType:completionHandler:));
            orig_requestAccess = (void (*)(id, SEL, NSString *, void(^)(BOOL)))method_getImplementation(m);
            class_replaceMethod(meta,
                @selector(requestAccessForMediaType:completionHandler:),
                (IMP)hook_requestAccess,
                method_getTypeEncoding(m));
        }

        // --- Subscribe to toggle notifications from Dock ---
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:kLCameraToggleNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            BOOL val = [note.userInfo[@"enabled"] boolValue];
            gLCameraEnabled = val;
            NSLog(@"[LiveContainer] AVFoundationHooks: camera enabled=%d", val);
        }];
        [nc addObserverForName:kLMicrophoneToggleNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            BOOL val = [note.userInfo[@"enabled"] boolValue];
            gLMicrophoneEnabled = val;
            NSLog(@"[LiveContainer] AVFoundationHooks: microphone enabled=%d", val);
        }];

        NSLog(@"[LiveContainer] AVFoundationHooksInit: hooks installed on AVCaptureDevice meta-class");
    });
}
