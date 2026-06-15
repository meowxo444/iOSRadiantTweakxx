// YLPKaraokeDriver.m
#import "YLPKaraokeDriver.h"
#import "YLPKaraokeLineView.h"
#import "YLPPlaybackClock.h"
#import "YLPController.h"
#import "YLPModel+Words.h"
#import "YLPModeButton.h"
#import "YLPSafe.h"
#import <objc/runtime.h>
#import <malloc/malloc.h>
#import <QuartzCore/QuartzCore.h>   // CACurrentMediaTime

// Defined in Tweak.xm: clears the de-dupe signature and re-injects our lyrics into the
// visible LyricsScene. Called when we detect the native cells aren't showing our array
// (the "override" overlap) so we can self-heal instead of needing the manual sync button.
extern void ylp_reinject_visible(void);

static const NSInteger kKaraokeViewTag = 0x594C504B;   // 'YLPK'
static const void *kYLPIdentKey = &kYLPIdentKey;        // assoc key: configured line identity
static const ptrdiff_t kCellLabelOffset = 0x8;          // LyricsCollectionViewCell.label (7555)
static const ptrdiff_t kFocusedPositionOffset = 0x128;  // LyricsScene.focusedPosition (7555)
static const ptrdiff_t kCollectionViewOffset  = 0xd8;   // LyricsScene.collectionView (7555)

typedef NS_ENUM(NSInteger, YLPLineState) { YLPLineFuture = 0, YLPLineActive, YLPLinePast };

@interface YLPKaraokeDriver ()
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic, weak)   id scene;                 // current LyricsScene
@property (nonatomic, weak)   UICollectionView *collectionView;
@property (nonatomic, strong) YLPResult *result;        // lines+words for current track
@property (nonatomic, assign) double lastTime;          // last clock reading (seek detection)
@property (nonatomic, assign) NSInteger seekEpoch;      // bumped on backward jumps
@property (nonatomic, copy)   NSString *resultCacheKey;  // track cache-key when result was set
// Self-heal state for the "override" overlap (native cells not showing our array).
@property (nonatomic, assign) CFTimeInterval lastReinjectHost;  // throttle forced re-injects
@property (nonatomic, assign) NSInteger reinjectAttempts;       // cap forced re-injects per track
@property (nonatomic, copy)   NSString *reinjectTrackKey;       // track these attempts belong to
@end

@implementation YLPKaraokeDriver

+ (instancetype)shared {
    static YLPKaraokeDriver *inst; static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [YLPKaraokeDriver new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        // Read initial state from the mode system (not the old wordByWord key).
        _enabled = YLPWordSyncEnabled();
        _granularity = YLPIsSyllableMode() ? 1 : 0;
        // The fetch is async and usually finishes AFTER the lyrics scene has appeared.
        // sceneDidAppear: would then see no word data and never start the sweep loop —
        // that was "no syllable sync until I scroll". Listen for completion and start
        // the loop the moment words are available for a visible scene.
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(lyricsDidBecomeReady)
                                                     name:kYLPLyricsReadyNotification
                                                   object:nil];
        // When the track changes, clear our cached result so we don't keep sweeping
        // with the previous track's word timings.
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(trackDidChange:)
                                                     name:kYLPCurrentTrackChangedNotification
                                                   object:nil];
        // React to user-driven mode changes (the floating button).
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleModeChange)
                                                     name:kYLPModeChangedNotification
                                                   object:nil];
    }
    return self;
}

#pragma mark - ivar helpers (crash-safe)

// CRASH-SAFE collection-view lookup on a LyricsScene (UIViewController subclass).
// Tries runtime ivar → validated offset → view-hierarchy search. Version-independent.
static UICollectionView *ylpFindCollectionView(id scene) {
    if (!scene || ![scene isKindOfClass:[UIViewController class]]) return nil;
    return YLPFindCollectionView((UIViewController *)scene);
}

// CRASH-SAFE label lookup on a lyrics collection-view cell. Tries runtime ivar →
// validated offset → contentView subview search. Version-independent.
static UILabel *ylpFindCellLabel(UICollectionViewCell *cell) {
    return YLPFindCellLabel(cell);
}

