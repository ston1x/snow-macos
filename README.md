# Snow for macOS

Snow that falls over your desktop and piles up on your windows.

A small homage to *Snow 1.0* by Marcin Smereka, written from scratch in Swift
with no dependencies. It contains none of the original's code, but the way snow
settles follows how the original behaves.

![image](https://github.com/ston1x/snow-macos/blob/main/snow-screenshot.png?raw=true)

## Features

- Powdery snow falls over everything on every display, and clicks pass straight through it
- It settles wherever there is contrast: windows, desktop icons, big text, the Dock
- Clumps grow into deep drifts, and optionally pile up along the bottom of the screen
- Snow falls off anything that moves, closes or changes
- Four amounts, from Light to Blizzard, three depths, and optional wind
- Lives in the menu bar, with no Dock icon

- Optionally snows over full-screen apps too (off by default)

Snow stays off the menu bar, and doesn't settle on pure white.

## Depth

Under **Pile Up** in the menu, choose how far snow may build up from the edge it landed on:

| Option | Limit | What it looks like |
|---|---|---|
| Dusting | 12 points | A thin crust along edges; windows and icons keep their shape |
| Deep (default) | 100 points | Thick piles on windows, icons and headings, which can hide them |
| Bury Everything | None | Piles keep growing and merging, and can eventually cover the screen, as in *Snow 1.0* |

The pile along the bottom of the screen follows the same setting, but drifts unevenly
between 40% and 100% of the limit.

At any depth, snow can cover text that stays unchanged for a long time. It falls off as
soon as the text scrolls or changes.

Depth only changes where piles stop, not how fast they grow; for faster growth, choose a
heavier amount. Choosing a smaller depth keeps the snow that is already there, so use
**Clear Snow** to start over. Clicks always pass through, however deep it gets.

## Screen Recording permission

To find edges to settle on, Snow has to see the screen, so macOS asks you to allow
Screen Recording. Pictures stay in memory only until the next one arrives; they are
never saved or sent anywhere. macOS shows its recording indicator while Snow runs.

Without the permission Snow still works, but only settles on window edges and the
bottom of the screen. To change your mind, use **System Settings → Privacy & Security
→ Screen & System Audio Recording**, then quit and reopen Snow.

## Build

Requires macOS 14 or later and Xcode or its Command Line Tools.

```sh
./build.sh
open Snow.app
```

This creates `Snow.app`, a universal app for Apple Silicon and Intel, and
`Snow.zip`, a copy to share.

## Opening a shared copy

The app isn't notarized by Apple, so macOS blocks a downloaded copy the first time:

1. Unzip it, move Snow to Applications and open it. Click **Done** on the warning.
2. Go to **System Settings → Privacy & Security** and click **Open Anyway** next to Snow.

To quit, use the snowflake in the menu bar.

## Development

All the code is in `main.swift`. To check the snow without watching the screen,
simulate it and save a picture (here, 150 seconds of snowfall):

```sh
Snow.app/Contents/MacOS/Snow --snapshot out.png 150 [background.png]
```

Without a background picture it draws plain window outlines; it never captures your
screen. It doesn't go through the live overlay window, so check changes to that in the
running app.

The app is signed ad hoc, so macOS treats every build as a new app. If Screen Recording
looks allowed but doesn't work after a rebuild, reset it and allow it again:

```sh
tccutil reset ScreenCapture local.snowmacos
```
