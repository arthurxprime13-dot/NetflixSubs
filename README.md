# NXSubs

Your own subtitles (fansub `.ass`, or `.srt` / `.vtt`) and Outplayer-style gestures in
Netflix, sideloaded on iPhone. Made for Netflix 26.7.0 (`com.netflix.Netflix_v26.7.0_und3fined.ipa`).

Subtitles are drawn by **libass**, the renderer mpv uses, so styles, positions, signs,
karaoke and fonts look like they do in mpv/Outplayer.

## Use it

While an episode plays, Netflix's top bar has a **Fansub** button (two switches) after
its cast, picture-in-picture and lock buttons, which move one slot left to make room.
It fades in and out with Netflix's controls and opens a Liquid Glass menu:

```
Subtitles ───────────────────────────
[cc]  Fansub Track                (switch)
      Dragon Maid S01E01
[↓]   Import Subtitles                  ›
[📁]  Episode Folder                 Stop   (tap twice: Stop, Remove?)
      Dragon Maid S1 subs
Timing ──────────────────────────────
[⏱]  Delay                (−) +1.0 s (+)
Help ────────────────────────────────
[📄]  Share Debug Log                   ›
```

- **Fansub Track** switches your file on (Netflix's subtitles are hidden) or off; the
  file stays loaded. Picking a Netflix language in Audio & Subtitles also switches it off.
  With no file loaded, tapping the row opens the importer.
- **Import Subtitles**: an `.ass` / `.srt` / `.vtt` (fansub files with embedded fonts work
  as they are; loose font files can be picked in the same go). An import is switched on.
- **Episode Folder**: pick a folder of episode files once while watching a show; it is tied
  to that show (named from Netflix's Now Playing info), and each show keeps its own. When
  Netflix shows `S1:E2`, the file named `…S01E02…` loads by itself (also `E02`, ` - 02` in
  season 1; files tagged with another season are skipped). A number past the folder's last
  episode picks its specials (`S00Exx`, `OVA`, `SP`) in order: Netflix's `S1:E14` after 13
  episodes is the OVA. An imported file is also tied to the show. A show with nothing tied
  to it gets no fansub. Older unbound folders and files are tied to the show whose name
  shares a word with theirs.
- If a file's last line runs over a minute past the Netflix episode's end, a warning
  shows: it is probably another cut, season or show.
- **Delay**: one frame (1/23.976 s) per tap (while the track is on); hold − / + to repeat,
  faster after 1.5 s; tap the value to reset. Shown to the hundredth. Limited to ±30 s.
- **Align to This Frame**: pause where a sign first appears (◀ ▶ step one frame) and tap
  the row: the sign (or line) starting nearest that moment in the file starts on exactly
  that frame. For signs timed to a BD shot change that sits a few frames apart from
  Netflix's master, which a dialogue-based match cannot see.
- **Match Netflix Timing**: plays the episode against Netflix's own subtitles (English if
  there are any), heard but not drawn, for about 1–2 minutes, then lines their start times
  up with the fansub's spoken lines (signs, songs and karaoke are left out). A confident
  result sets the delay, and a speed correction if the release drifts over 5+ minutes;
  the log records the result, the Netflix episode length and the fansub's last line.
  Tap the row again to stop early.
- **Stats**: a glass panel at the top right, laid out like mpv's statistics: codec, frame
  rate, size, on-screen size, any resolution / bitrate cap, bitrates, download speed,
  audio format, dropped frames, buffer, tracks and the fansub's timing. The values are what
  AVFoundation reports; "–" means it gave none. A change of picture is written to the log.
- **Quality log**: `NXSubs.log` records, on lines starting `quality:`, every video stream
  Netflix's manifest filter was shown (with its allow or reject answer) and the variants
  AVPlayer was given; `checked its first stream` shows each filter hook is reached.
  Up to 600 lines per manifest (a line says when that runs out). Playback errors are
  logged too, marked `WITH FULL QUALITY ON` when the switch had let a stream through.
- **Timing probe**: `NXSubs-timing.txt` records Netflix's own stream timing, to compare
  with a Blu-ray's cuts: each movie header's fragment durations and the segment durations
  of the playlists AVPlayer is given, plus the playing item's exact duration. Numbers
  only, no URLs. **Share Debug Log** sends it along with the log. Close and reopen Netflix
  before the episode you want recorded.
- **Full Quality** (menu, off by default): Netflix 26.7.0 can reject its higher-VMAF
  streams, 1080p included, on a phone. With the switch on, a rejected stream is let through
  if its height passes the filter's screen rule. Close and reopen Netflix after changing it,
  since a title's streams may already have been filtered. Uses more data.
- While the fansub is on, Netflix's own subtitles are switched off in the player
  (AVFoundation) and come back when it is switched off.
- The menu grows out of its button and shrinks back into it, like iOS's own menus.
- While the menu is open Netflix's controls are hidden (the picture and subtitles stay).
  Tap outside the menu to close it. Swipes on the player are off while it is open.

Gestures on the player (with haptics). Brightness and volume use Outplayer's zones
(read from Outplayer 2026.13), judged by where the finger first touches: the left 30 %
of the screen, the right 30 %, and nothing in the middle. The swipe HUD uses the same
Liquid Glass as the menu.

| Gesture | Action |
| --- | --- |
| Swipe left / right | Seek, with Outplayer's seek HUD (tick every 10 s, bump at the ends) |
| Swipe up / down, right 30 % | Volume (tick every 1 %) |
| Swipe up / down, left 30 % | Brightness (tick every 1 %) |
| Tap and hold | 2× speed while held |
| Two-finger tap | Play / pause; both fingers on the picture, away from the screen's edges |
| Pinch | Zoom, with Outplayer's levels (below) |
| Two-finger swipe | Move a picture zoomed past the screen's edges |

Zoom follows Outplayer 2026.13 (read from its app): the pinch is free from **Fit in Safe
Area** up to about four times that, with three levels to land on: safe area, **Fit**, and
**Fill Screen**. Within 8 % of a level you feel a tick and the HUD names it; letting go
there takes it. In between the HUD shows the size in percent of Fit. The spot between
your fingers stays under them. The zoom is kept for the next episode until Netflix is
closed. Netflix's own two-step pinch is replaced; its zoom button still works and ends
the pinch zoom. Signs stay on their place in the picture; dialogue stays on screen when
the picture is cut off (libass margins, as in mpv). Netflix's own subtitles are not
zoomed.

The side buttons bring up iOS's own volume pill; a volume swipe shows only the swipe
HUD. A volume view in the window is what keeps the pill away, so the tweak's is there
only around a swipe, and any invisible one of Netflix's is hidden while the player shows
(the log says `volume: hid Netflix's invisible volume view` if one was found).

Netflix's own brightness bar is removed (the left swipe replaces it): its view
(`NFUISystemBrightnessViewRefresh`) is given an empty mask and takes no touches.

**Picture in picture** (confirmed on iOS 27.0.1; relies on private iOS windows): iOS's floating window shows
the video only, so while it runs the fansub is drawn into the window iOS keeps for it
inside the app. Older iOS calls it `PGHostedWindow`; on iOS 27.0.1 the log showed no
window of that class, but a plain one shaped like the video that only the internal
window list holds, and that is used. If another episode
starts while floating, no fansub is shown until it is opened in the app again. Log
lines start with `pip:`.

Netflix keeps its own taps, buttons, timeline and double-tap skip. While its controls
show, a hold or a sideways swipe that starts on the timeline's row or below it is
Netflix's (the row is found by the "Remaining Time" text it exposes, so this needs
Netflix in English). Brightness and volume swipes work from there too. The log lines
starting with `swipe:` say where each finger landed and why one was ignored. A swipe or hold does not bring up Netflix's controls: Netflix's taps wait for
it, and its touches are cancelled once it starts. The HUD is centred along the top
edge. Only a full-screen player is used, so the Home screen's trailers are left alone.

