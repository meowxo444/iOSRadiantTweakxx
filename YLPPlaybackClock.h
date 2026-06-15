// YLPPlaybackClock.h — frame-accurate playback position for the syllable sweep.
//
// PRIMARY (in-app, exact): [[_TtC4WiMP15MediaController sharedInstance] timeElapsed]
// — the very Double TIDAL feeds its own lyric sync (verified: native
// timeElapsedDidChange… reads `[MediaController timeElapsed]`, which delegates to the
// live audio output's position). Polling it each display-link frame gives smooth,
// zero-skew time. No MPNowPlayingInfo guesswork, no extrapolation delay.
//
// FALLBACK (only if the controller can't be reached): MPNowPlayingInfoCenter elapsed
// + (now-anchor)*rate, re-anchored on seek/rate change.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, YLPClockSource) {
    YLPClockNone = 0,
    YLPClockMediaController,   // exact, live
    YLPClockNowPlaying,        // fallback
};

@interface YLPPlaybackClock : NSObject
+ (instancetype)shared;

- (void)start;
- (void)stop;

/// Current playback position in seconds. Call this every frame; it's cheap.
- (NSTimeInterval)currentTime;

/// Which source the last -currentTime came from (for diagnostics/UI).
@property (nonatomic, readonly) YLPClockSource source;

/// Manual fine-tune (seconds). Persisted to NSUserDefaults (syncOffset).
@property (nonatomic, assign) NSTimeInterval userOffset;

/// Re-read state now (call on track change / scene appear).
- (void)resync;
@end

NS_ASSUME_NONNULL_END