// focusedPosition is a primitive Swift Int — read the raw bytes at its offset.
// Validates the offset is within the object's malloc allocation first.
static NSInteger focusedPosition(id scene) {
    if (!scene) return -1;
    ptrdiff_t off = kFocusedPositionOffset;
    Ivar iv = class_getInstanceVariable(object_getClass(scene), "focusedPosition");
    if (iv) off = ivar_getOffset(iv);
    void *raw = (__bridge void *)scene;
    // Safety: ensure the offset is within the object's heap allocation, so a
    // wrong offset can't read past the allocation boundary (segfault).
    size_t allocSize = malloc_size(raw);
    if (allocSize > 0 && (size_t)(off + sizeof(NSInteger)) > allocSize) return -1;
    return *(NSInteger *)((uint8_t *)raw + off);
}

#pragma mark - lifecycle

- (void)sceneDidAppear:(id)scene {
    // ALWAYS capture the scene + collection view, even when word sync is disabled.
    // If we bail early here, handleModeChange has no scene to redecorate when the
    // user later switches to Word/Syllable mode.
    self.scene = scene;
    self.collectionView = ylpFindCollectionView(scene);
    [self refreshResult];
    if (!self.enabled) return;   // nothing else to do in Line/Off mode
    // Keep the scene/collectionView references even if word data hasn't arrived yet, so
    // -lyricsDidBecomeReady can start the loop once the async fetch resolves. Only run
    // the loop now if words are already available.
    [self startLoopIfReady];
}

// Called (main thread) when an async fetch resolves. If our (now possibly populated)
// result has word timing and a scene is on screen, start the sweep — this is what was
// missing, causing "no syllable sync until I scroll".
- (void)lyricsDidBecomeReady {
    if (!self.enabled || !self.scene) return;
    [self refreshResult];
    if (!self.collectionView)
        self.collectionView = ylpFindCollectionView(self.scene);
    [self startLoopIfReady];
}

// Called when the track changes (before new lyrics are fetched). Clear our cached
// result so we don't sweep with stale word timings from the previous track.
- (void)trackDidChange:(__unused NSNotification *)n {
    self.result = nil;
    self.resultCacheKey = nil;
    self.lastTime = 0;
    self.seekEpoch++;
    // If the loop is running with stale data, stop it. It will restart when the
    // new lyrics resolve (lyricsDidBecomeReady) or when a cell is decorated.
    if (self.link && ![self resultHasAnyWords]) {
        [self stopLoop];
        [YLPPlaybackClock.shared stop];
    }
}

/// Refresh self.result from the controller, but only if the track has actually
/// changed (compare cache keys). This prevents unnecessary work when the same
/// track's notification fires multiple times.
- (void)refreshResult {
    YLPResult *current = [[YLPController shared] currentLines];
    // Always update: the controller may have a newer result for the same track
    // (e.g. higher-quality lyrics from a second provider) or nil for a new track.
    self.result = current;
}

- (void)startLoopIfReady {
    if (self.scene && self.collectionView && [self resultHasAnyWords]) {
        [YLPPlaybackClock.shared start];
        [self startLoop];
    } else {
        [self stopLoop];
        // Don't stop the playback clock here — the scene may have appeared but
        // the fetch hasn't completed yet. The clock should keep running so it's
        // ready when lyrics arrive.
    }
}

- (void)sceneDidDisappear:(id)scene {
    if (self.scene == scene) {
        [self stopLoop];
        [YLPPlaybackClock.shared stop];   // stop the polling timer to avoid resource waste
        self.scene = nil;
        self.collectionView = nil;
    }
}

#pragma mark - mode change (user-driven)

