# NXSubs device tests

Netflix, sideloaded on iPhone. Device results come from the owner.
Builds and archive checks are recorded separately.

**Status:** ✅ passed · ❌ failed · ⏳ not reported yet

## Build files

| File | Build |
| --- | --- |
| `Netflix_26.10.0_NXSubs_LATEST_2026-12-17_probes-off.ipa` | Netflix 26.10.0 (6291), NXSubs `d38fad2` and `a76159c` built at `c8046e9`, NXExpiry `e811a98`. Device check pending. |
| `Netflix_26.10.0_NXSubs_OLD_2026-12-17_playback.ipa` | Netflix 26.10.0 (6291), NXSubs `b001981` built at `98862f2`, NXExpiry `e811a98`. Owner reported CM:12927 again. |
| `Netflix_26.9.0_NXSubs_OLD_2026-12-14_netflix-26.9.ipa` | Netflix 26.9.0, NXSubs `ee53b15`, NXExpiry `e811a98`. Owner reported CM:12927. |
| `Netflix_26.7.0_NXSubs_OLD_2026-12-09_expiry-reminder.ipa` | `5788606` plus NXExpiry reminders, Netflix 26.7.0: replaced |
| `Netflix_26.7.0_NXSubs_OLD_2026-12-08_notify-test.ipa` | `5788606` plus the notification test: replaced |
| `Netflix_26.7.0_NXSubs_OLD_2026-12-05_swipe-fix.ipa` | `5788606`: replaced |
| `Netflix_26.7.0_NXSubs_TESTED_2026-12-05_pip-working.ipa` | `b541fd2`: last confirmed |
| `Netflix_26.7.0_NXSubs_OLD_2026-12-05_brightness.ipa` | `8d1c178`: replaced |

Older IPAs were deleted on 2026-12-05. Their dylibs are kept in `out/`, and
`tools/patch_ipa.py` remakes an IPA from one and the stock IPA (builds before `36096c9`
need the patcher from their own commit).

## 2026-12-17 — Isolating CM:12927 on 26.10.0

❌ The owner reproduced the failure on `98862f2`. Across two launches the
phone recorded four CoreMedia -12927 stops in S2:E1 at 107.15, 107.54,
107.34 and 107.31 seconds. Full Quality was off and the override count was
zero each time. The first stop preceded NXSubs finding the new player.
The recorded variant sample includes Dolby Vision, but does not identify
the playing track. Stock playback has not been tested.

For `c8046e9`, Stream Diagnostics starts off. This leaves playlist delivery
and fragment tables alone and skips variant enumeration. Desktop checks
confirmed only NXSubs.dylib changed from the prior 26.10.0 IPA.

| # | Do this | It passes if | Status |
| --- | --- | --- | --- |
| D1 | Keep Full Quality and Stream Diagnostics off. Resume S2:E1 near 1:47 with the same HDR setting. | Playback continues past 2:00. | ⏳ |
| D2 | If D1 fails, compare the same point in stock 26.10.0 on the same phone and network. | The stock player continues past 2:00. | ⏳ |

Share the debug log after a failure. Record changes to the HDR setting
separately so the comparison only changes one variable at a time.

## 2026-12-17 — Playback on Netflix 26.10.0

On 26.9.0 the owner saw CM:12927 with 7:41 **remaining** in S2:E2
“Halloween Party”. The log recorded ten CoreMedia -12927 stops across four
episodes with Full Quality on. Its counter covered the whole launch. The last
filter list logged before the S2:E2 stop showed 13 allowed streams and no
overrides. The log does not establish which stream failed or why.

The 26.10.0 build starts with Full Quality off and leaves the Netflix stream
filters untouched until the owner opts in and relaunches. Playback failures
now include the time and nested error codes when available.

Desktop checks passed for build 6291. The four row locations matched, and the
class and selector names used for brightness, quality and timing were present.
The ZIP passed integrity checks. Only Argo changed (header, 0x7F00 stubs and
four sites). Both added libraries matched their build artifacts.

| # | Do this | It passes if | Status |
| --- | --- | --- | --- |
| C1 | Leave Full Quality off. Resume S2:E2 with about 9 minutes left. | It plays past 7:41 remaining without CM:12927. | ⏳ |
| C2 | Try S2:E1 and S2:E3 and switch subtitles using Audio & Subtitles. | Playback continues with the chosen subtitles. | ⏳ |

