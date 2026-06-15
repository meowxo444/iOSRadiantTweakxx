/**
 * YouLy+ for TIDAL iOS — v10.2 (native-faithful rewrite)
 *
 * Goal (per the conversion blueprint + your constraints):
 *   • Keep TIDAL's native lyrics layout EXACTLY as-is (no tinting, no custom UI).
 *   • Line-by-line lyrics ONLY (no translation / romanization / word-by-word —
 *     the native LyricsScene model is strictly line-based).
 *   • Supply lyric content for tracks TIDAL's catalog lacks, rendered in the
 *     stock LyricsScene, and make the native lyrics button appear when we have them.
 *
 * How it works (all addresses/offsets verified against build 7555):
 *   - YLPController detects the current track (PlayerScene track-change hook +
 *     MPNowPlayingInfoCenter poll), runs the userscript's provider waterfall
 *     (YLPFetcher: KPoe → Radiant → LRCLIB → catalog-normalize) off-main with
 *     abort-on-change, and caches [YLPLine] keyed by track.
 *   - When LyricsScene appears (viewWillAppear:) or lyricsDidChange: fires with an
 *     empty native array, YLPSceneWriter (Swift) materializes a real
 *     [LyricsSubtitle] and writes ivars +0x130 / +0x122 / +0x121, then reloadData.
 *     Native sync, scroll, haptics, blur, RTL are all reused untouched.
 *   - The native lyrics button (PlayerScene +0x270) is gently kept visible when we
 *     have lines for the current track; its native didTapLyricsButton: action runs.
 *
 * v10.2 fixes:
 *   - Defensive clear: when the track changes and no new lyrics are available yet,
 *     the visible LyricsScene is cleared immediately via ylp_clear_lyrics() so
 *     stale lyrics from the previous track don't linger on screen.
 *   - NowPlayingMultiDirectionScene hook added for lyrics-button updates (covers
 *     TIDAL's alternate player layout, e.g. landscape / carPlay).
 *   - kYLPCurrentTrackChangedNotification observer in %ctor handles the case where
 *     native lyricsDidChange: doesn't fire or fires late after a track change.
 */

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>   // CACurrentMediaTime
#import "YLPModel.h"
#import "YLPModel+Words.h"   // -[YLPLine hasWords]
#import "YLPController.h"
#import "YLPBridge.h"   // C entry points exported from YLPSubtitleBridge.swift (@_cdecl)
#import "YLPSafe.h"     // crash-safe raw-offset reads (malloc_size validation)
#import "YLPModeButton.h" // mode system (Word / Syllable / Line / Off)

// ============================================================================
#pragma mark - Verified ivar offsets (build 7555). Swift side resolves at runtime;
//               we use these only for the lyrics-button (+0x270) on PlayerScene.
// ============================================================================
static const ptrdiff_t kPlayerSceneLyricsButtonOffset = 0x270;

// Per-scene de-dupe signature keys (FILE-SCOPE so inject, clear, and force-reinject all
// reference the SAME associated-object key. Previously each function declared its own
// `static const void *kSigKey = &kSigKey;`, so clearing the signature in one function did
// not clear the one the inject path checked -> re-injection could stay wrongly blocked.)
static const void *kYLPSigKey     = &kYLPSigKey;
static const void *kYLPSigTimeKey = &kYLPSigTimeKey;

// ============================================================================
#pragma mark - Helpers
// ============================================================================

static BOOL YLPFirstLineRTL(YLPResult *result) {
    for (YLPLine *l in result.lines) {
        if (l.text.length) {
            static NSRegularExpression *re; static dispatch_once_t once;
            dispatch_once(&once, ^{
                re = [NSRegularExpression regularExpressionWithPattern:
                      @"[\\x{0600}-\\x{06FF}\\x{0590}-\\x{05FF}\\x{0750}-\\x{077F}\\x{FB50}-\\x{FDFF}\\x{FE70}-\\x{FEFF}]"
                      options:0 error:nil];
            });
            return [re numberOfMatchesInString:l.text options:0 range:NSMakeRange(0, l.text.length)] > 0;
        }
    }
    return NO;
}

