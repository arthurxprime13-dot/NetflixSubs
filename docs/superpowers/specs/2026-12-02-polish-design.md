# NXSubs polish: remove dead hooks, real Netflix Off, fine delay

Small change. Approved approaches: 1, 2A, 3A (2026-12-02).

## Why

The tweak should feel built in and stay stable. Three loose ends came out of the
review: unused hooks that only add crash risk, Netflix subtitles that are hidden but
still loaded, and a delay control too coarse for fine fixes.

## Approaches

1. **Unused real-row hooks:** delete them. (Keeping them gains nothing: none of the
   26 hooks run on Netflix 26.7.0's SwiftUI screen, per three logs.)
2. **Netflix's subtitles Off:**
   - **A (picked):** while the fansub track is on, select no option in the player
     item's legible (subtitle) media selection group through AVFoundation's public
     API; remember the option that was selected and restore it when the fansub is
     switched off. Layer hiding stays as a backup.
   - B: keep layer hiding only. Rejected: Netflix keeps loading and drawing subtitles.
3. **Delay control:**
   - **A (picked):** − / + step 0.1 s per tap; holding repeats, accelerating.
   - B: 0.5 s + a hint about the two-finger swipe. C: tap 0.1 s, long-press 0.5 s.

## Design

- Remove the "A row in Netflix's real Subtitles list" section of `Tweak.m` and every
  call into it (`NXInstallRealTrackHooks`, `NXSynchronizeRealTrack`). Where the code
  called `NXSynchronizeRealTrack(YES)`, keep only what the tweak did before: hide
  Netflix's subtitles. Drop the "Netflix's Off row" accessibility attempt and its log.
- Netflix Off: on each tick that the track state or player item changes, apply:
  fansub on → remember the current legible selection (per player item), select nil;
  fansub off → restore the remembered option if it is still in the group. Log once
  per item what was done. If Netflix re-selects a subtitle while the fansub is on,
  select nil again (checked every few ticks, like the layer hiding).
- Delay: the round buttons step ±0.1 s; holding one repeats after 0.4 s, every 0.15 s,
  then every 0.05 s after ~1.5 s; a haptic tick per step; release stops. The value
  label still resets on tap. The detail line reads "Tap to reset · hold − / + to
  repeat".

## Left to the builder

- Exact repeat timings may be tuned. Haptic per repeat step may be thinned if it
  feels like a buzz.
- Verification is CI build + on-device test by the user (no device here).
