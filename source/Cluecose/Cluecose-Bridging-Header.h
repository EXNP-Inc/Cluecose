//
//  Cluecose-Bridging-Header.h
//  Cluecose
//
//  Bridges the small Objective-C trampoline(s) needed to keep the app alive
//  when AVFoundation signals errors by throwing ObjC exceptions (which Swift's
//  do/catch cannot intercept). See CameraGuard.h.
//

#ifndef Cluecose_Bridging_Header_h
#define Cluecose_Bridging_Header_h

#import "CameraGuard/CameraGuard.h"

#endif /* Cluecose_Bridging_Header_h */
