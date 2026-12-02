# NXSubs

Your own subtitles (fansub `.ass`, or `.srt` / `.vtt`) and Outplayer-style gestures in
Netflix, sideloaded on iPhone. Made for Netflix 26.7.0 (`com.netflix.Netflix_v26.7.0_und3fined.ipa`).

Subtitles are drawn by **libass**, the renderer mpv uses, so styles, positions, signs,
karaoke and fonts look like they do in mpv/Outplayer.

## Use it

On the player screen a **subtitles button** (speech bubble) appears at the right edge
whenever Netflix's controls are showing. It opens the menu:

- **Load Subtitle File…**: pick an `.ass` / `.srt` / `.vtt` (fansub files with their
  fonts embedded work as they are; loose font files can be picked in the same go).
- **Choose Subtitle Folder…**: pick a folder of episode files once. When Netflix shows
  `S1:E2`, the file named `…S01E02…` loads by itself (also `E02`, ` - 02` in season 1).
- Delay −0.5 s / +0.5 s / reset, **Show Netflix's Subtitles Too** (hidden by default
  while yours are on), Turn Off, Stop Using the Folder, Share Debug Log.

Gestures (with haptics):

| Gesture | Action |
| --- | --- |
| Swipe left / right | Seek, with Outplayer's seek HUD (tick every 10 s, bump at the ends) |
| Swipe up / down, right side | Volume (tick every 5 %) |
| Swipe up / down, left side | Brightness (tick every 5 %) |
| Tap and hold | 2× speed while held |
| Two-finger tap | Play / pause |
| Two-finger swipe left / right | Subtitle delay (0.1 s per 10 pt; + shows lines later) |
| Two-finger hold | The subtitle menu |

Netflix keeps its own taps, buttons, scrubber and double-tap skip. The HUD sits at the
top left, under Netflix's title.

- The delay is remembered per file, and a new file starts from the last delay used
  (a release is usually off by the same amount on every episode).
- A manually loaded file stays loaded after Netflix restarts; with a folder set, the
  episode's file is loaded again instead.

## Install

1. Get `NXSubs.dylib` from the latest GitHub Actions run (artifact **NXSubs**).
2. In Sideloadly, inject it into the Netflix IPA (Advanced options → Inject dylibs).
3. Sign and install as usual.

## How it works

- `Tweak.m` hooks no Netflix method. Twice a second it looks through the app's windows
  for a visible `AVPlayerLayer` (Netflix plays through AVFoundation). While one is on
  screen it adds a subtitle view over the video rectangle (`videoRect`), an HUD, a
  button, and gesture recognizers on the window that run alongside Netflix's (`cancelsTouchesInView
  = NO`, never on Netflix's controls). Seeking and speed go through the `AVPlayer`; volume
  through an off-screen `MPVolumeView`.
- `NXSubtitles.m` loads the file into libass (SRT/VTT are converted to a simple ASS
  script first) and, on every screen refresh, renders the frame for the player's
  current time minus the delay, blending libass's bitmaps into one image.
- `ci/build-libass.sh` cross-compiles libass 0.17.5 with FreeType, FriBidi and HarfBuzz
  (from Meson's WrapDB) as static arm64 iOS libraries, using Core Text for system fonts.

- Netflix's own subtitle layers (class names containing `Subtitle`, `Caption` or
  `Legible`) are made transparent while a file is on. The button follows the visibility
  of Netflix's "Audio & Subtitles" control; the episode comes from its `S1:E2` title.

Debug log: subtitles button → Share Debug Log.