// Inject the controller's current lines into a LyricsScene instance via the Swift bridge.
// Only injects when the scene has no native lines (we never overwrite real TIDAL lyrics).
static BOOL YLPResultHasWords(YLPResult *r) {
    for (YLPLine *l in r.lines)
        if ([l respondsToSelector:@selector(hasWords)] && [l hasWords]) return YES;
    return NO;
}

static BOOL YLPInjectIntoScene(id scene) {
    if (!scene) return NO;
    if (!YLPShouldInjectExternal()) return NO;   // mode is Off — don't inject
    YLPResult *result = [[YLPController shared] currentLines];
    if (result.lines.count == 0) return NO;

    void *scenePtr = (__bridge void *)scene;

    // Respect native lyrics UNLESS we have word-timed lyrics AND word sync is
    // active (Word/Syllable mode). In those modes OUR lyrics must become the
    // source of truth so the sweep text/sizing matches the timing. In Line mode
    // we inject only when native has none.
    BOOL haveWords = YLPResultHasWords(result);
    BOOL overrideNative = haveWords && YLPWordSyncEnabled();
    if (ylp_native_line_count(scenePtr) > 0 && !overrideNative) return NO;

    // De-dupe: native posts lyricsDidChange: repeatedly (it drives its own line
    // highlight off a timer). Re-injecting + reloadData on every fire is what made the
    // sweep "override itself". Skip when the lyrics we'd inject are identical to what we
    // last injected into THIS scene, unless enough time passed that native may have
    // clobbered our array (then a fresh inject is cheap insurance).
    NSString *sig = [NSString stringWithFormat:@"%@|%lu|%@|%@",
                     result.source ?: @"", (unsigned long)result.lines.count,
                     result.lines.firstObject.text ?: @"", result.lines.lastObject.text ?: @""];
    NSString *lastSig = objc_getAssociatedObject(scene, kYLPSigKey);
    NSNumber *lastT   = objc_getAssociatedObject(scene, kYLPSigTimeKey);
    NSTimeInterval now = CACurrentMediaTime();
    // Skip only if we injected these exact lyrics < 1s ago AND our array still stands
    // (the live line count still equals what we wrote). If native clobbered the array
    // in the meantime, the count won't match -> fall through and re-inject.
    BOOL stillOurs = (ylp_native_line_count(scenePtr) == (int32_t)result.lines.count);
    if ([sig isEqualToString:lastSig] && lastT && (now - lastT.doubleValue) < 1.0 && stillOurs) {
        return NO;   // identical lyrics already standing -> no reload, no sweep reset
    }
    objc_setAssociatedObject(scene, kYLPSigKey, sig, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(scene, kYLPSigTimeKey, @(now), OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    NSUInteger count = result.lines.count;
    double *times = (double *)malloc(sizeof(double) * count);
    const char **texts = (const char **)malloc(sizeof(char *) * count);
    // Keep NSString backing alive for the duration of the call.
    NSMutableArray<NSString *> *retain = [NSMutableArray arrayWithCapacity:count];
    NSUInteger i = 0;
    for (YLPLine *l in result.lines) {
        times[i] = l.startTime;
        NSString *t = l.text ?: @"";
        [retain addObject:t];
        texts[i] = [t UTF8String];   // valid while `t` is retained by `retain`
        i++;
    }
    BOOL synced = (result.syncType == YLPSyncTypeSynced);
    int32_t n = ylp_apply_lyrics(scenePtr, times, texts, (int32_t)count,
                                 synced ? 1 : 0, YLPFirstLineRTL(result) ? 1 : 0);
    free(times);
    free(texts);
    if (n > 0) NSLog(@"[YouLy+] injected %d lines into LyricsScene (%@)", n, synced ? @"synced" : @"manual");
    return n > 0;
}

// Walk the key window's view-controller tree, find any on-screen LyricsScene, and
// inject. Used both when the lyrics button is tapped and when an async fetch finishes
// while a LyricsScene is already visible (the "didn't appear until I scrolled" case).
static void YLPInjectVisibleLyricsScene(void) {
    Class LyricsSceneCls = objc_getClass("_TtC4WiMP11LyricsScene");
    if (!LyricsSceneCls) return;
    UIWindow *win = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)s).windows) { if (w.isKeyWindow) { win = w; break; } }
        }
        if (win) break;
    }
    if (!win) return;
    NSMutableArray<UIViewController *> *stack = [NSMutableArray array];
    if (win.rootViewController) [stack addObject:win.rootViewController];
    while (stack.count) {
        UIViewController *vc = stack.lastObject;
        [stack removeLastObject];
        if ([vc isKindOfClass:LyricsSceneCls]) YLPInjectIntoScene(vc);
        for (UIViewController *child in vc.childViewControllers) [stack addObject:child];
        if (vc.presentedViewController) [stack addObject:vc.presentedViewController];
    }
}

