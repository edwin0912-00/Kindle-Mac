# Kindle Screen for Mac

Turn a Kindle Paperwhite into a quiet, grayscale companion for your Mac: a browser-based second display, optional touch controls, a read-only terminal, editable checklist, and wallpaper tools. The native menu-bar app supervises the display service and provides the main controls.

This is a low-refresh e-ink companion, not a video monitor. A recorded M2 Max run measured about 90 ms per changed frame; the measurement log is not included in this repository. Actual Kindle refresh and browser decode add delay and cap practical updates around 1–2 frames per second.

[Build on Mac](#build-the-mac-app) · [Device setup](#command-line-tools) · [Security](#network-and-data-handling) · [Credits](CREDITS.md)

<p align="center">
<img src="assets/native-panel.png" width="30%" alt="Native Mac controls for display streaming, rotation and inversion">
<img src="assets/browser-toggle-demo.gif" width="32%" alt="Tap a browser checklist to update Markdown">
<img src="assets/dash-eink.png" width="33%" alt="The same checklist rendered in grayscale">
</p>

The first image is the SwiftUI panel with simulated connection values. The other two show a sample Markdown checklist in the browser and as a 1236 × 1648 e-ink image. No physical device was connected for these captures.

## What it includes

- **Kindle Screen menu-bar app** — controls for connection status, start/stop, rotation, inversion, moving windows, and resyncing Kindle scripts. The built bundle is `app/KindleDisplay.app` and appears in macOS as Kindle Screen.
- **Blender quick action** — the menu-bar app can move Blender to the Kindle display; the native Kindle app bar pins Blender when it is installed.
- **kindle-display** — creates a virtual display, captures changed frames as grayscale PNG, and serves the viewer over the local network. Kindle browser taps can control pointer, scroll, and rotation.
- **kindle-trackpad** — optional touch gestures for pointer movement, clicks, scrolling, zoom, and desktop gestures. It requires a Kindle with SSH access and the companion input script.
- **kindle-term** — read-only terminal view on Kindle using `ttyd` and `tmux`.
- **kindle-dash** — Markdown checklist shown in the Kindle browser and as a 1236 × 1648 grayscale PNG.
- **kindle-wallpaper** — prepares user-supplied photos or GIF frames as e-ink wallpapers; it does not ship sample wallpapers.

## Use cases

1. **A calm reading or reference screen.** Move a document, notes, or a terminal window onto the Kindle and keep the main Mac display free for active work.
2. **A desk checklist.** Edit Markdown on the Mac or tap checklist rows in the Kindle browser. The checklist can also render to a PNG for other e-ink workflows.
3. **A low-distraction terminal.** Keep build output or a monitoring command visible on e-ink. The browser terminal is read-only; type in the Mac terminal.
4. **A lightweight touch surface.** Use Kindle taps and swipes to control the Mac when the reader is nearby. The optional SSH-based touchpad path requires a jailbroken Kindle.
5. **A personalized sleep screen.** Convert your own photo or animation into dithered grayscale frames and use KOReader or the included optional scriptlet.

## Motion and refresh

The Mac checks the captured display on a configurable interval and sends a frame only when its image hash changes. The recorded M2 Max measurement showed 173–178 ms for the first capture and about 90 ms for later captures; its log is not included in this repository. End-to-end decode and e-ink refresh latency were not measured; practical Kindle updates top out around 1–2 frames per second. This works best for reading, dashboards, and slow-changing reference content. GIFs are converted into still frames for sleep-screen rotation, not played as live animation.

## Build the Mac app

**Requirements:** Apple Silicon Mac, macOS 14 or newer, Xcode Command Line Tools (Swift compiler, clang, and Apple frameworks).

From this folder:

```sh
./app/build.sh
open app/KindleDisplay.app
```

The build produces a self-contained app bundle in `app/KindleDisplay.app`. It does not install or replace another app. The bundle includes the Python tools, web client, scripts, assets, and compiled virtual-display helper.

On first use, allow **Screen Recording** for frame capture. Allow **Accessibility** if you want taps to create pointer or scroll events. These permissions are controlled in macOS System Settings.

## Command-line tools

The scripts are also usable without the menu-bar app:

```sh
./bin/kindle-display --landscape
./bin/kindle-term
./bin/kindle-dash --bind 0.0.0.0 --port 8091 --file dash/checklist.md
python3 bin/kindle-dash --file dash/checklist.md --render /tmp/checklist.png
# Replace the sample address with the Kindle's current LAN address.
./bin/kindle-trackpad --ip 192.0.2.10
bash bin/deploy_kindle.sh
# Example source path: replace it with an image you have.
./bin/kindle-wallpaper /path/to/your-photo.jpg
# Offline wallpaper conversion check.
python3 tests/test_wallpaper.py
```

Open the URL printed by `kindle-display`, `kindle-term`, or `kindle-dash` in the Kindle browser. For local-only dashboard preview, pass `--bind 127.0.0.1`.

## Dependencies and compatibility

| Feature | Requirements |
| --- | --- |
| Native app and virtual display | Apple Silicon, macOS 14+, Swift, clang, ScreenCaptureKit and CoreGraphics |
| Dashboard and wallpaper conversion | Python 3 and Pillow |
| Kindle terminal | `ttyd` and `tmux` |
| Touch input / native Kindle client | Kindle Paperwhite 5 was used for development; device-side features need existing SSH access, LuaJIT/FBInk as applicable, and a trusted Wi-Fi network |

A jailbreak is not included or required for the Kindle browser display, terminal, checklist, or wallpaper conversion. Firmware/model combinations other than the tested Paperwhite 5 setup are unverified. The browser-based display depends on the Kindle browser remaining awake; the reader's own controls and browser chrome reduce usable screen area.

## Network and data handling

The services use plain HTTP on your local network so the Kindle browser can reach the Mac. Each service is scoped beneath a randomly generated 32-character token saved in `~/.kindle-screen/token` with owner-only file permissions. Older short tokens are replaced when the updated service starts; re-sync device scripts after upgrading.

Use this on a trusted private Wi-Fi network only. Do not expose the ports to the public internet. The trackpad receiver uses unauthenticated UDP on port 8092, so keep it on a trusted LAN. Kindle SSH deployment relies on the system SSH known-host checks; verify the Kindle host key and configure your own `kindle` SSH alias before using it. No device address, login, key, password, or token is included here.

Checklist taps modify the selected Markdown file. Other features capture the chosen Mac display and send local input events when enabled. No cloud account or remote service is used.

## Layout

```text
app/             SwiftUI/AppKit menu-bar app and portable bundle builder
bin/             display, terminal, dashboard, wallpaper, trackpad and deployment tools
dash/            Kindle-side scripts and generated keyboard/dock assets
vd/              native virtual-display and capture helper source
web/             browser-based Kindle viewer
screensaver/     optional Kindle sleep-screen scriptlet
tests/           offline and hardware-gated checks
assets/          synthetic checklist feature previews
```

## Verification notes

Offline checks can cover script syntax, dashboard rendering, and wallpaper conversion. The display, pointer/scroll, Kindle browser, SSH deployment, sleep-screen and e-ink refresh paths require macOS permissions or a physical Kindle and are not represented by the synthetic preview. See `tests/` for the individual gates; hardware gates are not run by the packaging build.

## Credits and licensing

The two checklist previews use an included synthetic fixture: the GIF is a local browser capture and the PNG is a Pillow render. No user media or external wallpaper is bundled.

See [CREDITS.md](CREDITS.md) for asset provenance and exclusions.

## Authorship and rights

Original project code by [Edwin Novak](https://github.com/edwin0912-00). Publication grants no additional license to reuse, modify or redistribute this work. Existing licenses, contributor rights and third-party notices remain in effect.
