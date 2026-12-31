# Coagulate

[![CI](https://github.com/adityadaniel/coagulate/actions/workflows/ci.yml/badge.svg)](https://github.com/adityadaniel/coagulate/actions/workflows/ci.yml)

Coagulate is a screen capture app for macOS, written in the [Blood](https://github.com/QAInsights/blood)
programming language. It runs in the menu bar. It takes screenshots, records the screen, and has an
editor for marks and text.

![The Coagulate editor with an arrow, a text, a highlight, step numbers and a blur on a sample picture](docs/editor.png)

## Features

- **Capture:** area, window, full screen, one display, freehand shape, delay, and scrolling pages.
  Desktop icons stay out of the picture by default; you can turn this off in Settings. A window capture
  can sit on the desktop wallpaper or on a picture of your choice, with a shadow and rounded corners.
  Turn this off to get the usual window picture.
- **Recording:** video with microphone, Mac sound, webcam, pointer and click effects. Trim and GIF export.
- **Editor:** arrows, lines, shapes, pen, text, blur, pixelate, highlighter, magnifier, step numbers,
  emoji and crop, with undo. It can find and blur sensitive text. The Background tool puts the picture
  on a gradient wallpaper, a blurred copy of the picture, your own picture, or a plain color, with
  padding, inset, auto-balance, shadow, corners, alignment and an output ratio.
- **Sharing:** clipboard, PNG or JPG files, drag and drop, share sheet, pinned pictures, text
  recognition, and upload with a link. A new capture shows a small quick panel in the corner, and
  closes it after a time that you set.
- **History and settings:** search old captures, and change shortcuts, file names, folders and formats.
  Each capture is saved in the save folder.

## Screenshots

| Launcher | Recording settings |
|---|---|
| ![The launcher with nine capture and recording modes](docs/launcher.png) | ![The recording settings with webcam and pointer options](docs/settings.png) |

![The history with three sample captures and the actions for one of them](docs/history.png)

## Requirements

- macOS 15 or later
- Blood 0.0.23
- Xcode Command Line Tools

## Build and run

```sh
blood pkg fetch          # one time, to download the packages
sh packaging/bundle.sh
open build/Coagulate.app
```

If Coagulate already runs, quit it from the menu bar first.

The script signs with the first "Apple Development" certificate that it finds, so macOS keeps the
permissions between builds. To select a different signature:

```sh
SIGN_ID="certificate name" sh packaging/bundle.sh
SIGN_ID=- sh packaging/bundle.sh   # ad hoc: macOS asks for permission again after each build
```

## Permissions

| Permission | Used for |
|---|---|
| Screen Recording | All captures and recordings. Restart the app after you turn it on. |
| Accessibility | Automatic scrolling in a scrolling capture. You can also scroll by hand. |
| Microphone, Camera | Recordings, only when you turn them on in Settings |

## Default shortcuts

All shortcuts use Control + Shift. You can change them in Settings.

On the first start, Coagulate shows a setup window that can turn off the macOS screenshot shortcuts
(⌘⇧3, ⌘⇧4 and ⌘⇧5) and use them for Coagulate instead: full screen, area, and the launcher. Open it
again from the menu bar (Set Up Shortcuts…) or from Settings, Shortcuts. The setup keeps a copy of
the old values, so you can turn the macOS shortcuts back on.

| Key | Action | Key | Action |
|---|---|---|---|
| 1 | Full screen | 6 | Scrolling page |
| 2 | Area | 7 | Copy text from the screen |
| 3 | Window | 8 | Start or stop a recording |
| 4 | Freehand shape | 9 | History |
| 5 | After a delay | 0 | Launcher |

## Uploads

Uploads are off until you turn them on in Settings, Sharing. A capture can go to:

- **This Mac:** a local server. The links work only on this Mac, while the app runs.
- **Web address:** your own server that accepts a file form.
- **S3 storage:** a bucket with an S3 interface.

Secrets go to the macOS Keychain, not to the settings file.

## Your files

- Captures, history and settings: `~/Library/Application Support/Coagulate`
- Saved pictures: `~/Documents/coagulate`, or the folder that you select

## Development

```sh
blood check       # find errors
blood lint        # style advice
blood test        # all tests
blood test app    # one package
```

Run `blood pkg lock` after you change a `package.blood` file.

Some tests need screen access and show windows, so they do nothing until you turn them on:
`COAGULATE_LIVE=1` for recording and `COAGULATE_LIVE_OVERLAY=1` for the selection overlay.

| Folder | Job |
|---|---|
| `app` | Windows, menu commands and the main loop |
| `editor`, `annotate` | The editor window, and its document model |
| `capture`, `record` | Screenshots, and video |
| `raster` | Picture files, effects and scroll joining |
| `share`, `shell` | Sharing and text recognition; menu bar, shortcuts, settings and history |
| `native` | Events and permissions from macOS |
| `packaging` | Icon, `Info.plist` and the build script |

See [ARCHITECTURE.md](ARCHITECTURE.md) for the package rules, events and commands.

## Known limits

- Not tested yet: a real camera and microphone, a second display, automatic scrolling in other apps,
  and uploads to a real web server or S3 service.
- If accurate text recognition takes more than 8 seconds, a faster and less exact method is used.
  Always check the result of "hide sensitive".
- The windows stop for a short time while a very long scrolling capture is joined.
- The upload secret is visible while you type it, because Blood's `ui` has no password field.
- A rotated video from another app is not turned in a GIF.

## License

MIT. See [LICENSE](LICENSE).
