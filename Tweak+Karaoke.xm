// Tweak+Karaoke.xm — word-by-word overlay hooks.
//
// Add this file to the project (alongside the base Tweak.xm). Logos merges multiple
// %hook blocks for the same class across files, so these LyricsScene methods compose
// with the base tweak's lyricsDidChange:/viewWillAppear: injection.
//
// Flow: the base tweak injects our [LyricsSubtitle] line array (native sizing/scroll/
// centering/blur stay native). Here we additionally decorate the active line's cell
// with a YLPKaraokeLineView and run a display-link sweep driven by YLPPlaybackClock.

#import <UIKit/UIKit.h>
#import "YLPKaraokeDriver.h"
#import "YLPPlaybackClock.h"
#import "YLPController.h"
#import "YLPModeButton.h"

%hook _TtC4WiMP11LyricsScene

// Decorate each native cell as it's produced. %orig builds and text-configures the
// stock LyricsCollectionViewCell (so the collection layout sizes the line natively);
// we then overlay the karaoke view for lines that have word timing.
- (id)collectionView:(id)collectionView cellForItemAtIndexPath:(id)indexPath {
    id cell = %orig;
    @try {
        NSInteger item = [indexPath respondsToSelector:@selector(item)] ? [(NSIndexPath *)indexPath item] : 0;
        if ([cell isKindOfClass:[UICollectionViewCell class]]) {
            [[YLPKaraokeDriver shared] decorateCell:cell index:item scene:self];
        }
    } @catch (__unused NSException *e) {}
    return cell;
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    [YLPPlaybackClock.shared resync];
    [[YLPKaraokeDriver shared] sceneDidAppear:self];
    // Add the floating mode-switch button to the lyrics view.
    [[YLPModeButton sharedButton] addToView:((UIViewController *)self).view];
}

- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    // Remove the mode button when the lyrics view leaves the screen.
    [[YLPModeButton sharedButton] removeFromSuperview];
    [[YLPKaraokeDriver shared] sceneDidDisappear:self];
}

%end
