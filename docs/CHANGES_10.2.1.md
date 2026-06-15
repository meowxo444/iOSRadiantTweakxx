# 10.2.1 — lyrics-view polish

Four fixes, all confined to ObjC (the Swift bridge is unchanged). Each changed file
was syntax-checked clean against the iPhoneOS16.5 SDK.

## 1. Sync coverage (the big one) — YLPFetcher.m + YLPKaraokeLineView.m
Before: the fetcher dropped a line's word timing whenever the provider's syllables didn't
exactly reconstruct the line (strict alphanumeric-equality check -> line.words = nil).
Real lyrics diverge constantly (apostrophes, "(Yeah)", casing), so most lines lost their
words and never swept; the line view also just "trusted" pre-set ranges.
After: the fetcher keeps the provider's FULL line text and always attaches the syllables.
The line view maps each syllable onto that text with a forward-only ALPHANUMERIC matcher
(mapWords:ontoText:): punctuation/casing-insensitive, repeat-safe (forward cursor), and
it skips an unplaceable syllable instead of discarding the whole line. Words are never
lost AND the sweep is placed correctly.

## 2. Latent track-start crash — YLPPlaybackClock.m
-timeElapsed (binary 0x1007c7fc8) dereferences a 2-word Swift class-existential at
self+0x20 (ldr x23,[x21,#0x48]) with no nil check; at track start it's empty -> fault.
The old guard tested -getCurrentOutput, but that returns a long long route code
(q16@0:8), not the object, so the check was meaningless. Now the clock reads the
existential's two words at the delegate offset (resolved at runtime, fallback 0x20) and
calls -timeElapsed only when BOTH the object and witness-table words are non-null;
otherwise it stays on the MPNowPlayingInfo fallback.

## 3. Per-frame overhead — YLPPlaybackClock.m
currentTime (called every display-link frame) was hitting
[AVAudioSession sharedInstance].outputLatency 60x/s. Now sampled once per resync
(0.5 s cadence) and cached.

## 4. RTL active line — YLPKaraokeLineView.m
An active line that can't sweep left-to-right (RTL script) was left dim. It now shows a
full bright line-level highlight when active, guarded so the mask isn't rebuilt per frame.

## Not changed (deliberately)
- Active-line font enlargement: restyleWithFont: exists but is intentionally NOT called
  per frame (layout + 2 image re-renders -> render storm). If a recording shows the active
  line rendering smaller than native, the fix is a once-per-activation restyle; left out
  until confirmed needed.
- arm64-only build target (no arm64e slice) - flagged previously; unchanged here.
