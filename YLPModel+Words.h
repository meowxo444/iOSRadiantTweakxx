// YLPModel+Words.h — adds word/syllable timing to the line model.
//
// The base YLPLine carries only { startTime, text } because that is all TIDAL's
// native LyricsScene can render. For the karaoke overlay we additionally retain
// the per-word (or per-syllable) timing that KPoe / Radiant already return in
// each line's `syllabus[]`. These are used ONLY by YLPKaraokeLineView; the native
// injection path ignores them entirely, so line-only behaviour is unaffected.

#import <Foundation/Foundation.h>
#import "YLPModel.h"

NS_ASSUME_NONNULL_BEGIN

/// One word or syllable within a line.
@interface YLPWord : NSObject
@property (nonatomic, copy)   NSString *text;
@property (nonatomic, assign) double    startTime;    // seconds
@property (nonatomic, assign) double    endTime;      // seconds
@property (nonatomic, assign) BOOL      isBackground; // ad-libs / (parens) — rendered fainter
/// Character range of this token inside the owning line's full text (filled in by
/// the karaoke view once it knows the assembled string). Location/length in UTF-16.
@property (nonatomic, assign) NSRange   range;
+ (instancetype)word:(NSString *)text start:(double)s end:(double)e background:(BOOL)bg;
@end

@interface YLPLine (Words)
/// Word/syllable timings for this line, in order. Empty => no sweep (native highlight).
@property (nonatomic, copy, nullable) NSArray<YLPWord *> *words;
- (BOOL)hasWords;
@end

NS_ASSUME_NONNULL_END
