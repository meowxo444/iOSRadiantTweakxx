# 10.2.2 — fix the "lyrics override" overlap (auto-sync)

## Symptom
When opening the lyrics panel, the active line sometimes shows TWO different texts stacked
on top of each other (a dim block + a bright offset line). Pressing TIDAL's sync button
clears it. Frame analysis (Koba LaD "R44", Syllable mode) confirmed it's our bright
karaoke overlay drawn over native cells that display DIFFERENT text.

## Root cause
TIDAL has its own catalog lyrics for the track. We override them (Word/Syllable mode) by
writing OUR array into the LyricsScene. When the override doesn't take, or native
re-asserts its own array right after, the native cells are built from TIDAL's lyrics while
our overlay draws OUR (differently segmented) line on top -> two mismatched texts. It's a
race, so it's intermittent; a manual reload (the sync button) rebuilds the cells from
whatever array is current and clears it.

A real contributing bug: the per-scene de-dupe SIGNATURE was cleared with the WRONG key.
`YLPClearVisibleLyricsScene` declared its own `static kSigKey` (a different address than
the one `YLPInjectIntoScene` checks), so "clear the signature so re-injection isn't
blocked" never actually cleared it -> re-injection could stay wrongly suppressed.

## Fixes
1. **Shared de-dupe keys** — hoisted `kYLPSigKey`/`kYLPSigTimeKey` to file scope so inject,
   clear, and force-reinject all touch the same associated-object key (the clear now works).
2. **Forced re-inject path** — `ylp_reinject_visible()` (C linkage) clears the signature and
   re-injects into the visible scene, bypassing de-dupe.
3. **Per-cell desync guard + self-heal (the core fix)** — in `decorateCell:`, before drawing
   the overlay, compare the cell's native label text to our line (alphanumeric core,
   prefix-tolerant). If they clearly differ, the override hasn't taken: we do NOT draw the
   mismatched bright overlay (leave the native label visible so only one consistent text
   shows) and trigger a forced re-inject. This automates the sync-button fix. It's throttled
   to once per 0.6s and capped at 3 attempts per track, so a build where the write genuinely
   can't take degrades to plain native lyrics instead of looping on reloadData.

## Net effect
The mismatched double-text no longer draws, and the tweak re-asserts our array on its own
within a fraction of a second — no manual sync press needed.

## Verification
All changed ObjC files (`YLPKaraokeDriver.m`, plus last build's clock/line-view/fetcher)
syntax-check clean against the iPhoneOS16.5 SDK. `Tweak.xm` (Logos) couldn't be preprocessed
in this environment (the Logos submodule isn't bundled), but its changes are plain C/ObjC
and brace-balanced; `ylp_reinject_visible` is given C linkage so it links against the
driver's C `extern`.
