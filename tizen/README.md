# Plezy on Samsung Tizen TVs

Tizen 6.0 (2021 models) or later, built with
[flutter-tizen](https://github.com/flutter-tizen/flutter-tizen).

## Build

1. Install flutter-tizen `3.47.1-tizen.1.1.2` and the Tizen SDK
   ([guide](https://github.com/flutter-tizen/flutter-tizen/blob/master/doc/install-tizen-sdk.md)).
2. Install Zig for the SQLite cross-build: `pip install ziglang==0.17.1`.
3. Run `tizen/build.sh`. The package lands in `build/tizen/tpk/`.

The `Tizen TV` GitHub workflow does the same and uploads the package as the
`plezy-tizen` artifact.

## Install on a TV

A retail TV only installs packages signed with a Samsung certificate that lists
that TV.

1. On the TV open Apps, press 1 2 3 4 5 on the remote, turn Developer mode on,
   enter your computer's IP address and restart the TV.
2. In the Tizen SDK's Certificate Manager create a **Samsung** certificate
   profile for TV (needs a Samsung account). Connect first with
   `sdb connect TV_IP` so the TV's ID is filled in.
3. Either build with it (`tizen/build.sh --security-profile NAME`) or re-sign a
   downloaded package: `tizen package -t tpk -s NAME -- plezy.tpk`.
4. `tizen install -n plezy.tpk -t TV_NAME` (`sdb devices` shows the name).

## How it differs from other platforms

Playback uses the TV's own player through `video_player_videohole`, not mpv:

- Shaders, mpv settings, audio passthrough, loudness normalization, downmix and
  refresh-rate matching are unavailable. Zoom modes other than fit fill the
  screen.
- Which containers and codecs direct-play is up to the TV. Choose a lower
  quality to have the server transcode anything it rejects.
- External subtitles (SRT, WebVTT, ASS) are drawn as plain text. Image-based
  subtitles (PGS, VobSub) are not drawn; have the server burn them in.
- Files are handed to the TV's player over loopback (`TizenStreamProxy`). The TV
  refuses to seek in some of them (error -26476510, "invalid state"). A Matroska
  file is then opened again at the wanted time, so resuming and skipping take a
  moment and land on the key frame before it (or the next one, when skipping
  ahead would otherwise not move).
- No downloads, external players or system media controls.