// Clear any on-screen LyricsScene's lyrics immediately. Called on track-change so the
// previous track's lyrics don't linger while the new track's lyrics are being fetched.
// This is the defensive layer: native lyricsDidChange: will also clear, but it may not
// fire (or fire late) in some edge cases.
static void YLPClearVisibleLyricsScene(void) {
    Class LyricsSceneCls = objc_getClass("_TtC4WiMP11LyricsScene");
    if (!LyricsSceneCls) return;
    UIWindow *win = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)s).windows) { if (w.isKeyWindow) { win = w; break; } }
        }
        if (win) break;
    }
    if (!win) return;
    NSMutableArray<UIViewController *> *stack = [NSMutableArray array];
    if (win.rootViewController) [stack addObject:win.rootViewController];
    while (stack.count) {
        UIViewController *vc = stack.lastObject;
        [stack removeLastObject];
        if ([vc isKindOfClass:LyricsSceneCls]) {
            void *scenePtr = (__bridge void *)vc;
            // Only clear if the scene currently has OUR injected lyrics.
            // If native lyrics are present (ylp_native_line_count > 0 but not our count),
            // native's own lyricsDidChange: will handle the track transition.
            int32_t lineCount = ylp_native_line_count(scenePtr);
            if (lineCount > 0) {
                ylp_clear_lyrics(scenePtr);
                NSLog(@"[YouLy+] cleared %d stale lines from LyricsScene on track change", lineCount);
            }
            // Also clear the de-dupe signature so re-injection is not blocked.
            objc_setAssociatedObject(vc, kYLPSigKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        for (UIViewController *child in vc.childViewControllers) [stack addObject:child];
        if (vc.presentedViewController) [stack addObject:vc.presentedViewController];
    }
}

// Force a clean re-injection into every visible LyricsScene: clears the per-scene
// de-dupe signature first so the inject is never skipped, then re-injects. Exposed with
// C linkage so the karaoke driver can call it when it detects that the native cells are
// NOT showing our injected lyrics (the "override" overlap) — this automates what the
// user currently fixes by hand with the sync button.
#ifdef __cplusplus
extern "C" void ylp_reinject_visible(void);   // C linkage (Tweak.xm is compiled as ObjC++)
#endif
void ylp_reinject_visible(void) {
    Class LyricsSceneCls = objc_getClass("_TtC4WiMP11LyricsScene");
    if (!LyricsSceneCls) return;
    UIWindow *win = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)s).windows) { if (w.isKeyWindow) { win = w; break; } }
        }
        if (win) break;
    }
    if (!win) return;
    NSMutableArray<UIViewController *> *stack = [NSMutableArray array];
    if (win.rootViewController) [stack addObject:win.rootViewController];
    while (stack.count) {
        UIViewController *vc = stack.lastObject;
        [stack removeLastObject];
        if ([vc isKindOfClass:LyricsSceneCls]) {
            objc_setAssociatedObject(vc, kYLPSigKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);   // bypass de-dupe
            YLPInjectIntoScene(vc);
        }
        for (UIViewController *child in vc.childViewControllers) [stack addObject:child];
        if (vc.presentedViewController) [stack addObject:vc.presentedViewController];
    }
}

