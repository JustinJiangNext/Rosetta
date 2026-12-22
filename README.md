# Rosetta

A lightweight macOS app for converting videos, animated images, and subtitles. Drop a file or a whole folder, choose an output, and convert it locally with FFmpeg.

<p align="center">
  <a href="docs/images/rosetta.png"><img src="docs/images/rosetta.png" width="49%" alt="Rosetta's drop area and format menus"></a>
  <a href="docs/images/conversion.png"><img src="docs/images/conversion.png" width="49%" alt="A MOV file ready to convert to MP4 with H.264 video and AAC audio"></a>
</p>

## Install with Homebrew

You'll need macOS 14 or later, Swift 6, and [Homebrew](https://brew.sh/). If you don't have Apple's Command Line Tools, run `xcode-select --install` and finish the installation first.

Run these commands once. Homebrew installs [ffmpeg-full](https://formulae.brew.sh/formula/ffmpeg-full), builds and signs Rosetta locally, and adds a shortcut to **Applications**.

```sh
brew tap justinjiangnext/rosetta https://github.com/JustinJiangNext/Rosetta.git
brew install justinjiangnext/rosetta/rosetta justinjiangnext/rosetta/rosetta-app
```

Open **Finder → Applications → Rosetta**. To keep it in the Dock, right-click its icon while it's open and choose **Options → Keep in Dock**. The `rosetta` Terminal command also works.

Already installed the formula? Run `brew update` followed by `brew install --cask justinjiangnext/rosetta/rosetta-app` to add just the shortcut. It follows upgrades and leaves any existing app with the same name untouched.

| Task | Command |
| --- | --- |
| Update | `brew upgrade justinjiangnext/rosetta/rosetta` |
| Remove the shortcut | `brew uninstall --cask justinjiangnext/rosetta/rosetta-app` |
| Uninstall the app after removing the shortcut | `brew uninstall justinjiangnext/rosetta/rosetta` |
| Remove the tap after uninstalling | `brew untap justinjiangnext/rosetta` |

## Build from source

To work on the latest code yourself, clone the repository and run the Makefile.

```sh
git clone https://github.com/JustinJiangNext/Rosetta.git
cd Rosetta
brew install ffmpeg-full
make
open Rosetta.app
```

`make` builds and signs the app locally for your Mac. You can move **Rosetta.app** into Applications. Keep FFmpeg installed.

Rosetta prefers `ffmpeg-full` for encoders such as WebP and Vorbis. It also recognizes a standard Homebrew FFmpeg installation under `/opt/homebrew` or `/usr/local`. Available codecs depend on your FFmpeg build.

## Convert files

1. Drop files or folders into the window, or press **⌘O** to browse. Rosetta searches nested folders and skips hidden files, app packages, symbolic links, and still images.
2. Choose an output format. For movies, the video and audio menus show compatible codecs.
3. Choose whether to keep your originals, then click **Convert**.

> [!IMPORTANT]
> **Replace originals in place** is on by default. Uncheck it to save copies beside the originals. For a first run, try a copy of one short clip.

Rosetta inspects each movie with `ffprobe` and automatically copies compatible tracks without re-encoding them. Changing only the container can be a lossless remux. Changing only the audio codec keeps the original video. If the new container rejects a copied track, Rosetta retries with encoding.

Rosetta writes to a temporary folder next to each source and checks that the first frame or subtitle stream can be read. In replacement mode it keeps the base name, changes the extension as needed, and stops if another file already occupies the destination. In copy mode it adds a number to resolve conflicts.

Progress uses FFmpeg's output timestamp and the input duration. Short remuxes can finish almost instantly. If the duration is unknown, progress advances when the file finishes. Each file counts equally in a batch.

**Cancel** stops unfinished conversions. Completed files stay saved.

## Supported formats

| Type | Options |
| --- | --- |
| Video containers | MP4, MKV, MOV, AVI, WebM, FLV, TS, M4V, 3GP, MXF, WMV |
| Video codecs | H.264, H.265, AV1, VP8, VP9, MPEG-2, MPEG-4, ProRes, FFV1 |
| Audio codecs | AAC, MP3, Opus, FLAC, Vorbis, PCM, AC-3 |
| Animated images | GIF, WebP, APNG |
| Text subtitles | SRT, ASS, WebVTT |

Rosetta starts a batch with up to two files. While files are waiting, it measures total frames per second across active jobs in three-second windows. It tries one more job at a time, up to half the active CPU count (with a minimum of two). If throughput improves by less than 5%, Rosetta lets the extra job finish and keeps the previous limit for the rest of the batch. Short batches and jobs without frame counts stay at two or fewer.

For H.264, H.265, and ProRes, Rosetta tries Apple's VideoToolbox and falls back to CPU encoding if needed.

- **Movies** use the first video track and available audio tracks. FLV uses only the first audio track. MP4, MKV, MOV, WebM, M4V, and 3GP can also carry embedded text subtitles.
- **Animations** omit audio. Converting a movie to an animation with replacement enabled removes the source movie.
- **Subtitles** can be converted between text formats or extracted if the first embedded subtitle track is text. Extraction always keeps the source movie. Image-based subtitles require OCR.

See [Format.swift](Sources/Format.swift) for the codec combinations available in each container. M4V uses the MP4 container and WMV uses ASF. For unsupported MXF frame rates, Rosetta retries at 30 fps.

## Tests

Run `make test` to generate temporary media and exercise the converter. The suite compares copied packets byte for byte and checks progress, mixed audio tracks, nested folders, naming conflicts, cancellation, subtitle extraction, and round trips through every video container and animation format. It samples audio and video pairings across the codec menus.

## License

[MIT + NO CLAUDE (MITNC-1.0)](LICENSE) · Copyright © 2026 Justin Jiang

This [source-available license](https://github.com/the-shop/mitnc) grants MIT-style permissions with an exclusion for Anthropic and the parties defined in Section 2.