// Called when the user taps the mode button. Updates enabled/granularity from the
// new mode and immediately applies the visual change:
//   Word/Syllable → redecorate all visible cells + start sweep loop
//   Line/Off      → remove all karaoke overlays, un-hide native labels, stop loop
- (void)handleModeChange {
    BOOL wasEnabled = self.enabled;
    self.enabled = YLPWordSyncEnabled();
    self.granularity = YLPIsSyllableMode() ? 1 : 0;
    NSLog(@"[YouLy+] driver mode change: enabled=%d gran=%ld", self.enabled, (long)self.granularity);

    if (!self.scene) return;   // no visible scene — nothing to update visually

    UICollectionView *cv = self.collectionView;
    if (!cv) cv = self.collectionView = ylpFindCollectionView(self.scene);
    if (!cv) return;

    if (!self.enabled) {
        // Switching to Line or Off: strip karaoke overlays, reveal native labels.
        [self stopLoop];
        [YLPPlaybackClock.shared stop];
        for (UICollectionViewCell *cell in [cv.visibleCells copy]) {
            UILabel *label = ylpFindCellLabel(cell);
            [self removeKaraokeFromCell:cell restoringLabel:label];
        }
        NSLog(@"[YouLy+] removed karaoke overlays (%lu visible cells)", (unsigned long)cv.visibleCells.count);
    } else {
        // Switching to Word or Syllable: force-redecorate all visible cells so
        // they get fresh karaoke views at the new granularity.
        [self refreshResult];
        if (!self.result || self.result.lines.count == 0) return;
        for (UICollectionViewCell *cell in [cv.visibleCells copy]) {
            NSIndexPath *ip = [cv indexPathForCell:cell];
            if (!ip) continue;
            // Clear the identity so decorateCell re-runs setText (new granularity).
            UIView *kv = [cell.contentView viewWithTag:kKaraokeViewTag];
            if (kv) objc_setAssociatedObject(kv, kYLPIdentKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [self decorateCell:cell index:ip.item scene:self.scene];
        }
        // Ensure the sweep loop is running.
        [YLPPlaybackClock.shared start];
        [self startLoop];
        NSLog(@"[YouLy+] redecorated cells for word sync");
    }
}

- (BOOL)resultHasAnyWords {
    for (YLPLine *l in self.result.lines) if (l.hasWords) return YES;
    return NO;
}

- (void)startLoop {
    if (self.link) return;
    self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick)];
    if (@available(iOS 15.0, *)) self.link.preferredFrameRateRange = CAFrameRateRangeMake(30, 60, 60);
    [self.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)stopLoop {
    [self.link invalidate];
    self.link = nil;
}

#pragma mark - decoration

