// YLPRefresh.m — UIKit refresh helper for the Swift bridge (stdlib-only Swift
// cannot import UIKit). Called from YLPSubtitleBridge.swift via @_silgen_name.
//
// Re-implements the reloadData/invalidateLayout/layoutIfNeeded sequence the
// original Swift file performed inline, and makes it main-thread safe (the Swift
// side is always invoked on the main thread in practice, but we guard anyway).
//
// CRASH-SAFETY: malloc_size() validates the pointer is a real heap object before
// we call isKindOfClass: on it. A garbage pointer from a wrong ivar offset would
// crash in isKindOfClass: without this guard.

#import <UIKit/UIKit.h>
#import <malloc/malloc.h>
#import "YLPBridge.h"

void ylp_refresh_collection_view(void *collectionViewPtr) {
    if (!collectionViewPtr) return;
    // Validate the pointer is a real heap allocation BEFORE messaging it.
    // malloc_size() is crash-safe (consults zone metadata, no dereference).
    if (malloc_size(collectionViewPtr) == 0) return;
    id obj = (__bridge id)collectionViewPtr;
    if (![obj isKindOfClass:[UICollectionView class]]) return;
    UICollectionView *cv = (UICollectionView *)obj;

    void (^refresh)(void) = ^{
        [cv.collectionViewLayout invalidateLayout];
        [cv reloadData];
        [cv setNeedsLayout];
        [cv layoutIfNeeded];
    };

    if ([NSThread isMainThread]) {
        refresh();
    } else {
        dispatch_async(dispatch_get_main_queue(), refresh);
    }
}
