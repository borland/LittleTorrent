#import <Foundation/Foundation.h>

// Smoke test shim (piece 1i): proves the Swift -> Objective-C++ -> libtorrent
// chain works. Carries no architectural weight.
//
// Nullability is annotated (piece 2c): without it, clang imports the method
// into Swift as String?, leaking optionality into the engine surface. Every
// bridge header from here on must be annotated the same way.
NS_ASSUME_NONNULL_BEGIN

@interface SmokeBridge : NSObject

// Always returns libtorrent's version string (e.g. "2.1.3.0"); never nil.
+ (NSString * _Nonnull)libtorrentVersion;

@end

NS_ASSUME_NONNULL_END