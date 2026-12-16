//
//  TestHelpers.m
//  CluecoseTests
//

#import "TestHelpers.h"

void AIF67TestThrowSimulatedCaptureException(void) {
    @throw [NSException exceptionWithName:@"AVCapturePhotoOutputException"
                                  reason:@"cannot start capture: session not running"
                                userInfo:nil];
}
