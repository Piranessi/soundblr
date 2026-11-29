# SoundBlr

![SoundBlr: music without the distracting lyrics](docs/card.png)

This app lets you muffle whatever music apps you want into those 2020 "muffled bedroom or empty mall edits" live, goes thru apple's perms but its all offline.

Made with Claude for macOS 27.2.1

## What it does

- Blurs only the apps you switch on. Everything else plays as normal.
- Four presets (Soft, Heavy, Airy and Clean), and four sliders to make your own: Blur, Reverb, Reverb Length and Narrow Stereo.
- Each app can have its own preset and its own speaker.
- With every slider at zero, which is what the Clean preset is, an app's sound is passed through unchanged. That makes SoundBlr a plain per-app speaker switch as well.
- One switch turns it on and off. So does Control-Option-B.
- No network access. Nothing is recorded or saved.

## Requirements

- macOS 14.2 or later. That is when Apple added the audio feature the app relies on. It was built
  and used on one Mac running macOS 27.2.1, so earlier versions are untested.
- An Apple silicon Mac for the download. The app has not been tried on an Intel Mac; building it
  from source there may work.

## Install

1. Download the latest `.dmg` from the Releases page and drag SoundBlr into Applications.
2. Open it. The app is not notarized by Apple, so macOS will refuse the first time. Go to
   System Settings → Privacy & Security, scroll down, and choose **Open Anyway**.
3. When macOS asks, allow System Audio Recording. This is the permission that lets SoundBlr hear the
   apps you pick so that it can play them back softened.

SoundBlr then lives in the menu bar. Click its icon, switch on the apps you want blurred, and pick
a preset.

## Build it yourself

You need the Xcode Command Line Tools (`xcode-select --install`). Xcode itself is not required.

```sh
./build.sh
open SoundBlr.app
```

`./build.sh dmg` also makes a disk image in `dist/`. An app you build yourself opens without the
Privacy & Security step.

The whole app is one file, `main.swift`. `make_icon.swift` draws the icon during the build.

## How it works

SoundBlr uses Core Audio process taps, which arrived in macOS 14.2. For each app you switch on, it
taps that app's sound, mutes the original, and plays back a processed copy:

- a low-pass filter removes the high frequencies, where consonants are, so words stop being
  intelligible while the tune and the beat remain;
- reverb smears what is left in time;
- stereo narrowing folds the sound toward the centre.

Apps you have not switched on are never touched.

## Licence

MIT. See [LICENSE](LICENSE).
