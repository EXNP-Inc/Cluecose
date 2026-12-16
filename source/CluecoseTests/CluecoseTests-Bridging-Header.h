//
//  CluecoseTests-Bridging-Header.h
//  CluecoseTests
//
//  Bridges the ObjC throw helper used by the AIF-67 CameraGuard tests. The
//  production ccPerformGuarded trampoline lives in the app target; the test
//  bundle links against the app (so the symbol resolves at link time) and
//  re-declares its C signature here so Swift can call it without pulling in
//  the app's header search paths.
//

#ifndef CluecoseTests_Bridging_Header_h
#define CluecoseTests_Bridging_Header_h

#import <Foundation/Foundation.h>
#import "TestHelpers.h"

// Re-declaration of the production trampoline (CameraGuard.h). Kept in sync
// manually; the AIF-67 CameraGuardTests assert the contract.
FOUNDATION_EXPORT NSError *_Nullable ccPerformGuarded(void (^block)(void));

#endif /* CluecoseTests_Bridging_Header_h */
