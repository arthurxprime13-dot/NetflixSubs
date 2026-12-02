# NXSubs

Your own subtitles (fansub `.ass`, or `.srt` / `.vtt`) and Outplayer-style gestures in
Netflix, sideloaded on iPhone. Made for Netflix 26.7.0 (`com.netflix.Netflix_v26.7.0_und3fined.ipa`).

Subtitles are drawn by **libass**, the renderer mpv uses, so styles, positions, signs,
karaoke and fonts look like they do in mpv/Outplayer.

## Use it

Turn Netflix's own subtitles **off**, then on the player screen:

| Gesture | Action |
| --- | --- |
| **Two-finger hold** | Subtitle menu: load a file, delay ±0.5 s, reset delay, turn off, share debug log |
| Two-finger swipe left / right | Subtitle delay (0.1 s per 10 pt; + shows lines later) |
| Swipe left / right | Seek, with Outplayer's seek HUD |
| Swipe up / down, right side | Volume |
| Swipe up / down, left side | Brightness |
| Tap and hold | 2× speed while held |
| Two-finger tap | Play / pause |

Netflix keeps its own taps, buttons, scrubber and double-tap skip.

- **Load Subtitles…** opens Files. Pick the subtitle file, and optionally its font files
  (`.ttf`/`.otf`/`.ttc`) in the same pick: fonts are kept and used for every file after.
  Fonts embedded in the `.ass` itself are used too; missing fonts fall back to iOS fonts.
- The last file stays loaded after Netflix restarts. The delay is remembered per file.
- Fansubs are timed to TV/BD releases: if Netflix's cut starts earlier or later, fix it
  with the two-finger swipe once per episode.

## Install

1. Get `NXSubs.dylib` from the latest GitHub Actions run (artifact **NXSubs**).
2. In Sideloadly, inject it into the Netflix IPA (Advanced options → Inject dylibs).
3. Sign and install as usual.

## How it works

- `Tweak.m` hooks no Netflix method. Twice a second it looks through the app's windows
  for a visible `AVPlayerLayer` (Netflix plays through AVFoundation). While one is on
  screen it adds a subtitle view over the video rectangle (`videoRect`), an HUD, and
  gesture recognizers on the window that run alongside Netflix's (`cancelsTouchesInView
  = NO`, never on Netflix's controls). Seeking and speed go through the `AVPlayer`; volume
  through an off-screen `MPVolumeView`.
- `NXSubtitles.m` loads the file into libass (SRT/VTT are converted to a simple ASS
  script first) and, on every screen refresh, renders the frame for the player's
  current time minus the delay, blending libass's bitmaps into one image.
- `ci/build-libass.sh` cross-compiles libass 0.17.5 with FreeType, FriBidi and HarfBuzz
  (from Meson's WrapDB) as static arm64 iOS libraries, using Core Text for system fonts.

Debug log: two-finger hold → Share Debug Log.
