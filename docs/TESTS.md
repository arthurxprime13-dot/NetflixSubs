# NXSubs device tests

Netflix 26.7.0, sideloaded on iPhone. A result is recorded only when it was reported
from the device; a passing GitHub build is not a test result.

**Status:** ✅ passed · ❌ failed · ⏳ not reported yet

## To test next

The `two-finger-pip3` build, 2026-12-05. Answer with the numbers, for example
"M1 yes, M2 no".

### Two-finger tap and menu

| # | Do this | It passes if | Status |
| --- | --- | --- | --- |
| M1 | Tap the middle of the video with two fingers | It pauses, and the same again plays | ⏳ |
| M2 | Reach in as you usually do, palm touching the screen's edge | Netflix's controls show and nothing pauses | ⏳ |
| M3 | Open and close the Fansub menu | It grows out of its button and shrinks back into it | ⏳ |
| M4 | Look at the smaller menu | Easy to read and tap; scrolls if needed | ⏳ |
| M5 | Open and close the menu quickly several times | It never gets stuck or half drawn | ⏳ |

### Fansub in picture in picture (third try)

| # | Do this | It passes if | Status |
| --- | --- | --- | --- |
| P1 | Fansub on, start picture in picture | The fansub shows in the floating window | ⏳ |
| P2 | Pause, resume and skip while floating | The lines stay in time | ⏳ |
| P3 | Watch while floating | Netflix's own subtitles do not show as well | ⏳ |
| P4 | Return to the app | The fansub is over the full-screen player again | ⏳ |
| P5 | Make the floating window larger and smaller | The subtitles resize with the picture | ⏳ |

Afterwards send the debug log (**Share Debug Log** in the Fansub menu), pass or fail.

## Build files

| File | Build |
| --- | --- |
| `Netflix_26.7.0_NXSubs_LATEST_2026-12-05_two-finger-pip3.ipa` | newest: two-finger tap back and edge-safe, third picture in picture try, menu animation |
| `Netflix_26.7.0_NXSubs_OLD_2026-12-05_menu-animation.ipa` | `2daecf3`: replaced by the newest one |
| `Netflix_26.7.0_NXSubs_OLD_2026-12-05_pip-test2.ipa` | `977f876`: replaced |
| `Netflix_26.7.0_NXSubs_OLD_2026-12-05_zoom.ipa` | `967c4c0`: zoom and side buttons passed |
| `Netflix_26.7.0_NXSubs_TESTED_2026-12-05_brightness.ipa` | `8d1c178`: brightness bar removal passed, picture in picture failed |

Older IPAs were deleted on 2026-12-05. Their dylibs are kept in `out/`, and
`tools/patch_ipa.py` remakes an IPA from one and the stock IPA (builds before `36096c9`
need the patcher from their own commit).

## 2026-12-05: second try at picture in picture

Build `977f876` or `2daecf3`, iOS 27.0.1.

| # | Test | Status | Notes |
| --- | --- | --- | --- |
| P1 | Fansub on, start picture in picture: the fansub shows in the floating window | ❌ | From the log: `floating window NOT found`. It listed an unnamed 198 × 111 window, shaped like the video, that the third try uses. |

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