If playback stops, use Fansub → Share Debug Log right away. Compare the same
scene with the stock 26.10.0 IPA on the same phone and network.

## 2026-12-14: moved to Netflix 26.9.0

The native Fansub row patches four places in Netflix's own code. Those were found again
in 26.9.0 by matching the code around them; each matched in exactly one place. Other
features look Netflix's classes up by name and were not re-checked one by one.

| # | Do this | It passes if | Status |
| --- | --- | --- | --- |
| U1 | Open Netflix and play an episode | No crash; the Fansub menu button shows | ⏳ |
| U2 | Open Audio & Subtitles | The Fansub row is in the list | ⏳ |
| U3 | Pick the Fansub row, then a Netflix subtitle, then Off | Each choice takes effect | ⏳ |
| U4 | Brightness/volume swipes, zoom, two-finger tap, picture in picture | All work as on 26.7.0 | ⏳ |

If U1 fails, the 26.7.0 builds above still work with the 26.7.0 IPA.

## 2026-12-05: brightness and volume swipes low on the screen

Reported on `b541fd2`: brightness and volume swipes only worked on the top half of the
screen. The log from that day does not record ignored swipes, so the whole cause is not
established. One rule did ignore them low down: while Netflix's timeline was found,
every swipe from about the bottom quarter was left to Netflix, up and down ones too.
Now only sideways swipes and holds are, and every ignored finger is logged.

| # | Do this | It passes if | Status |
| --- | --- | --- | --- |
| V1 | With Netflix's controls hidden, swipe up from near the bottom on the right | The volume rises | ⏳ |
| V2 | The same on the left | The brightness rises | ⏳ |
| V3 | With the controls showing, swipe up starting on the timeline's row, on the right | The volume rises and the video does not jump | ⏳ |
| V4 | With the controls showing, drag the timeline sideways | Netflix scrubs; no swipe HUD | ⏳ |
| V5 | Swipe up or down starting just below the middle of the screen, on both sides | Volume and brightness work | ⏳ |

If any of these fails, send the debug log right away (it starts over once it is full).

## 2026-12-05: two-finger tap, menu and picture in picture

Build `b541fd2`, iOS 27.0.1. All of M1–M5 and P1–P5 reported as confirmed.

### Two-finger tap and menu

| # | Do this | It passes if | Status |
| --- | --- | --- | --- |
| M1 | Tap the middle of the video with two fingers | It pauses, and the same again plays | ✅ |
| M2 | Reach in as you usually do, palm touching the screen's edge | Netflix's controls show and nothing pauses | ✅ |
| M3 | Open and close the Fansub menu | It grows out of its button and shrinks back into it | ✅ |
| M4 | Look at the smaller menu | Easy to read and tap; scrolls if needed | ✅ |
| M5 | Open and close the menu quickly several times | It never gets stuck or half drawn | ✅ |

### Fansub in picture in picture (third try: works)

| # | Do this | It passes if | Status |
| --- | --- | --- | --- |
| P1 | Fansub on, start picture in picture | The fansub shows in the floating window | ✅ |
| P2 | Pause, resume and skip while floating | The lines stay in time | ✅ |
| P3 | Watch while floating | Netflix's own subtitles do not show as well | ✅ |
| P4 | Return to the app | The fansub is over the full-screen player again | ✅ |
| P5 | Make the floating window larger and smaller | The subtitles resize with the picture | ✅ |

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
| HUD | Centred along the top edge | `657700e` | ⏳ |
| Gestures | No two-finger swipe changes the subtitle delay any more | `dcd49c3` | ⏳ |
| Retiming | Retimed Dragon Maid E03 and E04 match Netflix | files in `retimed/` | ⏳ |

## Known, not fixed

- The frame-rate meter can settle on 25.000 fps when it measures 24.5–24.6.

## If something fails

Send the debug log (**Share Debug Log** in the Fansub menu); for a crash, also the
`Argo-….ips` file from Settings → Privacy & Security → Analytics & Improvements →
Analytics Data. Useful log lines start with `zoom:`, `volume:`, `brightness bar:`,
`timeline:`, `swipe:`, `pip:` and `playing item is now`.
