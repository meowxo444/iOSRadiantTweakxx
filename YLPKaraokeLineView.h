// YLPKaraokeLineView.h — per-word / per-syllable highlight for ONE lyric line.
//
// Renders the line twice (inactive colour underneath, active colour on top) using a
// single NSLayoutManager so wrapping is identical, then reveals the active copy with
// a CAShapeLayer mask that grows left-to-right following the wrapped layout. The mask
// boundary is driven by playback time against this line's word/syllable timings.
//
// It hosts itself inside TIDAL's native LyricsCollectionViewCell, matching the native
// label's font / alignment / colours, so the result is visually native plus the sweep.

#import <UIKit/UIKit.h>
#import "YLPModel+Words.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, YLPKaraokeGranularity) {
    YLPKaraokeWord = 0,
    YLPKaraokeSyllable = 1,
};

@interface YLPKaraokeLineView : UIView

/// Configure for a line. `words` may be nil (then the view just shows static text).
/// `template` carries the native label's attributes (font/paragraph style/kerning) so
/// our rendering matches TIDAL's layout exactly; pass nil to fall back to font+alignment.
- (void)setText:(NSString *)text
          words:(nullable NSArray<YLPWord *> *)words
       template:(nullable NSDictionary<NSAttributedStringKey, id> *)templateAttributes
           font:(UIFont *)font
      alignment:(NSTextAlignment)alignment
  inactiveColor:(UIColor *)inactiveColor
    activeColor:(UIColor *)activeColor;

/// Whole-line state for non-active lines: NO => all inactive colour (future line),
/// YES + filled=1 => all active colour (past line). The active line uses -updateFillForTime:.
- (void)setFullyFilled:(BOOL)filled;

/// Re-apply font/alignment/colours without resetting the sweep (mirror native styling).
- (void)restyleWithFont:(UIFont *)font alignment:(NSTextAlignment)alignment
          inactiveColor:(nullable UIColor *)inactiveColor activeColor:(nullable UIColor *)activeColor;

/// The font the view is currently rendering with (to detect native style changes).
- (UIFont *)currentFont;

/// Drive the sweep for the active line. Returns the current fill fraction [0..1].
- (CGFloat)updateFillForTime:(double)t granularity:(YLPKaraokeGranularity)gran;

/// YES if this line can sweep (has usable LTR word timing).
- (BOOL)canSweep;

@end

NS_ASSUME_NONNULL_END
