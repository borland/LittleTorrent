// Bridging header exposing Objective-C declarations to Swift.
// Referenced by SWIFT_OBJC_BRIDGING_HEADER in app/project.yml; $(SRCROOT)
// for this target resolves to app/, hence Sources/Bridge/...
//
// Both imports sit ABOVE the nullability markers: Foundation defines the
// NS_ASSUME_NONNULL_BEGIN/END macros, and clang forbids #import inside an
// assume-nonnull region.
//
// This header declares nothing; it only re-exports the annotated bridge
// headers, which must each carry these markers. C++/libtorrent types must
// never appear here: the bridging header feeds Swift.
#import <Foundation/Foundation.h>
#import "LTSession.h"

NS_ASSUME_NONNULL_BEGIN

NS_ASSUME_NONNULL_END