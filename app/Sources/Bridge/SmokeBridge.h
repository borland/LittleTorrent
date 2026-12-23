#import <Foundation/Foundation.h>

// Smoke test shim (piece 1i): proves the Swift -> Objective-C++ -> libtorrent
// chain works. Carries no architectural weight.
@interface SmokeBridge : NSObject

+ (NSString *)libtorrentVersion;

@end