# NXSubs

Your own subtitles (fansub `.ass`, or `.srt` / `.vtt`) and Outplayer-style gestures in
Netflix, sideloaded on iPhone. Made for Netflix 26.7.0 (`com.netflix.Netflix_v26.7.0_und3fined.ipa`).

Subtitles are drawn by **libass**, the renderer mpv uses, so styles, positions, signs,
karaoke and fonts look like they do in mpv/Outplayer.

## Use it

Open Netflix's own **Audio & Subtitles** screen. Netflix's real **Subtitles** list has a
**Fansub: …** row with Netflix's own checkmark. A separate **Fansub Settings** panel sits
in the Audio column for files, folders and timing:

```
Fansub Settings
✓ Off
  Dragon Maid S01E01        <- your file: tap to switch it on
  Import Subtitles
  Folder: Dragon Maid S1 subs   Stop
  Delay  −0.5  +1.0 s  +0.5      (while the fansub track is on; tap the value to reset)
```

- Picking the real **Fansub: …** row hides Netflix's subtitles and selects Netflix's **Off**
  track underneath, while Netflix draws the checkmark on the fansub row. Picking any real
  Netflix row, including **Off**, switches the fansub track off; the file stays loaded, so
  one tap brings it back. If no file is loaded, picking the row opens the subtitle importer.
- **Import Subtitles**: an `.ass` / `.srt` / `.vtt` (fansub files with embedded fonts work
  as they are; loose font files can be picked in the same go). An import is picked.
- **Folder**: pick a folder of episode files once. When Netflix shows `S1:E2`, the file
  named `…S01E02…` loads by itself (also `E02`, ` - 02` in season 1).
- Triple-tap the **Fansub Settings** heading to share the debug log.

Gestures on the player (with haptics):

| Gesture | Action |
| --- | --- |
| Swipe left / right | Seek, with Outplayer's seek HUD (tick every 10 s, bump at the ends) |
| Swipe up / down, right side | Volume (tick every 1 %) |
| Swipe up / down, left side | Brightness (tick every 1 %) |
| Tap and hold | 2× speed while held |
| Two-finger tap | Play / pause (haptic only) |
| Two-finger swipe left / right | Subtitle delay (0.1 s per 10 pt; + shows lines later) |

Netflix keeps its own taps, buttons, scrubber and double-tap skip. A swipe or hold does
not bring up Netflix's controls: Netflix's taps wait for it, and its touches are
cancelled once it starts. The HUD sits at the top left, under Netflix's title. Only a
full-screen player is used, so the Home screen's trailers are left alone.

- The delay is remembered per file, and a new file starts from the last delay used
  (a release is usually off by the same amount on every episode).
- A manually loaded file stays loaded after Netflix restarts; with a folder set, the
  episode's file is loaded again instead.

## Install

1. Get `NXSubs.dylib` from the latest GitHub Actions run (artifact **NXSubs**).
2. In Sideloadly, inject it into the Netflix IPA (Advanced options → Inject dylibs).
3. Sign and install as usual.

## How it works

- `Tweak.m` hooks the player/UI subtitle-option boundary in Netflix 26.7.0. It appends a
  fansub option to `availableSubtitleOptions` in `AudioSubtitleManager` / V3, the player
  fallbacks, and the newer `NFUIPlayerInternal` selection callback. It also discovers and
  hooks the concrete `subtitleAudioController` returned by each playback path, including
  module-specific Swift controller variants, and logs the controller and option-object types.
  Selecting the row selects Netflix's real Off option underneath; selected-option getters
  report the fansub option so Netflix's own list shows the checkmark. The custom option keeps
  Off's media identifiers as a fallback; Netflix's manifest and stored track collections are
  not modified. This integration is version-specific and logs missing methods and providers.
- Twice a second the tweak looks through the app's windows for a visible `AVPlayerLayer`
  (Netflix plays through AVFoundation). While one is on screen it adds a subtitle view over
  the video rectangle (`videoRect`), an HUD and gesture recognizers on the window that run
  alongside Netflix's (`cancelsTouchesInView = NO`, never on Netflix's controls). Seeking
  and speed go through the `AVPlayer`; volume through an off-screen `MPVolumeView`.
- `NXSubtitles.m` loads the file into libass (SRT/VTT are converted to a simple ASS
  script first) and, on every screen refresh, renders the frame for the player's
  current time minus the delay, blending libass's bitmaps into one image.
- `ci/build-libass.sh` cross-compiles libass 0.17.5 with FreeType, FriBidi and HarfBuzz
  (from Meson's WrapDB) as static arm64 iOS libraries, using Core Text for system fonts.

- Netflix's own subtitle layers (class names containing `Subtitle`, `Caption` or
  `Legible`) are made transparent while a file is on. The Fansub section is added to
  the view holding the "Audio" and "Subtitles" headings of Netflix's Audio & Subtitles
  screen; the episode comes from its `S1:E2` title.

Debug log: triple-tap the Fansub Settings heading.
