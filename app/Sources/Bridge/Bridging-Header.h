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
// Every header under Sources/Bridge/*.h must carry these markers. The region
// below is intentionally empty — this header declares nothing, it only
// re-exports the annotated bridge headers. C++/libtorrent types must never
// appear in anything imported here: the bridging header feeds Swift.
#import <Foundation/Foundation.h>
#import "LTSession.h"

NS_ASSUME_NONNULL_BEGIN

NS_ASSUME_NONNULL_END