#import "SmokeBridge.h"

#include <libtorrent/version.hpp>

@implementation SmokeBridge

+ (NSString *)libtorrentVersion
{
    return [NSString stringWithUTF8String:libtorrent::version()];
}

@end