//
//  CameraGuard.m
//  Cluecose
//
//  See CameraGuard.h. The whole point is the @try/@catch below: it is the only
//  construct that can intercept an ObjC exception thrown by AVFoundation and
//  keep the process alive. Swift cannot express this, hence the trampoline.
//

#import "CameraGuard.h"

NSError *_Nullable ccPerformGuarded(void (^block)(void)) {
    @try {
        if (block) {
            block();
        }
        return nil;
    } @catch (NSException *exception) {
        NSString *reason = exception.reason ?: @"(no reason given)";
        // Surface it in the unified log so we can diagnose WHICH AVFoundation
        // precondition was violated, without the app dying.
        NSLog(@"[CameraGuard] caught ObjC exception %@ — %@", exception.name, reason);
        return [NSError errorWithDomain:@"CluecoseCamera"
                                  code:-1
                              userInfo:@{
            NSLocalizedDescriptionKey: reason,
            NSLocalizedFailureReasonErrorKey: exception.name ?: @"NSException",
        }];
    }
}