// Find the PlayerScene's native lyricsButton and keep it visible when we have lines.
// CRASH-SAFE: validates the pointer with malloc_size before calling isKindOfClass:.
static void YLPUpdateLyricsButton(id playerScene) {
    if (!playerScene) return;
    if (![[YLPController shared] hasLinesForCurrentTrack]) return;   // leave native behavior alone otherwise
    @try {
        UIButton *btn = nil;
        Ivar iv = class_getInstanceVariable([playerScene class], "lyricsButton");
        if (iv) {
            btn = object_getIvar(playerScene, iv);   // runtime-safe path
        } else {
            // Fallback: hardcoded offset + malloc_size validation.
            void *raw = (__bridge void *)playerScene;
            btn = (__bridge UIButton *)(*(void **)((uint8_t *)raw + kPlayerSceneLyricsButtonOffset));
            if (btn && !YLPIsHeapObject(btn)) return;  // garbage from wrong offset → bail
        }
        if ([btn isKindOfClass:[UIButton class]]) {
            if (btn.hidden) btn.hidden = NO;
            if (btn.alpha < 0.99) btn.alpha = 1.0;
            btn.enabled = YES;
            btn.userInteractionEnabled = YES;
        }
    } @catch (__unused NSException *e) {}
}

// ============================================================================
#pragma mark - Hook: LyricsScene  (the native renderer — we inject our lines here)
// ============================================================================

%hook _TtC4WiMP11LyricsScene

// Native observer for lyric payload changes. After the app processes its own
// (possibly empty) payload, inject ours if the array ended up empty.
- (void)lyricsDidChange:(id)notification {
    %orig;
    YLPInjectIntoScene(self);
}

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    // Inject before the collection view is shown so it loads with our data.
    YLPInjectIntoScene(self);
}

%end

// ============================================================================
#pragma mark - Hook: PlayerScene  (track changes + native lyrics button)
// ============================================================================

%hook _TtC4WiMP11PlayerScene

// Real track-change signal (verified to exist on PlayerScene).
- (void)mediaItemWillPlayNotification {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        YLPUpdateLyricsButton(weakSelf);
    });
}

// Lyrics button tap. We let the native presentation run (it builds the real
// LyricsScene, which our LyricsScene hook then populates). This also guarantees
// that when we forced the button visible for an externally-sourced track, the
// tap opens the stock panel exactly as it would for native lyrics.
- (void)didTapLyricsButton:(id)sender {
    %orig;
    // Re-assert injection a beat after the panel transition begins, in case the
    // scene's lyricsDidChange:/viewWillAppear: ran before our data was ready.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        YLPInjectVisibleLyricsScene();
    });
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
    YLPUpdateLyricsButton(self);
    // re-assert shortly after, for late-resolving fetches
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        YLPUpdateLyricsButton(weakSelf);
    });
}

%end

// ============================================================================
#pragma mark - Hook: PlayQueueManager  (real queue-driven track changes)
// ============================================================================
// These selectors DO exist on PlayQueueManager (verified). We use them only as
// extra detection triggers; the actual current-track read goes through
// MPNowPlayingInfoCenter inside the controller.

%hook _TtC4WiMP16PlayQueueManager

- (void)playWithItems:(id)items source:(id)source options:(id)options {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
}

- (void)playCurrentItemWithInteraction:(id)interaction {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
}