The debug log notes the app going inactive or to the background, memory warnings, each
new playing item and the memory in use once a minute, to narrow down an app that dies.

- The delay is set in the Fansub menu (no gesture changes it). It is remembered per file, and a new file starts from the last delay used
  (a release is usually off by the same amount on every episode).
- A manually loaded file stays loaded after Netflix restarts; with a folder set, the
  episode's file is loaded again instead.

## Native row (branch `native-row`, not yet tested on a device)

A **Fansub** row inside Netflix's own Audio & Subtitles list. Netflix 26.7.0
(`com.netflix.Netflix_v26.7.0_und3fined.ipa`) only: the values are in
`NXNativeOffsets.h`.

- Tapping the row switches the fansub on and sets Netflix's subtitles to Off; with no
  file loaded it opens the importer. Tapping a Netflix subtitle, or Netflix's Off,
  switches the fansub off.
- The row is also added when Netflix has no subtitles for a title.
- Once the row has been shown, the older tap detection on Netflix's list stands aside.
- Netflix redraws its list only when its own selection changes. For Fansub to Off and
  back (Netflix is on Off both times), it is first given another of its options, then
  the intended one a moment later, so the checkmark moves.
- Needs the executable patched; build the IPA instead of injecting in Sideloadly:

      python tools/patch_ipa.py <stock.ipa> out/NXSubs.dylib Netflix_26.7.0_NXSubs_native.ipa

  Then sign and install it with Sideloadly **without** injecting the dylib.
