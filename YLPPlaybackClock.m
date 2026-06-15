// YLPPlaybackClock.m  (anchor + extrapolation edition)
//
// ROOT CAUSE OF THE ORIGINAL BUG:
//   MediaController.timeElapsed is a Swift property that TIDAL updates periodically
//   (via timeElapsedDidChange KVO notifications), NOT continuously. When polled at
//   60fps it returns the same cached value between updates. The old code returned
//   that raw value directly from currentTime(), so the karaoke sweep never advanced
//   — it was frozen at whatever timeElapsed last reported. A pause/play cycle caused
//   TIDAL to fire timeElapsedDidChange, briefly updating the property and making the
//   sweep work for ~1 second before it froze again.
//
// FIX:
//   currentTime() now ALWAYS extrapolates from an anchor using the host monotonic
//   clock (CACurrentMediaTime), which advances smoothly at any frame rate:
//     position = anchorElapsed + (hostNow - anchorHost) * rate
//   The anchor is updated in resync() (every 0.5s) from the best available source
//   (MediaController.timeElapsed or MPNowPlayingInfoCenter). Crucially, the anchor
//   is only re-set when the raw reading actually CHANGES since the last read — if
//   the property is frozen, the extrapolation continues undisturbed.

#import "YLPPlaybackClock.h"
#import <MediaPlayer/MediaPlayer.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>

@interface YLPPlaybackClock ()
@property (nonatomic, readwrite) YLPClockSource source;
@property (nonatomic, weak)   id mediaController;       // cached, weak (re-resolves if torn down)
@property (nonatomic, assign) SEL timeElapsedSel;
@property (nonatomic, assign) ptrdiff_t delegateOff;    // existential timeElapsed derefs (off 0x20)
@property (nonatomic, assign) NSTimeInterval cachedLatency;   // sampled in resync, not per-frame

// Anchor state: the playback position at anchorHost (a host-monotonic timestamp).
// currentTime = anchorElapsed + (CACurrentMediaTime() - anchorHost) * rate.
@property (nonatomic, assign) double anchorElapsed;
@property (nonatomic, assign) CFTimeInterval anchorHost;
@property (nonatomic, assign) double rate;               // 0 = paused, 1 = playing
@property (nonatomic, assign) double lastRawTime;        // last raw reading (frozen detection)
@property (nonatomic, assign) BOOL  anchorValid;          // has a valid anchor been established?
@property (nonatomic, strong) NSTimer *poll;
@end

@implementation YLPPlaybackClock

+ (instancetype)shared {
    static YLPPlaybackClock *inst; static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [YLPPlaybackClock new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _timeElapsedSel = NSSelectorFromString(@"timeElapsed");
        _anchorHost = CACurrentMediaTime();
        _rate = 0;
        _anchorValid = NO;
        _lastRawTime = -1;
        NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:@"com.aspiro.TIDAL.youlyplus"];
        _userOffset = [d doubleForKey:@"syncOffset"];
    }
    return self;
}

#pragma mark - MediaController (primary source for anchoring)

// [[_TtC4WiMP15MediaController sharedInstance] timeElapsed] -> Double (seconds).
- (id)resolveController {
    id mc = self.mediaController;
    if (mc) return mc;
    Class cls = objc_getClass("_TtC4WiMP15MediaController");
    if (!cls) return nil;
    SEL shared = NSSelectorFromString(@"sharedInstance");
    if (![cls respondsToSelector:shared]) return nil;
    mc = ((id (*)(Class, SEL))objc_msgSend)(cls, shared);
    if (mc && [mc respondsToSelector:self.timeElapsedSel]) {
        self.mediaController = mc;
        // Resolve the offset of the existential that -timeElapsed dereferences. The
        // binary's -timeElapsed does `ldp x20,x21,[self+0x20]; ldr x23,[x21,#0x48]`
        // with NO nil check, so we must verify that 2-word class-existential is
        // non-empty before calling. The ObjC ivar named "delegate" sits at 0x20.
        ptrdiff_t off = 0x20;
        Ivar iv = class_getInstanceVariable(object_getClass(mc), "delegate");
        if (iv) off = ivar_getOffset(iv);
        self.delegateOff = off;
        return mc;
    }
    return nil;
}

- (BOOL)controllerTime:(double *)out {
    id mc = [self resolveController];
    if (!mc) return NO;
    // CRITICAL SAFETY: -timeElapsed (verified in the binary, 0x1007c7fc8) does:
    //     ldp x20, x21, [self + 0x20]   ; x20 = existential.object, x21 = witness table
    //     ldr x23, [x21, #0x48]         ; <- NO nil check on the witness table
    //     blr x23
    // At track start that existential (the ObjC-named `delegate` at +0x20) is empty,
    // so x21 == 0 and `ldr [x21+0x48]` faults — the "crashes 1-3s after play" bug.
    // NOTE: the previous gate used -getCurrentOutput, whose type encoding is `q16@0:8`
    // (it returns a long long route code, NOT an object), so nil-checking it as a
    // pointer was meaningless. We instead read the existential's two words directly and
    // require BOTH the object and witness-table pointers to be non-null before calling.
    if (self.delegateOff == 0) return NO;
    const uint8_t *raw = (const uint8_t *)(__bridge const void *)mc;
    void *exObject  = *(void * const *)(raw + self.delegateOff);
    void *exWitness = *(void * const *)(raw + self.delegateOff + sizeof(void *));
    if (exObject == NULL || exWitness == NULL) return NO;   // empty existential -> unsafe
    double t = ((double (*)(id, SEL))objc_msgSend)(mc, self.timeElapsedSel);
    if (!isfinite(t) || t < 0) return NO;
    *out = t;
    return YES;
}