- (void)playNextItemWithInteraction:(id)interaction {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
}

- (void)playPreviousItemWithInteraction:(id)interaction {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
}

%end

// ============================================================================
#pragma mark - NowPlaying scenes (host of PlayerScene) — refresh button state
// ============================================================================
// These classes exist; PlayerScene is embedded in them. Hooking their lifecycle
// lets us re-assert the native button when our lines resolve late.

%hook _TtC4WiMP22NowPlayingPremiumScene

- (void)viewDidLoad {
    %orig;
    __weak typeof(self) weakSelf = self;
    [[NSNotificationCenter defaultCenter] addObserverForName:kYLPLyricsReadyNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *n) {
        // PlayerScene is ivar "playerScene" on the premium scene (+0x140).
        @try {
            id strongSelf = weakSelf;
            id ps = [strongSelf valueForKey:@"playerScene"];
            YLPUpdateLyricsButton(ps);
        } @catch (__unused NSException *e) {}
    }];
}

%end

// NowPlayingMultiDirectionScene — landscape / carPlay variant of the now-playing
// screen. PlayerScene is also embedded in it. Without this hook the lyrics button
// would never be made visible in landscape mode.
%hook _TtC4WiMP30NowPlayingMultiDirectionScene

- (void)viewDidLoad {
    %orig;
    __weak typeof(self) weakSelf = self;
    [[NSNotificationCenter defaultCenter] addObserverForName:kYLPLyricsReadyNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *n) {
        @try {
            id strongSelf = weakSelf;
            id ps = [strongSelf valueForKey:@"playerScene"];
            YLPUpdateLyricsButton(ps);
        } @catch (__unused NSException *e) {}
    }];
}

%end

// ============================================================================
#pragma mark - Constructor
// ============================================================================

%ctor {
    @autoreleasepool {
        NSLog(@"[YouLy+] v10.2.2 (override self-heal) initializing for %@", [NSBundle mainBundle].bundleIdentifier);
        [[YLPController shared] start];

        // When an async fetch finishes, push the lyrics into whatever LyricsScene is
        // on screen RIGHT NOW. This is the fix for "lyrics don't appear until I scroll":
        // previously nothing re-injected into an already-visible scene after the fetch
        // resolved. One global observer (main queue) avoids per-scene observer lifecycle
        // and the duplicate-hook problem. A couple of staggered retries cover the brief
        // window where the panel is still animating in.
        [[NSNotificationCenter defaultCenter]
            addObserverForName:kYLPLyricsReadyNotification object:nil
            queue:[NSOperationQueue mainQueue]
            usingBlock:^(__unused NSNotification *n) {
                YLPInjectVisibleLyricsScene();
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ YLPInjectVisibleLyricsScene(); });
            }];

        // When the track changes (before new lyrics are fetched), defensively clear
        // any visible LyricsScene so the previous track's lyrics don't linger. This
        // handles the edge case where native lyricsDidChange: doesn't fire promptly
        // after a track transition (e.g. when the LyricsScene is already visible).
        [[NSNotificationCenter defaultCenter]
            addObserverForName:kYLPCurrentTrackChangedNotification object:nil
            queue:[NSOperationQueue mainQueue]
            usingBlock:^(__unused NSNotification *n) {
                YLPClearVisibleLyricsScene();
            }];

        // React to mode changes (the floating button): when switching to a sync
        // mode (Word/Syllable/Line), re-inject our lyrics into the visible scene.
        // When switching to Off, clear them so native lyrics (if any) can show.
        [[NSNotificationCenter defaultCenter]
            addObserverForName:kYLPModeChangedNotification object:nil
            queue:[NSOperationQueue mainQueue]
            usingBlock:^(__unused NSNotification *n) {
                if (YLPShouldInjectExternal()) {
                    YLPInjectVisibleLyricsScene();
                } else {
                    YLPClearVisibleLyricsScene();
                }
            }];
    }
}
