// YLPKaraokeDriver.h — owns the display-link loop and decorates native cells.
//
// Bridges three things: the native LyricsScene/collection view, our per-line word
// timing (YLPController.currentLines), and the playback clock. On each native
// cellForItemAtIndexPath:, the LyricsScene hook calls -decorateCell:index:; a single
// CADisplayLink then sweeps the active line and sets past/future lines accordingly.

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface YLPKaraokeDriver : NSObject
+ (instancetype)shared;

/// Enable/disable word-by-word globally (read from NSUserDefaults at start).
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) NSInteger granularity;   // 0 word, 1 syllable

/// Called from -[LyricsScene collectionView:cellForItemAtIndexPath:] (after %orig).
/// Attaches/updates a karaoke view on the native cell for line `index`.
- (void)decorateCell:(UICollectionViewCell *)cell index:(NSInteger)index scene:(id)scene;

/// Called when a LyricsScene appears/disappears so the loop can start/stop.
- (void)sceneDidAppear:(id)scene;
- (void)sceneDidDisappear:(id)scene;
@end

NS_ASSUME_NONNULL_END