#pragma mark - lifecycle

- (void)start {
    [self resync];
    if (!self.poll) {
        self.poll = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self
                                                   selector:@selector(resync) userInfo:nil repeats:YES];
        self.poll.tolerance = 0.1;
    }
}

- (void)stop { [self.poll invalidate]; self.poll = nil; }

#pragma mark - anchor update (called on start + every 0.5s by poll timer)

// Gathers a raw time reading from MediaController (primary) or NowPlaying (fallback),
// then updates the anchor IF the reading has actually changed since last read.
// When the raw property is frozen (doesn't advance between TIDAL's internal updates),
// the anchor is left untouched and the host-clock extrapolation in currentTime()
// continues to advance smoothly.
- (void)resync {
    CFTimeInterval now = CACurrentMediaTime();
    self.cachedLatency = [self outputLatency];   // sample here (0.5s cadence), not per-frame

    // ---- Gather raw readings from both sources ----
    double rawTime = -1;     // best available playback position
    double rawRate = -1;     // best available playback rate

    // Primary: MediaController.timeElapsed (exact, in-app).
    double mcTime;
    if ([self controllerTime:&mcTime] && mcTime > 0.01) {
        rawTime = mcTime;
        self.source = YLPClockMediaController;
    }

    // NowPlaying: always check for rate (play/pause detection); use as time fallback.
    NSDictionary *info = [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo;
    if (info.count) {
        NSNumber *rateN = info[MPNowPlayingInfoPropertyPlaybackRate];
        if (rateN) rawRate = rateN.doubleValue;
        if (rawTime < 0) {
            NSNumber *elapsedN = info[MPNowPlayingInfoPropertyElapsedPlaybackTime];
            if (elapsedN && elapsedN.doubleValue > 0.01) {
                rawTime = elapsedN.doubleValue;
                self.source = YLPClockNowPlaying;
            }
        }
    }

    if (rawTime < 0) return;   // no reading available yet — keep existing anchor

    // ---- Determine effective rate ----
    double effectiveRate;
    if (rawRate >= 0) {
        effectiveRate = rawRate;                          // NowPlaying rate is authoritative
    } else if (fabs(rawTime - _lastRawTime) > 0.05) {
        effectiveRate = 1.0;                              // raw time is advancing → playing
    } else {
        effectiveRate = _rate;                            // no info → keep current rate
    }

    // ---- Decide whether to re-anchor ----
    // We re-anchor (accept the raw reading as the new truth) when:
    //   1. No valid anchor yet (first reading).
    //   2. Playback rate changed (play↔pause transition) — must re-anchor with new rate.
    //   3. The raw time ACTUALLY CHANGED since last read — the property is live, so
    //      accept the fresher value to correct any drift.
    // We do NOT re-anchor when the raw time is frozen (unchanged since last read).
    // This is the critical fix: a frozen property must not reset the extrapolation.
    BOOL reanchor = NO;
    if (!_anchorValid) {
        reanchor = YES;
    } else if (fabs(effectiveRate - _rate) > 0.01) {
        reanchor = YES;
    } else if (fabs(rawTime - _lastRawTime) > 0.05) {
        reanchor = YES;
    }

    if (reanchor) {
        _anchorElapsed = rawTime;
        _anchorHost = now;
        _rate = effectiveRate;
        _anchorValid = YES;
    }

    _lastRawTime = rawTime;
}

#pragma mark - read (called every display-link frame — MUST be O(1))

// Always extrapolates from the anchor using the host monotonic clock.
// This guarantees smooth, continuously advancing time at any frame rate,
// independent of whether the underlying property is frozen or live.
- (NSTimeInterval)currentTime {
    if (!_anchorValid) {
        return self.userOffset + self.cachedLatency;
    }
    CFTimeInterval now = CACurrentMediaTime();
    double f = _anchorElapsed + (now - _anchorHost) * _rate;
    return f + self.userOffset + self.cachedLatency;
}

// Mirrors the userscript's `+ audioCtx.outputLatency`: the playhead is the decode
// position; the listener hears it ~outputLatency later (small wired, larger over
// Bluetooth), so we advance the highlight by that much to land on what's audible.
- (NSTimeInterval)outputLatency {
    @try {
        AVAudioSession *s = [AVAudioSession sharedInstance];
        NSTimeInterval l = s.outputLatency;
        return (isfinite(l) && l > 0 && l < 1.0) ? l : 0;   // sane bound
    } @catch (__unused NSException *e) { return 0; }
}

- (void)setUserOffset:(NSTimeInterval)userOffset {
    _userOffset = userOffset;
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:@"com.aspiro.TIDAL.youlyplus"];
    [d setDouble:userOffset forKey:@"syncOffset"];
}

@end
