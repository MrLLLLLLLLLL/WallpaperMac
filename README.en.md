<img src="Assets/WallpaperMacLogo.svg" width="88" alt="WallpaperMac">

# WallpaperMac

[简体中文](README.md) · **English**

WallpaperMac is a native macOS wallpaper player and library manager. Use an image, video, web page, or Wallpaper Engine scene on each display, or give each display its own playback queue. You can also browse Steam Workshop and download compatible wallpapers directly from the app.

**0.3.9** · 2026-12-20 · macOS 13+ · Apple Silicon (arm64) · [GPL-3.0-or-later](LICENSE)

[Download DMG](https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.3.9/WallpaperMac-v0.3.9-macOS.dmg) · [Release and checksums](https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/tag/v0.3.9) · [Changelog](CHANGELOG.md)

## What's new in 0.3.9

- **Organize wallpapers:** Find items that don't belong to a group under **Ungrouped** (未分组) in the sidebar. You can move several at once.
- **Web interaction:** Enable clicks separately in each web wallpaper's details. Existing pages retain your previous preference. Newly imported pages ignore clicks by default.
- **Scene interaction:** Leaving a display clears its X-ray effect and ends any drag. Pointer tracking works without Accessibility permission, and the app no longer prompts for it automatically.
- **Lock screen:** Static sync now prefers high-resolution video frames. On macOS 26 or later, you can opt into [dynamic lock screen sync](#lock-screen-sync). Read how it affects the desktop and screen saver before enabling it.

## Contents

- [Features](#features)
- [Installation and upgrades](#installation-and-upgrades)
- [Getting started](#getting-started)
- [Library and file layout](#library-and-file-layout)
- [Playback, queues, and multiple displays](#playback-queues-and-multiple-displays)
- [Hidden wallpapers and shortcuts](#hidden-wallpapers-and-shortcuts)
- [Lock screen sync](#lock-screen-sync)
- [Settings and automatic updates](#settings-and-automatic-updates)
- [Interface and themes](#interface-and-themes)
- [Development and testing](#development-and-testing)
- [Publishing a release](#publishing-a-release)
- [Project structure](#project-structure)
- [Contributing and security](#contributing-and-security)

## Features

| Area | What you can do |
| --- | --- |
| Imports | Add images, videos, Scene projects, individual `.html` files, entire HTML project folders, or HTTP/HTTPS URLs. Choose the entry page for a folder; the app looks for `index.html` first. |
| Playback | Images use static layers, videos use `AVPlayer`, and web pages use `WKWebView`. Bundled ffmpeg streams formats that need compatibility decoding, such as AV1 and VP9. Videos and pages start muted. Managed HEVC MP4 copies can be retagged from `hev1` to `hvc1` without re-encoding or changing the original. |
| Library | Search, filter by type or status, and match any selected tag. Sort, page through a grid or list, mark favorites, group or edit in bulk, and check missing resources. The app fills in thumbnails and metadata, keeps imported tags, and fetches missing Workshop tags in the background. |
| Storage | Copy assets into a folder with a unique ID per wallpaper, or keep a reference to the original file. |
| Queues | Create named queues with sequential or random playback, looping or single-pass playback, timed or video-driven transitions, and per-item durations. Select a member to inspect it, then return to queue settings. The default queue is protected. |
| Displays | Use a fixed wallpaper or a queue per display. Each display remembers its default and hidden queues and playback position across reconnects. |
| Hidden wallpapers | Hide items from the library and skip them in mixed queues. A password controls visibility in the app, not file encryption. You can change or reset it. |
| Interface | Choose from six time-of-day themes. Use a three-pane library, display overview and details, a queue workspace, settings, and a persistent menu bar item. |
| System integration | Customize the hide shortcut, launch at login, pause on battery, full screen, sleep, or lock, check daily for updates, and opt into automatic installation or lock screen sync. |
| Wallpaper Engine Workshop | Browse all accessible entries without signing in, including presets, applications, and unknown types. Filter by type or tag. Sign in through SteamCMD to download standalone videos, web projects, and scenes. |

### Steam Workshop and project settings

Browsing is anonymous. Downloads require a Steam account that owns Wallpaper Engine. WallpaperMac does not exclude items by type or creator tags such as `Preset`, `Customizable`, or `Interactive`. Dependent presets, Windows applications, and unknown formats are listed for browsing only. The importer checks each downloaded project's manifest and entry file before adding it.

Select a web or Scene wallpaper in the library. The inspector reads `general.properties` from `project.json`. Choose **Apply settings** (应用配置) to save changes for that wallpaper. A running web page reloads. Ordinary scene properties update in place, while file changes reload the scene.

### Scene rendering and pointer interaction

The native Rust and Metal renderer supports layers, materials, particles, text, and a subset of scripts and shaders. Some projects require shared Wallpaper Engine assets. Missing assets or unsupported effects can change how a scene looks.

Static scenes stop drawing after the first frame. Pointer-driven X-ray scenes retain the last frame and release temporary buffers once the pointer and parallax settle. Moving the pointer or changing a property redraws the scene. Animations, particles, and continuously running scripts keep playing. Displays showing the same scene can share large static textures but handle the pointer independently.

With a scene applied, open **Settings → Interaction → Scene wallpapers** (设置 → 交互 → 场景壁纸) to test tracking. The origin is the lower-left corner of the main display. Other displays may have negative coordinates. Crossing a display boundary clears the old display's effect and ends the drag; the new display receives movement only.

**Accessibility is optional.** Pointer tracking and X-ray work without it. To detect left clicks and drags on an empty desktop, choose **Request access** (申请授权…) in the scene settings or inspector. Revoking access in System Settings returns the app to basic tracking.

On macOS 14.2 or later, audio-reactive scenes may request permission to capture system audio on first use. This is separate from Accessibility. The app collects spectrum data only while a scene that uses it is visible and playing.

## Installation and upgrades

### Install from the DMG

1. Download `WallpaperMac-v0.3.9-macOS.dmg` from the release page above. This build runs on Apple Silicon only. Intel Macs are not supported.
2. Open the DMG and drag `WallpaperMac.app` to `Applications`.
3. Launch the app from Applications, confirm the library location, and import a wallpaper.

This build is **ad-hoc signed**, not Developer ID signed or notarized by Apple. macOS may block the first launch. Download only from the project's release page and verify the file before deciding whether to open it.

To verify the DMG, run this command in the download folder and compare the result with the DMG entry in `WallpaperMac-v0.3.9-SHA256SUMS.txt` on the release page:

```bash
shasum -a 256 WallpaperMac-v0.3.9-macOS.dmg
```

### Upgrade from an older version

- **0.2.8–0.2.13:** The installer rejects its own temporary swap name, so in-app updates cannot complete. Manually replace the app once using a recent DMG (0.2.15 or later). Automatic updates will then work again.
- **0.2.14:** Upgrade to at least 0.2.15 as soon as possible to avoid queue and display assignment persistence issues.
- **Other recent versions:** Use the in-app updater or replace the app using the DMG.

## Getting started

### 1. Choose a library

The default location is:

```text
~/Library/Application Support/WallpaperMac/Library
```

Choose a permanent, writable local folder. Avoid `/tmp`, the source checkout, and folders the system may purge. Under **Settings → General → Library** (设置 → 通用 → 壁纸库), switch to an existing library or migrate the current one.

### 2. Import wallpapers

Drag files or folders into the main window, or choose **Add wallpaper** (添加壁纸). For a remote page, choose **Import URL** (导入网址). Only HTTP and HTTPS are accepted. WallpaperMac saves a reference, not a local copy of the site.

| Import mode | What gets stored | When you remove the item |
| --- | --- | --- |
| **Copy to library** (`managedCopy`) | A copy in `Assets/{UUID}/`. You can move or delete the original after import. | Deletes the managed copy and index entry, leaving the original alone. |
| **Reference original** (`externalReference`) | Only the original path. Continue managing the file in Finder or another app. | Removes only the index entry. |

For a web project, select its HTML entry page. Importing a single HTML file does not copy the parent directory. Use relative paths for offline assets. See the [sample web wallpaper](Templates/SimpleWebWallpaper).

### 3. Apply to a display

Select a wallpaper in the library. The inspector shows a 16:9 preview, resource details, and maintenance actions. Choose a display and apply the wallpaper. Each display can use a different wallpaper or queue.

### 4. Set web interaction

Select a web wallpaper and toggle **Wallpaper details → Web interaction** (壁纸详情 → 网页交互). When enabled, the page sits above desktop icons and receives clicks. Turn it off to use the icons again. The change takes effect on all displays showing that wallpaper without reloading the page or affecting other wallpapers. New web wallpapers default to off. When an older library first loads, existing pages inherit the previous global setting.

## Library and file layout

**Ungrouped** (未分组) includes wallpapers with no group and those whose original group no longer exists. The usual visibility, filter, and pagination rules apply. Choose **Move to group → Ungrouped** (移到分组 → 未分组) from the context menu or use the bulk group menu. A pre-existing custom group with the same name appears as 未分组（自定义） without changing its stored name or ID.

A typical library looks like this:

```text
Library/
├── wallpapers.json                  # Main index: type, source, visibility, metadata, thumbnails
├── wallpapers.json.bak              # Backup index for recovery
├── wallpapers.json.recover          # Optional reconciliation marker after recovery
├── playback-queues.json             # Named queues and playback policies
├── display-playback-bindings.json   # Per-display queue slots, progress, and playback state
├── display-assignments.json         # Fixed assignments and legacy compatibility data
├── display-profiles.json            # Persistent display identities and profiles
├── wallpaper-groups.json            # Optional custom groups
├── display-queues.migrated          # Legacy queue migration marker
├── hidden-wallpapers-lock.json      # Password digest, not the password
├── LockScreen/                      # Optional custom images: {UUID}.png
├── Assets/                          # managedCopy resources
│   └── {UUID}/                      # One folder per wallpaper
│       └── {original file or project folder}
└── Thumbnails/                      # Generated previews
```

### Index and recovery

Successful saves update the backup of `wallpapers.json`. If the index is missing but assets remain, the app attempts recovery. Orphan cleanup stays disabled while the recovery marker exists. Migration does not invent a missing main index for a backup-only library.

On load, older flat layouts migrate to `Assets/{UUID}/{original filename}`. The app updates internal paths in the main index and `.bak` together, leaving external references and remote URLs untouched. Managed thumbnails move with the library. Legacy `VideoProxies/` are cleaned up according to the compatibility rules.

External references can become unavailable when files move, drives disconnect, or permissions change. Reconnect the drive, restore the old path, or locate the file again in the app. Choose **Copy to library** when importing if you want a self-contained library.

## Playback, queues, and multiple displays

### Queue rules

- Add, remove, or drag items to reorder them. Set a duration per item.
- Choose sequential or random playback. Random playback does not support stopping after one pass.
- In **Advance after video ends** mode, only videos advance on completion. Images, web pages, and scenes use a timer. Fixed intervals work for every type.
- Manual pause preserves whether a queue is enabled. Battery, full-screen, sleep, and lock suspensions do not overwrite your saved playback intent.
- A frame heartbeat and a hard timeout prevent a stalled video from blocking the queue indefinitely.
- Deleting an active queue switches to the default queue and clears the previous presentation. If a hidden-mode slot does not match, the app leaves it blank instead of playing the wrong queue.

### Multiple displays

`DisplayIdentity` prefers the ColorSync UUID and uses serial number, model, and geometry to match a profile after a restart, port change, or display ID change. On connection or disconnection, the app updates only the displays that need resizing, restoration, or removal.

## Hidden wallpapers and shortcuts

Hidden wallpapers are excluded from the library, queues, and playback candidates by default. Set a password on first use. You need it to reveal hidden items, but not to hide them again. Use the menu bar or the global shortcut to hide them immediately.

The default shortcut is **⌃⌥H**. Record another combination or restore the default in **Settings → Interaction → Shortcuts** (设置 → 交互 → 快捷键).

- Include at least one of `⌃`, `⌥`, or `⌘`.
- The app checks system shortcuts and rejects reserved combinations. A failed registration keeps the previous shortcut and preference.
- The menu bar reflects the current shortcut. Settings explains why a saved shortcut cannot be registered.
- Recording uses local events and does not require Accessibility access.

Standard macOS global shortcuts are not exclusive. WallpaperMac cannot detect every third-party conflict. Choose another combination if two apps respond.

**Hiding is not encryption.** Anyone with file access can read the assets, thumbnails, and index. Use the key button in the sidebar to change a known password. If you forget it, reset it in the unlock dialog without the old password. A reset preserves the wallpapers and their hidden flags, then continues the pending action. If that action was to reveal hidden items, they become visible.

## Lock screen sync

Both sync and dynamic mode are off by default under **Settings → Interaction → Lock screen wallpaper** (设置 → 交互 → 锁屏壁纸). In the inspector, choose **Replace lock screen image** (替换锁屏图片…) to override the automatic preview. The image lives at `LockScreen/{UUID}.png` and moves with the library. Choose **Restore automatic preview** (恢复自动预览) to remove the override.

### Static sync

WallpaperMac uses `NSWorkspace.setDesktopImageURL` to set each display's desktop picture. macOS decides whether to use it on the lock screen. The app uses the original image, a video frame sized for the display (or a thumbnail if extraction fails), a scene preview, or a snapshot of a loaded web page.

When you turn off sync, remove a wallpaper, or quit normally, the app tries to restore the previous desktop picture and scaling options. It preserves a replacement you selected manually in System Settings.

### Dynamic lock screen with Apple Aerials

This optional mode requires macOS 26 or later. Its approach is based on [LiveWallpaper](https://github.com/NOOB-3301/LiveWallpaper/tree/566acde/Sources/PaperFlowService). It relies on the system Aerials extension, so macOS updates can affect playback.

1. In System Settings → Wallpaper, download and select an Apple Aerial wallpaper. Enable **Show as Screen Saver**.
2. In WallpaperMac, select **Dynamic lock screen** (动态锁屏（Apple 航拍）), review the warning, confirm, and enable **Sync current wallpaper to lock screen** (同步当前壁纸到锁屏). If you used static sync, turn it off before choosing an Aerial.
3. All displays share the main display's wallpaper, or the first display with an applied wallpaper if the main display has none. Videos play without audio. Scenes become 10-second loops recorded offscreen. Images, web snapshots, and custom overrides remain still. The most recent selection wins, with at least 30 seconds between regular replacements.

> **Scope:** Dynamic mode backs up and temporarily replaces **all Apple Aerial videos downloaded by the current user**. It refreshes the system wallpaper processes, affecting the desktop and screen saver too. While the screen is locked, the refresh waits until unlock.

WallpaperMac attempts to restore the originals when you disable sync, quit normally, or next launch the app. If another program replaced a file, the app keeps the newer file, reports the conflict, and retains the original as a `.saved` file. Do not delete `~/Library/Application Support/WallpaperMac/LockScreen/AerialBackups/` until recovery is complete.

Neither mode modifies FileVault or the preboot login screen. Web snapshots may include private content. Enable sync only for pages you trust.

## Settings and automatic updates

Open **Settings → Startup and updates → Software update** (设置 → 启动与更新 → 软件更新).

- **Check daily** is on by default. The app checks GitHub Releases at startup, while running, or after waking, subject to a 24-hour interval. It notifies you when an update is available.
- **Automatically check and install** is off by default. Enabling it also enables daily checks. The app downloads the update, verifies its SHA-256 checksum and Ed25519 signature, installs it, and restarts.

Turning off daily checks stops automatic installs. Successful checks and automatic attempts both count toward the interval. After a non-transient failure, the app will not automatically retry the same version. You can still check, install, or retry manually. A manual check never installs without your confirmation.

The app bundle is ad-hoc signed. Separately, the updater uses a signed ZIP, a SHA-256 manifest, an installation lock, an atomic swap, a startup health check, and rollback on failure.

## Interface and themes

The main window has library, display, and queue workspaces. Choose from six themes: Darkroom (深夜暗房), Midnight (午夜), Morning Light (晨光), Blue Hour (蓝调时刻), Noon (正午), and Embers (余烬). The selection is saved locally and applies to the main window, inspector, queues, settings, and onboarding. Wallpaper windows retain the system appearance.

Grid cards are 190 pt wide, previews use a 16:9 ratio, and page size follows the available space. The minimum main window size is 960 × 640 pt.

Closing the main window leaves the app running. Use the menu bar to reopen it, pause or resume live wallpapers, mute playback, hide private items again, open the library or settings, or quit.

## Development and testing

### Requirements

- macOS 13 or later.
- Compatible Xcode or Command Line Tools and Swift Package Manager. `Package.swift` declares Swift tools version 5.9.
- Stable Rust and Cargo. The initial renderer build fetches dependencies pinned in `Vendor/SceneRenderer/Cargo.lock`. Set `OFFLINE=1` once the cache is populated.
- Release packaging uses `/opt/homebrew/bin/ffmpeg` by default. Override it with `WALLPAPERMAC_FFMPEG_SOURCE`.

### Common commands

```bash
# Prepare the native static library and Swift bindings before using SwiftPM
./scripts/build-scene-renderer.sh
swift build
swift run WallpaperMac

# Validate the template, prepare the renderer, build Swift targets, and run core tests
./scripts/test.sh quick

# Create a launchable app bundle
./scripts/package-release.sh
open dist/WallpaperMac.app
```

Rerun the renderer build script after changing Rust sources or the UniFFI interface. Core tests run in the `WallpaperMacCoreTests` executable. Add cases under `Sources/WallpaperMacCoreTests/` and register them in the test array in `main.swift`.

### Test coverage

- **GitHub Actions:** Template validation, renderer build and binding comparison, Rust tests, `swift build`, core tests, and whitespace checks.
- **Local release suite:** Core tests, Debug and Release builds, matching app/ZIP/DMG contents, signature and checksum verification, playback, fitting, hidden items, video, queues, web interaction, updates, memory regressions, and launch smoke tests.
- **Desktop tests:** Require a graphical session, displays, ffmpeg, Screen Recording, and Accessibility access. CI does not cover them. The suite starts and stops apps, switches full-screen mode, hides windows, and simulates clicks. Use a separate test session and a temporary library. Save your work and quit WallpaperMac and TextEdit first.

## Publishing a release

Publish only with explicit maintainer approval. Keep `VERSION`, `ApplicationVersionInfo.developmentFallbackVersion`, the version and download links in both READMEs, and `CHANGELOG.md` in sync.

```bash
# Run the full release suite. In a worktree, point both paths to the main checkout.
export WALLPAPERMAC_UPDATE_SIGNING_KEY="$PWD/secrets/WallpaperMac.update.key"
export WALLPAPERMAC_UPDATE_SIGNING_PUBLIC_KEY="$PWD/secrets/WallpaperMac.update.key.pub"
./scripts/test-release.sh

# Build the matching ZIP, DMG, detached signature, and SHA256SUMS
./scripts/build-release.sh

# After pushing the release commit to main, publish and verify from a clean checkout
./scripts/publish-release.sh --yes
```

Never commit the private signing key. The `secrets/` directory is ignored by Git. The generated `dist/` and `.build/` directories do not belong in the repository either.

## Project structure

```text
Sources/
├── WallpaperMac/             # SwiftUI/AppKit app, playback, settings, and system integration
├── WallpaperMacCore/         # Models, JSON storage, queues, layout, updates, and policies
├── SceneRendererBridge/      # Generated Swift and C interfaces from UniFFI
└── WallpaperMacCoreTests/    # Executable regression suite
Vendor/SceneRenderer/         # Rust and Metal scene renderer
scripts/                      # Build, signing, release, and desktop runtime tests
Templates/SimpleWebWallpaper/ # Offline web wallpaper example
Assets/                       # App icon and branding
```

## Contributing and security

- [Contributing guide](CONTRIBUTING.md): Project boundaries, testing, pull requests, and releases.
- [Security policy](SECURITY.md): Private reporting and the limits of asset, visibility, update, and lock screen protections.
- [Changelog](CHANGELOG.md): User-facing changes by version.

Use only trusted local and online web wallpapers. Remote pages run scripts and access the network. URLs are stored as plain text in the index. Do not use URLs containing sensitive tokens.

Licensed under [GPL-3.0-or-later](LICENSE).
