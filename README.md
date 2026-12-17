# LiveDesk

A macOS 26 app that plays video wallpapers on the desktop and the lock screen.
By default the video plays inside the system wallpaper itself, through a
wallpaper extension (like Apple's Aerials and Wallspace). It imports the videos
downloaded by Wallspace and your own `.mp4` / `.mov` files.

## Layout

| Path | What it is |
| --- | --- |
| `Sources/` | The SwiftUI app: main window, floating inspector, menu bar panel, Settings, desktop engine (one player per wallpaper, per-screen), watchdog for the wallpaper extension, Shortcuts actions |
| `Extension/` | `LiveDeskWallpaper.appex`, the wallpaper extension WallpaperAgent loads (see below) |
| `Shared/` | Code used by both the app and the extension: adjustments, layer framing and filters, the state file the app writes for the extension |
| `project.yml` | XcodeGen project definition |
| `pipeline/install_aerials.py` | Video pipeline: imports videos, makes 720p preview proxies, converts lock-screen versions, maintains the system Aerials catalog |
| `pipeline/tag_temporal.swift` | Re-muxer that writes the HEVC temporal-layer tables macOS needs to slow an Aerial down smoothly on unlock |
| `Icon/` | App icon, drawn in code (`IconArt.swift`) and packed as `AppIcon.icns` |
| `legacy/LiveDesk1/` | The first, menu-bar-only version (kept for reference) |

## Build

Requirements: Xcode 26+, Homebrew `xcodegen`, `ffmpeg` (with libx265) and `python3`.

```sh
./build.sh            # generates LiveDesk.xcodeproj from project.yml and builds build/LiveDesk.app
./build.sh --install  # also replaces ~/Applications/LiveDesk.app and relaunches it
```

The build goes through `xcodebuild` because the Shortcuts/Siri actions
(`Sources/Intents.swift`) need the App Intents metadata only Xcode generates.
`LiveDesk.xcodeproj` is generated, not committed.

Test hooks (environment variables at launch): `LIVEDESK_SELECT=<wallpaper id>`
opens the details panel on a wallpaper, `LIVEDESK_SETTINGS=1` opens Settings.

The pipeline script and the `tag_temporal` tool are copied into the app bundle,
so the installed app does not depend on this folder. `build.sh` also compiles
the wallpaper extension with `swiftc`, embeds it in `Contents/Extensions` and
signs everything with the local Apple Development certificate when there is
one (ad hoc otherwise).

## Data

Library data lives in `~/Pictures/Wallspace-Aerials` (override with the
`LIVEDESK_DATA` environment variable):

- `source/` hard links to Wallspace's downloads plus copies of videos you add
- `videos/` lock-screen versions (240 fps HEVC with 5 temporal layers), hard-linked into
  `~/Library/Application Support/com.apple.wallpaper/aerials/videos`
- `proxies/` 720p previews used inside the app
- `desktop30/` full-resolution 30 fps copies, made when "Limit the desktop to 30 fps" is on
- `images/` pictures added as still wallpapers, listed in `images.json` (managed by the app, not the pipeline)
- `stills/` stills exported for the lock screen when the window engine is in use
- `thumbnails/`, `library.json`, `variants.json`, `meta.json`, `ignored.json`

The lock-screen versions show up in System Settings › Wallpaper under
"Wallspace Aerial". To remove that category: `python3 pipeline/install_aerials.py --remove`.

## System wallpaper engine (default)

macOS draws wallpapers in `WallpaperAgent`. Each wallpaper provider is an
ExtensionKit extension on the `com.apple.wallpaper` extension point. The agent
connects to it over NSXPC and asks for a remote `CAContext`, which it hosts in
the desktop window: the video is composited as part of the wallpaper, so Space
swipes, Mission Control and the lock screen move it with the desktop, with no
window of ours on top.

There is no public SDK for this, so the extension relies on private system
interfaces:

- The XPC protocols (`WallpaperExtensionXPCProtocol`,
  `WallpaperExtensionProxyXPCProtocol`) and value classes come from
  `/System/Library/PrivateFrameworks/WallpaperExtensionKit.framework`, loaded
  with `dlopen` and the Objective-C runtime.
- Requests (`WallpaperCreationRequestXPC`, `WallpaperUpdateRequestXPC`) are
  read by archiving them and resolving the keyed archive: display id, size,
  scale, presentation mode (`default` / `locked` / `idle`) and activity state
  (`active` / `suspended`).
- Replies are real system objects built by decoding a stand-in: the remote
  context id goes in `WallpaperRemoteContextXPC` (key `UInt32`), the snapshot
  IOSurface in `WallpaperSnapshotXPC` (XPC object under `surface`). No private
  memory layout is touched.
- The executable must be linked with `-e _NSExtensionMain`; with a plain Swift
  `main` the process exits as soon as it starts.
- Stills (pictures, or a video frozen on the frame chosen in "Movimento")
  are decoded once and set as layer contents: no player, no decoding.
- WindowServer renders the remote layers and cannot run Core Image filters
  there (the layer turns black), so the extension uses Core Animation's
  built-in `CAFilter`s (colour matrix, Gaussian blur) on a container layer.
- The extension point requires a private entitlement Apple's extensions have;
  third-party extensions without it still load (Wallspace works the same way).

Selecting it writes the provider `local.livedesk2.wallpaper` into
`~/Library/Application Support/com.apple.wallpaper/Store/Index.plist` and
restarts WallpaperAgent once. After that the app only writes
`~/Pictures/Wallspace-Aerials/system-wallpaper.json` (desktop, per-screen and
lock screen choices, pause state, screens whose desktop is covered) and posts
the distributed notification `local.livedesk2.wallpaper.changed`. The
extension is sandboxed with read-only access to `~/Pictures`. Covered
desktops are detected by transparent desktop-level windows in the app. The
lock screen covers those windows too, so while the session is locked
(`CGSSessionScreenIsLocked`, or the `com.apple.screenIsLocked` notification) the
app publishes `locked: true` with no covered screens, and the extension keeps
playing the lock screen choice on every display.

The extension logs to
`~/Library/Containers/local.livedesk2.wallpaper/Data/Library/Logs/LiveDeskWallpaper.log`
and to the unified log, which can be read without access to its container
(the app's watchdog logs there too):
`/usr/bin/log show --last 1h --predicate 'subsystem BEGINSWITH "local.livedesk2"'`.
If a macOS update changes the private interfaces, turn off Settings ›
Riproduzione › "Riproduci dentro lo sfondo di sistema" and LiveDesk goes back
to its own desktop windows and converted Aerials. If WallpaperAgent fails to launch
the extension, check that `pluginkit -m -v -i local.livedesk2.wallpaper` lists
only `~/Applications/LiveDesk.app` (a stale copy of the extension elsewhere can
stand in for it).

### macOS 27: file locks and a dead extension

On macOS 27, Metal records binary archive use in an LMDB database
(`<cache folder>/<bundle id>/com.apple.metal/archiveUsage.db`) and keeps a
POSIX lock on its `lock.mdb` for as long as the process lives; the snapshot
renderer and the video pipeline open it. About five minutes after
WallpaperAgent last used the extension (for example while the Mac sleeps) it
disconnects, RunningBoard suspends the extension, finds the lock and kills it
(`0xdead10cc`, "suspended while holding a shared file lock"). WallpaperAgent
then never launches it again: every request fails with
`NSCocoaErrorDomain 4099` and the desktop shows no LiveDesk wallpaper until
the agent restarts. Two things handle this:

- At launch, before anything uses Metal, the extension puts a read-only file
  where the database would go. Metal cannot open it (`mdb_env_open: Not a
  directory`), skips it and holds no lock; its shader cache keeps working.
- The app watches the extension process (`Sources/ExtensionWatchdog.swift`).
  While LiveDesk is the system wallpaper and the screens are awake, when the
  extension is gone it restarts WallpaperAgent. Restarts back off (30 s,
  2 min, 8 min) and stop after three that did not bring the extension back,
  until the screens wake again.

## How the lock screen works (window engine)

macOS Aerials play on the lock screen and ramp down to a still frame after
login. The ramp-down reads per-frame temporal levels (`tscl`/`tsas` sample
groups); a plain HEVC file fails there and leaves the desktop blank. The
pipeline duplicates frames up to 240 fps, encodes with x265 using five temporal
layers (dyadic GOP of 16) and re-muxes through AVAssetWriter with temporal
level attachments so those tables are written. LiveDesk then covers the
desktop with its own player, so after login you see the video keep playing.
With the system engine none of this is needed: the extension plays the lock
screen itself, filters and framing included.
