// YLPModeButton.h — lyrics display mode system + floating mode-switch button.
//
// Defines four display modes the user can cycle through by tapping the button
// that floats in the top-right corner of TIDAL's lyrics view:
//
//   Word      — inject our lyrics + word-by-word karaoke sweep (default)
//   Syllable  — inject our lyrics + syllable-by-syllable karaoke sweep
//   Line      — inject our lyrics + native TIDAL line-by-line highlighting
//   Off       — don't inject external lyrics (show TIDAL's own, if any)
//
// The mode is persisted to NSUserDefaults and broadcast via notification so the
// karaoke driver, injection path, and button all react instantly.

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, YLPLyricsMode) {
    YLPLyricsModeWord      = 0,   // word-by-word karaoke sweep
    YLPLyricsModeSyllable  = 1,   // syllable-by-syllable karaoke sweep
    YLPLyricsModeLine      = 2,   // native line-by-line highlight (no karaoke overlay)
    YLPLyricsModeOff       = 3,   // don't inject external lyrics at all
};

/// Posted on the main thread when the mode changes.
extern NSString *const kYLPModeChangedNotification;

// C functions — must have C linkage (Tweak.xm is compiled as ObjC++).
#ifdef __cplusplus
extern "C" {
#endif

/// Current persisted mode (defaults to Word if never set).
YLPLyricsMode YLPCurrentMode(void);

/// Set + persist the mode, then post kYLPModeChangedNotification on the main thread.
void YLPSetMode(YLPLyricsMode mode);

/// YES unless mode is Off (injection should be skipped when NO).
BOOL YLPShouldInjectExternal(void);

/// YES when mode is Word or Syllable (karaoke driver should be active).
BOOL YLPWordSyncEnabled(void);

/// YES when mode is Syllable (use per-syllable tokens instead of merged words).
BOOL YLPIsSyllableMode(void);

/// Human-readable label for a mode (used by the button).
NSString *YLPModeDisplayName(YLPLyricsMode mode);

#ifdef __cplusplus
}
#endif

/// A compact pill-shaped floating button that shows the current mode and cycles
/// through all four modes on tap. Singleton — only one lyrics view is on screen
/// at a time, so one button suffices. Added/removed via -addToView:/-removeFromSuperview.
@interface YLPModeButton : UIButton

+ (instancetype)sharedButton;

/// Add the button to a view (the LyricsScene's view), positioned top-right via
/// Auto Layout constraints anchored to the safe area.
- (void)addToView:(UIView *)view;

@end

NS_ASSUME_NONNULL_END
