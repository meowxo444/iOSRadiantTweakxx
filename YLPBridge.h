// YLPBridge.h — C declarations for the Swift @_cdecl bridge (YLPSubtitleBridge.swift).
#ifndef YLP_BRIDGE_H
#define YLP_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Build a real Swift [LyricsSubtitle] from parallel arrays and write it into the
// scene (an _TtC4WiMP11LyricsScene*). Returns lines written.
int32_t ylp_apply_lyrics(void *scene,
                         const double *times,
                         const char *const *texts,
                         int32_t count,
                         int32_t timeSynced,
                         int32_t rtl);

// Current native lyricsSubtitleArray count for the scene (0 if empty).
int32_t ylp_native_line_count(void *scene);

/// Clear the scene's lyricsSubtitleArray, reset lyricsMode to manual, and reloadData.
/// Used when the track changes but no new lyrics are available yet — prevents stale
/// lyrics from the previous track lingering in a visible LyricsScene.
/// Returns 1 on success, 0 if scene is NULL.
int32_t ylp_clear_lyrics(void *scene);

// Reload/invalidate the collection view found at the LyricsScene's collectionView
// ivar. Implemented in YLPRefresh.m (UIKit); called from YLPSubtitleBridge.swift
// (which is stdlib-only and cannot import UIKit). `collectionViewPtr` is a raw
// pointer to a UICollectionView instance (unretained; the scene owns it).
void ylp_refresh_collection_view(void *collectionViewPtr);

#ifdef __cplusplus
}
#endif

#endif /* YLP_BRIDGE_H */