- How: four one-instruction patches in `Argo` branch to stubs in unused header padding,
  which call the dylib through three pointers in unused `__DATA` space. Until the dylib
  fills them, the stubs behave like the original code.

## Install

1. Get `NXSubs.dylib` from the latest GitHub Actions run (artifact **NXSubs**).
2. In Sideloadly, inject it into the Netflix IPA (Advanced options → Inject dylibs).
3. Sign and install as usual.

## How it works

- `Tweak.m` hooks two methods of one Netflix view, the brightness bar it removes, and
  `NXPiP.m` notes picture in picture controllers as they are given a delegate. Otherwise
  the tweak only looks at Netflix's views and uses public UIKit / AVFoundation calls.
- Twice a second the tweak looks through the app's windows for a visible `AVPlayerLayer`
  (Netflix plays through AVFoundation). While one is on screen it adds a subtitle layer over
  the video rectangle (`videoRect`), an HUD and gesture recognizers on the window that run
  alongside Netflix's (`cancelsTouchesInView = NO`, never on Netflix's controls). Seeking
  and speed go through the `AVPlayer`; volume through an off-screen `MPVolumeView`, in
  the window only around a volume swipe.
- The subtitles are a bare `CALayer`, never a view. Netflix 26.7.0's
  `NFUIPlaylistPlayerView2` replaces all of its layer's sublayers when it shows, hides or
  removes a player, and the tweak's view inside it is what the app crashed on (crash
  reports of 2026-12-04). The layer is put back when Netflix takes it out.
- `NXSubtitles.m` loads the file into libass (SRT/VTT are converted to a simple ASS
  script first) and, on every screen refresh, renders the frame for the player's
  current time minus the delay, blending libass's bitmaps into one image.
- `ci/build-libass.sh` cross-compiles libass 0.17.5 with FreeType, FriBidi and HarfBuzz
  (from Meson's WrapDB) as static arm64 iOS libraries, using Core Text for system fonts.

- Netflix's own subtitle layers (class names containing `Subtitle`, `Caption` or
  `Legible`) are made transparent while a file is on. The episode comes from the
  player's `S1:E2` title.
- The Fansub button is placed by finding Netflix's top-bar buttons through their
  accessibility labels (`Cast…`, `…Lock…`, `Picture in Picture`) and their siblings in
  the same row. In a stack view it is appended; otherwise Netflix's buttons get a
  translation one slot to the left and ours takes the last slot. Without those buttons
  it sits opposite Netflix's close (X) button. The log records which way was used.

Debug log: **Share Debug Log** in the Fansub menu.
