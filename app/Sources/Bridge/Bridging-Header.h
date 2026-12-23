// Bridging header exposing Objective-C declarations to Swift.
// Referenced by SWIFT_OBJC_BRIDGING_HEADER in app/project.yml.
// $(SRCROOT) for this target resolves to app/, hence Sources/Bridge/...
//
// Both imports sit ABOVE the nullability markers, for two reasons:
//  1. Foundation must be processed first — it defines the
//     NS_ASSUME_NONNULL_BEGIN/END macros (an earlier draft put the markers
//     ahead of any import and failed with "unknown type name").
//  2. clang forbids #include/#import inside an assume-nonnull region
//     ("cannot #include files inside '#pragma clang assume_nonnull'").
//
// The markers satisfy the bridge audit (piece 2d Done criteria, re-checked
// by 2k): every header under Sources/Bridge/*.h must carry them. This header
// declares nothing — it only re-exports the annotated bridge headers — so the
// region below is intentionally empty; it would correctly apply to any
// declarations ever added directly here. C++/libtorrent types must never
// appear in anything imported here: the bridging header feeds Swift.
#import <Foundation/Foundation.h>
#import "LTSession.h"

NS_ASSUME_NONNULL_BEGIN

NS_ASSUME_NONNULL_END