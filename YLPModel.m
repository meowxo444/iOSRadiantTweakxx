#import "YLPModel.h"

@implementation YLPLine
@end

@implementation YLPResult
@end

@implementation YLPSongInfo
- (NSString *)cacheKey {
    NSString *t = self.title ?: @"";
    NSString *a = self.artist ?: @"";
    // Bucket duration to 2s so tiny metadata jitter doesn't fragment the cache
    // (mirrors the userscript's durationBucket de-dup intent).
    long bucket = self.duration > 0 ? (long)llround(self.duration / 2.0) : 0;
    return [NSString stringWithFormat:@"%@|%@|%ld", t.lowercaseString, a.lowercaseString, bucket];
}
@end