- (void)decorateCell:(UICollectionViewCell *)cell index:(NSInteger)index scene:(id)scene {
    if (!self.enabled || !cell) return;

    // Always refresh result from the controller — fixes the stale-result bug where
    // the driver kept using the previous track's word timings after a track change.
    [self refreshResult];

    if (index < 0 || index >= (NSInteger)self.result.lines.count) return;
    YLPLine *line = self.result.lines[index];

    // Bootstrap loop state from here: decorate is the one moment that always runs when a
    // karaoke cell exists (inject, appear, OR scroll). Wiring the loop start to this —
    // not just to viewDidAppear:/notifications — guarantees the sweep runs even when the
    // fetch resolves long after the scene appeared (the "no sync until I scroll" case).
    if (scene) self.scene = scene;
    if (!self.collectionView)
        self.collectionView = ylpFindCollectionView(scene);

    UILabel *nativeLabel = ylpFindCellLabel(cell);
    if (![nativeLabel isKindOfClass:[UILabel class]]) return;

    // If this line has no word data, leave the native label alone (native line-only).
    if (!line.hasWords) {
        [self removeKaraokeFromCell:cell restoringLabel:nativeLabel];
        return;
    }

    // DESYNC GUARD (fixes the "lyrics override" overlap):
    // We overlay OUR line `index` onto this cell, but the cell was laid out by TIDAL from
    // whatever array is actually loaded. If our override hasn't taken (TIDAL still shows
    // its OWN catalog lyrics, or re-asserted them), the cell's native text differs from
    // our line — drawing our bright overlay on top then produces two mismatched texts
    // stacked (exactly what the recording shows). Detect that here: if the cell's native
    // text clearly differs from our line, DON'T draw the mismatched overlay (leave the
    // native label visible so at least one consistent text shows), and force a clean
    // re-inject so our array becomes the source of truth. Throttled + capped so a build
    // where the write genuinely can't take never loops on reloadData.
    if ([self nativeLabel:nativeLabel divergesFromLine:line.text]) {
        [self removeKaraokeFromCell:cell restoringLabel:nativeLabel];
        [self requestReinjectForTrack:[self currentResultKey]];
        return;
    }

    YLPKaraokeLineView *kv = [cell.contentView viewWithTag:kKaraokeViewTag];
    if (!kv) {
        kv = [[YLPKaraokeLineView alloc] initWithFrame:nativeLabel.frame];
        kv.tag = kKaraokeViewTag;
        kv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [cell.contentView addSubview:kv];
    }
    kv.frame = nativeLabel.frame;

    UIColor *active = UIColor.whiteColor;
    UIColor *inactive = [self inactiveColorFromLabel:nativeLabel];
    NSString *text = line.text ?: nativeLabel.text;

    // IDEMPOTENT: only re-run setText (which resets the sweep) when this cell now shows
    // a DIFFERENT line. UIKit re-issues cellForItem on every reloadData and during
    // scroll; without this guard the active line is rebuilt every frame and the sweep
    // can never advance past its first syllable ("overrides itself too much").
    NSString *ident = [NSString stringWithFormat:@"%ld\x01%@", (long)index, text ?: @""];
    NSString *prev  = objc_getAssociatedObject(kv, kYLPIdentKey);
    BOOL changed = ![ident isEqualToString:prev];
    if (changed) {
        // Copy TIDAL's exact text styling so our rendering is indistinguishable from the
        // native lyric line: font, paragraph style (alignment + line spacing), kerning.
        // Prefer the native label's attributedText attributes; fall back to font/align.
        NSDictionary *tmpl = nil;
        if (nativeLabel.attributedText.length) {
            tmpl = [nativeLabel.attributedText attributesAtIndex:0 effectiveRange:NULL];
        }
        // Source text from OUR timed line, not the native label: guarantees the glyphs
        // line up with the word/syllable ranges.
        [kv setText:text
              words:line.words
           template:tmpl
               font:nativeLabel.font ?: [UIFont boldSystemFontOfSize:24]
          alignment:nativeLabel.textAlignment
      inactiveColor:inactive
        activeColor:active];
        objc_setAssociatedObject(kv, kYLPIdentKey, ident, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    nativeLabel.hidden = YES;                 // hide TIDAL's default lyric text; we draw it now
    objc_setAssociatedObject(cell, _cmd, @(index), OBJC_ASSOCIATION_RETAIN_NONATOMIC);  // remember index

    // GUARANTEE the sweep loop is armed. Decorate runs exactly when a word-timed line
    // becomes visible, so this removes any dependence on notification ordering between
    // "lyrics ready" and "cells created" — the real cause of "no sync until I scroll".
    self.scene = scene ?: self.scene;
    if (!self.collectionView) {
        UIView *v = cell; while (v && ![v isKindOfClass:[UICollectionView class]]) v = v.superview;
        if ([v isKindOfClass:[UICollectionView class]]) self.collectionView = (UICollectionView *)v;
        if (!self.collectionView) self.collectionView = ylpFindCollectionView(self.scene);
    }
    [YLPPlaybackClock.shared start];
    [self startLoop];

    // Force a state re-apply only when content changed; otherwise let the tick loop
    // continue the in-progress sweep untouched.
    [self applyStateToCell:cell index:index time:[YLPPlaybackClock.shared currentTime] force:changed];
}

// A stable key for the current result so re-inject attempts reset when the track (or the
// resolved lyrics) change. Mirrors the inject-side de-dupe signature.
- (NSString *)currentResultKey {
    YLPResult *r = self.result ?: [[YLPController shared] currentLines];
    if (!r || r.lines.count == 0) return @"";
    return [NSString stringWithFormat:@"%@|%lu|%@", r.source ?: @"",
            (unsigned long)r.lines.count, r.lines.firstObject.text ?: @""];
}

// Reduce a string to lowercase letters+digits (ignores punctuation/spaces/case) for a
// tolerant comparison between our line text and the cell's native text.
static NSString *ylpAlnumCore(NSString *s) {
    if (s.length == 0) return @"";
    NSCharacterSet *alnum = [NSCharacterSet alphanumericCharacterSet];
    NSUInteger n = s.length;
    unichar *buf = (unichar *)malloc(sizeof(unichar) * n);
    [s getCharacters:buf range:NSMakeRange(0, n)];
    NSMutableString *o = [NSMutableString stringWithCapacity:n];
    for (NSUInteger k = 0; k < n; k++)
        if ([alnum characterIsMember:buf[k]])
            [o appendString:[[NSString stringWithCharacters:&buf[k] length:1] lowercaseString]];
    free(buf);
    return o;
}

// YES when the cell's native label is showing text that is clearly NOT our line (i.e.
// our override hasn't taken). Empty native text is treated as "not diverging" (the cell
// just hasn't been text-configured yet; overlaying our text is safe).
- (BOOL)nativeLabel:(UILabel *)label divergesFromLine:(NSString *)mine {
    NSString *native = label.text;
    if (native.length == 0 || mine.length == 0) return NO;
    NSString *a = ylpAlnumCore(native), *b = ylpAlnumCore(mine);
    if (a.length == 0 || b.length == 0) return NO;
    if ([a isEqualToString:b]) return NO;
    // Tolerate a prefix relationship (native may truncate/ellipsize); only treat as a
    // real divergence when neither is a prefix of the other.
    if ([a hasPrefix:b] || [b hasPrefix:a]) return NO;
    return YES;
}

// Force a clean re-injection so the native cells are rebuilt from OUR array — automating
// the manual "sync" fix. Throttled to once per 0.6s and capped at 3 attempts per track so
// a build where the write can't take never loops on reloadData.
- (void)requestReinjectForTrack:(NSString *)trackKey {
    if (![trackKey isEqualToString:self.reinjectTrackKey]) {
        self.reinjectTrackKey = trackKey;   // new track/result -> reset the attempt budget
        self.reinjectAttempts = 0;
    }
    if (self.reinjectAttempts >= 3) return;                 // give up: show native lyrics
    CFTimeInterval now = CACurrentMediaTime();
    if (now - self.lastReinjectHost < 0.6) return;          // throttle
    self.lastReinjectHost = now;
    self.reinjectAttempts++;
    NSLog(@"[YouLy+] override desync detected -> forcing re-inject (attempt %ld)", (long)self.reinjectAttempts);
    ylp_reinject_visible();
}

- (UIColor *)inactiveColorFromLabel:(UILabel *)label {
    // TIDAL dims inactive lines; reuse the label's own colour when it's already dim,
    // else a sensible dim-white that matches the stock look.
    UIColor *c = label.textColor ?: UIColor.whiteColor;
    CGFloat w = 1, a = 1; [c getWhite:&w alpha:&a];
    if (a < 0.85) return c;                       // already a dim colour
    return [UIColor colorWithWhite:1.0 alpha:0.30];
}

- (void)removeKaraokeFromCell:(UICollectionViewCell *)cell restoringLabel:(UILabel *)label {
    UIView *kv = [cell.contentView viewWithTag:kKaraokeViewTag];
    if (kv) [kv removeFromSuperview];
    if (label) label.hidden = NO;
}

#pragma mark - per-frame sweep

- (void)tick {
    // Safety: if mode was switched to Line/Off between frames, stop immediately.
    if (!self.enabled) { [self stopLoop]; return; }

    UICollectionView *cv = self.collectionView;
    if (!cv) {
        // Don't kill the loop on a transient nil (the weak ref can drop during
        // transitions). Try to re-acquire from the scene; only stop if the scene is
        // also gone. Permanently stopping here was a way the sweep could die silently.
        if (self.scene) cv = self.collectionView = ylpFindCollectionView(self.scene);
        if (!cv) { if (!self.scene) [self stopLoop]; return; }
    }

    // Refresh result from the controller each tick. This is cheap (just a pointer
    // read) and ensures we always sweep against the correct track's word timings,
    // even if a track change happened without triggering trackDidChange:.
    [self refreshResult];

    // If there are no lines at all (track changed, no lyrics yet), stop the loop.
    if (!self.result || self.result.lines.count == 0) {
        [self stopLoop];
        return;
    }

    double t = [YLPPlaybackClock.shared currentTime];     // live, exact (MediaController.timeElapsed)

    // Seek / restart detection: if the playhead jumps backward, reset per-line fill
    // memory so masks re-fill from the new position instead of staying stuck full.
    if (t < self.lastTime - 0.30) self.seekEpoch++;
    self.lastTime = t;

    // Which line is "current" is TIDAL's call: read its focusedPosition so the swept
    // line is exactly the line TIDAL has scrolled/centered. The clock then drives only
    // the sweep WITHIN that line — it can never run several lines ahead of the scroll.
    // Pick the active line from OUR exact clock (60 Hz) rather than native
    // focusedPosition (updated on TIDAL's coarser internal timer, so it visibly lags).
    // Both are computed from the same line start-times, so they agree; the clock is just
    // more responsive. We reconcile with native focus only as a sanity bound: if they
    // disagree by more than one line (e.g. provider timestamps slightly off vs. the
    // line TIDAL actually centered), defer to native so the sweep can't land far from
    // the centered line.
    NSInteger clockIdx  = [self activeIndexForTime:t];
    NSInteger nativeIdx = focusedPosition(self.scene);
    NSInteger activeIdx = clockIdx;
    if (nativeIdx >= 0 && labs((long)(clockIdx - nativeIdx)) > 1) activeIdx = nativeIdx;
    if (activeIdx < 0) activeIdx = nativeIdx;

    for (UICollectionViewCell *cell in cv.visibleCells) {
        NSIndexPath *ip = [cv indexPathForCell:cell];
        if (!ip) continue;
        // Keep TIDAL's native lyric label suppressed every frame: cell reuse or the
        // native focus state can re-show it, which would flicker beneath our sweep.
        UIView *kvv = [cell.contentView viewWithTag:kKaraokeViewTag];
        if ([kvv isKindOfClass:[YLPKaraokeLineView class]]) {
            YLPKaraokeLineView *kv = (YLPKaraokeLineView *)kvv;
            UILabel *nativeLabel = ylpFindCellLabel(cell);
            if ([nativeLabel isKindOfClass:[UILabel class]]) {
                // Follow the native label's frame every frame (TIDAL scrolls/repositions
                // the active line) so our overlay stays locked over the native slot.
                if (!CGRectEqualToRect(kv.frame, nativeLabel.frame)) kv.frame = nativeLabel.frame;
                if (!nativeLabel.hidden) nativeLabel.hidden = YES;   // keep TIDAL's text suppressed
            }
        }
        [self applyStateToCell:cell index:ip.item time:t force:NO activeIndex:activeIdx];
    }
}

- (NSInteger)activeIndexForTime:(double)t {
    NSArray<YLPLine *> *lines = self.result.lines;
    NSInteger idx = -1;
    for (NSInteger i = 0; i < (NSInteger)lines.count; i++) {
        if (t >= lines[i].startTime) idx = i; else break;
    }
    return idx;
}

- (void)applyStateToCell:(UICollectionViewCell *)cell index:(NSInteger)index time:(double)t force:(BOOL)force {
    [self applyStateToCell:cell index:index time:t force:force activeIndex:[self activeIndexForTime:t]];
}

- (void)applyStateToCell:(UICollectionViewCell *)cell index:(NSInteger)index time:(double)t
                   force:(BOOL)force activeIndex:(NSInteger)activeIdx {
    YLPKaraokeLineView *kv = [cell.contentView viewWithTag:kKaraokeViewTag];
    if (!kv) return;

    YLPLineState state = (index < activeIdx) ? YLPLinePast
                       : (index > activeIdx) ? YLPLineFuture : YLPLineActive;

    if (state == YLPLineActive) {
        [kv updateFillForTime:t granularity:(YLPKaraokeGranularity)self.granularity];
    } else {
        // TIDAL keeps only the CURRENT line bright; past and future lines are both dim.
        // (We do not keep past lines lit — that "wall of white" is the karaoke look,
        //  not TIDAL's.) Re-apply only on state change to avoid per-frame work.
        NSNumber *last = objc_getAssociatedObject(kv, @selector(applyStateToCell:index:time:force:activeIndex:));
        if (force || last.integerValue != state) {
            [kv setFullyFilled:NO];   // dim
            objc_setAssociatedObject(kv, @selector(applyStateToCell:index:time:force:activeIndex:),
                                     @(state), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
}

@end
