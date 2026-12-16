//
//  TestHelpers.h
//  CluecoseTests
//
//  A tiny Objective-C helper for the AIF-67 CameraGuard tests: raises a real
//  ObjC exception so the @try/@catch trampoline can be exercised exactly the
//  way AVFoundation does (Swift cannot throw an NSException on its own).
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Raises an NSException named "AVCapturePhotoOutputException" with a reason
/// mimicking AVCapturePhotoOutput's "session not running" throw. Used only in
/// tests to prove ccPerformGuarded catches it.
FOUNDATION_EXPORT void AIF67TestThrowSimulatedCaptureException(void);

NS_ASSUME_NONNULL_END
