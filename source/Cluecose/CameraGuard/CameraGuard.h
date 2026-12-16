//
//  CameraGuard.h
//  Cluecose
//
//  AIF-67: Swift-callable safety net for AVFoundation's ObjC-exception error
//  signalling. AVCapturePhotoOutput (and a handful of other AVFoundation
//  entry points) report "you asked for this in a bad state" by THROWING an
//  Objective-C exception — e.g. -[AVCapturePhotoOutput
//  capturePhotoWithSettings:delegate:] raises when the capture session is not
//  actually ready. Swift's `do`/`catch` cannot intercept ObjC exceptions, so
//  such a throw reaches the runtime's terminate handler and the process
//  aborts (the 2026-12-16 07:25/07:28/07:30/07:32 shutter crashes:
//  tappedShutter → capturePhotoWithSettings → objc_exception_throw → abort).
//
//  Verified empirically that NSSetUncaughtExceptionHandler does NOT prevent
//  the abort (the handler runs, then libc++abi still terminates). A local
//  ObjC @try/@catch DOES catch it and the process survives — so this trampoline
//  exposes an ObjC @try/@catch to Swift as a plain function that returns the
//  caught exception (or nil on success).
//
//  Usage from Swift:
//      if let err = ccPerformGuarded({ self.photoOutput.capturePhoto(with: s, delegate: self) }) {
//          // show err.localizedDescription — the app did NOT crash
//      }
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Run `block` inside an Objective-C @try/@catch. Returns nil if the block
/// completed without throwing; otherwise returns an NSError describing the
/// caught ObjC exception. Never aborts the process.
FOUNDATION_EXPORT NSError *_Nullable ccPerformGuarded(void (^block)(void));

NS_ASSUME_NONNULL_END
