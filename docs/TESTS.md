# NXSubs device tests

Netflix 26.7.0, sideloaded on iPhone. A result is recorded only when it was reported
from the device; a passing GitHub build is not a test result.

**Status:** ✅ passed · ❌ failed · ⏳ not reported yet

## Build files

| File | Build |
| --- | --- |
| `Netflix_26.7.0_NXSubs_LATEST_2026-12-05_menu-animation.ipa` | newest: menu animation, smaller menu, no two-finger tap, second picture in picture try |
| `Netflix_26.7.0_NXSubs_OLD_2026-12-05_pip-test2.ipa` | `977f876`: replaced by the newest one |
| `Netflix_26.7.0_NXSubs_TESTED_2026-12-05_brightness.ipa` | `8d1c178`: brightness bar removal passed, picture in picture failed |
| `Netflix_26.7.0_NXSubs_OLD_2026-12-05_zoom.ipa` | `967c4c0`: zoom and side buttons passed |

Older IPAs were deleted on 2026-12-05. Their dylibs are kept in `out/`, and
`tools/patch_ipa.py` remakes an IPA from one and the stock IPA (builds before `36096c9`
need the patcher from their own commit).

## To test next: menu and two-finger tap

The `menu-animation` build, 2026-12-05. Reported before it: a palm at the screen's edge
paused the episode when reaching in to show Netflix's controls.

| # | Test | Status | Notes |
| --- | --- | --- | --- |
| M1 | Reach in as before, palm touching the edge: the controls show and nothing pauses | ⏳ | If it still pauses, Netflix's own button is catching a second contact. |
| M2 | A deliberate two-finger tap no longer plays or pauses | ⏳ | |
| M3 | The Fansub menu grows out of its button and shrinks back into it | ⏳ | |
| M4 | The smaller menu: everything readable and easy to tap; scrolls if needed | ⏳ | |
| M5 | Open and close quickly several times: no stuck or half-drawn menu | ⏳ | |

## To test next: fansub in picture in picture (experimental)

Second try, in the `pip-test2` build and newer. The fix relies on a private iOS window; it may
not exist on iOS 27. Whatever happens, send the debug log afterwards.

| # | Test | Status | Notes |
| --- | --- | --- | --- |
| P1 | Fansub on, start picture in picture (button and by going Home): the fansub shows in the floating window | ⏳ | |
| P2 | The lines stay in time while floating, also after pause, resume and skip | ⏳ | |
| P3 | Netflix's own subtitles do not show at the same time | ⏳ | |
| P4 | Back in the app the fansub is over the full-screen player again | ⏳ | |
| P5 | Making the floating window larger or smaller resizes the subtitles with the picture, as in Outplayer | ⏳ | |

## 2026-12-05: first try at picture in picture

Build `8d1c178`, iOS 27.0.1.

| # | Test | Status | Notes |
| --- | --- | --- | --- |
| P1 | Fansub on, start picture in picture: the fansub shows in the floating window | ❌ | No subtitles. The log says `floating window NOT found` three times; only the app's own two windows were listed. |
| P2–P5 | Timing, no doubled subtitles, return to full screen, resizing | ⏳ | Could not be tested without subtitles. |

## 2026-12-05: brightness bar removed

Build `8d1c178`.

| # | Test | Status | Notes |
| --- | --- | --- | --- |
| B1 | Show Netflix's controls: no brightness bar anywhere | ✅ | Reported "all good". |
| B2 | Pinch with a finger where the bar used to be: nothing appears, brightness stays | ✅ | |
| B3 | Swipe up / down in the left 30 %: brightness changes, only the tweak's HUD shows | ✅ | |
| B4 | Netflix's other controls and double-tap skip still work, including where the bar was | ✅ | |

## 2026-12-05: zoom and side buttons

Build `967c4c0`. Reported as passed "from what I could tell".

| # | Test | Status | Notes |
| --- | --- | --- | --- |
| 1 | Pinch in and out; Netflix's own zoom does not also react | ✅ | Found during the test: Netflix's brightness bar showed up while pinching and could be adjusted. Removed in `3aa6e24` (B1–B4). |
| 2 | Zoom with a fansub on, in a scene with signs | ✅ | |
| 3 | Side buttons show iOS's volume pill during an episode; a volume swipe shows no stray pill | ✅ | |
| 4 | Next Episode while zoomed | ✅ | Also exercises the episode-change crash fix (`570de0d`). |

## Not reported yet

| Area | Test | Since build | Status |
| --- | --- | --- | --- |
| Zoom | Two-finger swipe moves a picture larger than the screen | `967c4c0` | ⏳ |
| Zoom | Letting go near Fit in Safe Area, Fit and Fill Screen snaps, with haptics | `967c4c0` | ⏳ |
| Crash | End of an episode rolling into the next, and resuming near the end | `570de0d` | ⏳ |
| Gestures | Outplayer's zones: left 30 % brightness, right 30 % volume, middle nothing | `657700e` | ⏳ |
| Gestures | A swipe or hold on the timeline's row is left to Netflix | `657700e` | ⏳ |
| HUD | Centred along the top edge | `657700e` | ⏳ |
| Gestures | No two-finger swipe changes the subtitle delay any more | `dcd49c3` | ⏳ |
| Retiming | Retimed Dragon Maid E03 and E04 match Netflix | files in `retimed/` | ⏳ |

## Known, not fixed

- The frame-rate meter can settle on 25.000 fps when it measures 24.5–24.6.

## If something fails

Send the debug log (**Share Debug Log** in the Fansub menu); for a crash, also the
`Argo-….ips` file from Settings → Privacy & Security → Analytics & Improvements →
Analytics Data. Useful log lines start with `zoom:`, `volume:`, `brightness bar:`,
`timeline:`, `pip:` and `playing item is now`.
