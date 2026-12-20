<img src="Assets/WallpaperMacLogo.svg" width="88" alt="WallpaperMac">

# WallpaperMac

[简体中文](README.md) · **English**

WallpaperMac is a native macOS live wallpaper engine and library manager for **images, videos, web pages, and Wallpaper Engine scenes**. Browse and download Steam Workshop wallpapers, assign independent wallpapers or rotating playlists to each display, and bring scenes to life with mouse-driven X-ray reveals and parallax.

**Version 0.3.9** · macOS 13 or later · Apple Silicon (M-series) only · [MIT License](LICENSE)

**[Download DMG](https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v0.3.9/WallpaperMac-v0.3.9-macOS.dmg)** · [Release & Checksums](https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/tag/v0.3.9) · [Changelog](CHANGELOG.md)

## Screenshots

**Library & Active Wallpaper Properties**: Organize wallpapers by group, type, or tag, and tweak scene parameters right in the inspector.

![Wallpaper library and active wallpaper properties](Assets/Screenshots/library.jpg)

| Steam Workshop | Playback Queues |
| --- | --- |
| ![Steam Workshop](Assets/Screenshots/workshop.jpg) | ![Playback queue](Assets/Screenshots/queue.jpg) |
| Browse all items without signing in; sign in to download videos, web wallpapers, and scenes. | Configure playback order, intervals, and transitions such as crossfade. |

| Interaction & Lock Screen | Six Themes |
| --- | --- |
| ![Interaction and lock screen settings](Assets/Screenshots/settings.jpg) | ![Appearance themes](Assets/Screenshots/themes.jpg) |
| Optional Accessibility enhancements, static/dynamic lock screen sync, and a global hide shortcut. | Darkroom, Midnight, Morning Light, Blue Hour, Noon, and Embers. |

## Key Features

- **Four wallpaper types**: Local images, videos (built-in ffmpeg fallback for codecs like AV1/VP9), local HTML projects or online URLs, and Wallpaper Engine scenes.
- **Steam Workshop**: Browse and search anonymously with all items shown by default—including Presets. Sign in with a Steam account that owns Wallpaper Engine to download.
- **Multi-display & queues**: Assign a fixed wallpaper or named queue per display, with sequential/random order, fixed-interval or video-completion advance, transitions, and hot-plug recovery.
- **Interactive & power-efficient scenes**: X-ray reveal, parallax, and audio reactivity. Static scenes pause when idle to save power, and moving the pointer across displays clears the previous screen.
- **Library organization**: Custom groups plus a smart "Ungrouped" filter, favorites, multi-tag filtering, bulk actions, missing-asset checks, and password-protected hidden wallpapers.
- **System integration**: Per-wallpaper web click interaction, static or Apple Aerial dynamic lock screen sync, six themes, launch at login, pause on battery/full screen/lock, and in-app updates.

## Installation & Upgrades

### Install from DMG

1. Download `WallpaperMac-v0.3.9-macOS.dmg` using the link above.
2. Open the DMG and drag `WallpaperMac.app` into `Applications`.
3. Launch it from Applications and follow the onboarding prompt to choose a library folder.

> **First launch**: The app is ad-hoc signed and is not notarized with an Apple Developer ID. Download only from this project's release page. If macOS says the developer cannot be verified, confirm the download source and choose "Open Anyway" in **System Settings → Privacy & Security**.

To verify your download, run this in the download folder and compare the output with the DMG entry in `WallpaperMac-v0.3.9-SHA256SUMS.txt` on the [release page](https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/tag/v0.3.9):

```bash
shasum -a 256 WallpaperMac-v0.3.9-macOS.dmg
```

### Upgrading from an older version

- **0.2.8–0.2.13**: The legacy installer cannot update itself in place. Install the latest DMG manually once; in-app updates will work from then on.
- **0.2.14**: Contains a queue persistence bug; please upgrade as soon as possible.
- **Other versions**: Use **Settings → Launch & Updates**, or install the DMG over the existing app (your library and settings are preserved).

## User Guide

### 1. Choose a library location

On first launch, WallpaperMac asks where to store your library. The default location is:

```text
~/Library/Application Support/WallpaperMac/Library
```

Pick a persistent, writable local folder (avoid `/tmp` or source checkouts). You can switch libraries or migrate the current one later in **Settings → General → Library**.

### 2. Add local wallpapers or web pages

Click **"Add Wallpaper"** in the top-right corner of the main window, or drag files and folders directly into it:

- **Import Files or Folder**: Supports images, videos, Scene project folders, single `.html` files, or full web project folders (`index.html` is preferred, or pick an entry manually).
- **Import URL**: Add an online `http://` or `https://` page. Only the URL is stored; site files are not copied.

You can choose between two storage modes (default: **Copy to App Library**):

| Storage mode | How it works | When you delete the item in the app |
| --- | --- | --- |
| **Copy to App Library** | Copies assets into the library's `Assets/` folder; original files can be moved or deleted. | Deletes the managed copy as well. |
| **Reference Original File** | Stores only the original path—ideal if you manage files in Finder. | Removes only the library record; keeps the original file. |

> Importing a single HTML file does not copy its parent folder. If a page depends on sibling CSS, JS, or images, import the whole folder, or test with the bundled [sample web wallpaper](Templates/SimpleWebWallpaper).

### 3. Download from Steam Workshop

1. Open **"Workshop"** in the left sidebar to browse trending items, search by name, or paste a Workshop link or ID.
2. By default, **no item types are filtered out**: scenes, web wallpapers, videos, Presets, applications, and unknown types all appear. Use the left filters to narrow by type, age rating, resolution, or tags.
3. Click **"Sign in to Steam"** with an account that **owns Wallpaper Engine** (anonymous mode is browse-only).
4. Select an item to download:
   - Standalone **videos, web wallpapers, and scenes** show a download button and import automatically when finished.
   - Dependent **Presets**, **Windows applications**, and unknown types are view-only so you don't download unplayable packages.
5. The download queue supports retries and resumable downloads. Adjust retry limits in **Settings → Steam Workshop**.

### 4. Apply to displays

1. Select a wallpaper in your library.
2. In the inspector's **"Displays"** section, click **"Apply"** next to a screen—or click **"Queue"** to assign a playlist instead.
3. Each display can run a different wallpaper or queue. Assignments are remembered when a monitor is unplugged and restored when it reconnects.
4. If the aspect ratio looks off, use **"Fit Mode"** at the bottom of the inspector to choose **Fill, Fit, Stretch, or Tile** for that wallpaper.

### 5. Adjust wallpaper properties & web interaction

- **Wallpaper properties**: Selecting a web or Scene wallpaper shows **"Current Wallpaper Properties"** (from `project.json`) in the inspector. Edit toggles, sliders, colors, or text, then click **"Apply Properties"**. Scene parameters update live (file-based properties reload the scene); web pages reload with the saved configuration.
- **Web interaction**: Toggle **"Web Interaction"** in a web wallpaper's details. When enabled, the page receives mouse clicks above desktop icons; when disabled, clicks pass through to the desktop. This is **saved per wallpaper and applies instantly**; newly imported web wallpapers default to off.

### 6. Create rotating playlists

1. Open **"Queues"** in the left sidebar and click **"+"** next to the queue list.
2. Click **"Add Wallpaper"** to pick members, reorder them, or set a custom duration per item.
3. Switch to **"Queue Settings"** on the right to configure:
   - **Playback mode**: Sequential or random;
   - **Advance rule**: Fixed interval, or when a video finishes (images and web pages still use the interval);
   - **Transition**: Cut, crossfade, slide left/right, or zoom.
4. Apply the queue to a display from the Library or Displays workspace.

### 7. Organize: groups, filters & hidden wallpapers

- **Groups & Ungrouped**: Click **"+"** next to "Groups" in the sidebar. Wallpapers with no group (or whose group was deleted) automatically appear under **"Ungrouped"**. Use the right-click menu to move single or multiple items in and out of groups.
- **Search & filters**: Search by name, filter by type, favorites, or recent use, and combine tags (matches any selected tag). Toggle grid/list view, sorting, and bulk selection in the toolbar.
- **Hidden wallpapers**: Right-click an item to hide it behind a password. Hidden items stay out of the grid and are skipped by queues. Press **`Control + Option + H` (⌃⌥H)** anywhere to re-hide immediately. Click "Show Hidden Wallpapers" at the bottom of the sidebar and enter your password to view them.
  > Hiding controls in-app visibility only; it **does not encrypt files**. If you forget the password, you can reset it from the unlock dialog without losing wallpapers.

### 8. Scene interaction (X-ray, parallax & audio)

- **No mandatory permission**: Pointer tracking, X-ray reveal, and parallax work **without Accessibility permission**, and the app never nags you with permission prompts.
- **Optional Accessibility enhancement**: To distinguish clicks and drags on empty desktop space from desktop icons, tap **"Request Access…"** in **Settings → Interaction → Scene Wallpapers** or in a scene's details.
- **Multi-display & idle sleep**: Moving the pointer past a screen edge immediately clears the old screen's reveal and drag state. When the pointer stops and parallax settles, static scenes pause rendering to save power and wake on the next move.
- **Troubleshooting**: Check **Settings → Interaction → Scene Wallpapers → Mouse Self-Test** to see live global coordinates (origin at the bottom-left of the main display; secondary displays may report negative values). If coordinates move but the wallpaper doesn't react, that scene may not use pointer input, or it may require **holding the left mouse button** to reveal.
- **Audio reactivity**: On macOS 14.2+, supported scenes can react to system audio. Screen & System Audio Recording permission is requested only while a visible, supported scene is playing, and is separate from Accessibility.

### 9. Lock screen sync

Under **Settings → Interaction → Lock Screen Wallpaper** (both modes are off by default):

- **Static sync**: Sets per-display desktop images for macOS to use on the lock screen. Prefers original images, extracts high-resolution video frames, and snapshots web pages. You can also choose a custom image via "Replace Lock Screen Image…" in the inspector. Turning sync off or quitting restores your previous desktop picture unless you changed it manually in System Settings.
- **Dynamic Lock Screen (Apple Aerial, macOS 26+)**: Inspired by [LiveWallpaper](https://github.com/NOOB-3301/LiveWallpaper/tree/566acde/Sources/PaperFlowService), mirrors the main display's live wallpaper on all screens (videos are muted, scenes render as a 10-second silent loop, images stay still). Download and select an Apple Aerial wallpaper in System Settings first.

> **Scope of dynamic mode**: It backs up and temporarily replaces **all downloaded Apple Aerial videos** for the current user and restarts the wallpaper agent, so **your desktop and screen saver will also show the shared wallpaper**. Disabling sync, quitting normally, or relaunching restores the original files. Do not delete `~/Library/Application Support/WallpaperMac/LockScreen/AerialBackups/` before restoration completes. Neither mode modifies FileVault or the pre-boot login screen. Web snapshots may contain private content—enable sync only for trusted pages.

### 10. Menu bar & automatic updates

- **Menu bar app**: Closing the main window keeps WallpaperMac running. Use the menu bar icon to reopen the window, pause/resume playback, mute, hide private wallpapers, or quit.
- **Automatic updates**: Checks GitHub Releases daily by default. Enable "Check and Install Updates Automatically" in **Settings → Launch & Updates** for hands-free updates. Packages are verified with SHA-256 and Ed25519 signatures, with automatic rollback on failure.

## Technical Overview & Building from Source

WallpaperMac's UI is built with SwiftUI and AppKit, playback uses AVFoundation and WebKit, and Wallpaper Engine scenes are rendered natively by an embedded Rust + Metal renderer. If you just want to use the app, the DMG requires no developer tools.

To build from source (requires macOS 13+, Xcode / Swift 5.9+, stable Rust, and `ffmpeg` for packaging):

```bash
./scripts/build-scene-renderer.sh   # Build the Rust renderer and generate Swift bindings
swift build                         # Build the Swift package
./scripts/package-release.sh        # Produce a runnable dist/WallpaperMac.app
```

See the [Contributing Guide](CONTRIBUTING.md) for tests, release steps, and project layout.

## Contributing, Security & License

- [Contributing Guide](CONTRIBUTING.md): Development setup, testing, and pull request guidelines.
- [Security Policy](SECURITY.md): Reporting vulnerabilities and the protection boundaries of assets, hidden items, updates, and lock screen sync.
- [Changelog](CHANGELOG.md): Detailed changes by version.
- Web wallpapers execute scripts and access the network inside the app. Import only pages you trust, and avoid URLs containing sensitive tokens.

Licensed under the [MIT License](LICENSE). As the sole copyright holder, the author has also relicensed all original source code from earlier releases (including `v0.2.3`–`v0.3.9`, previously under GPL-3.0-or-later) under the MIT License; see the Historical Relicensing Notice at the end of [`LICENSE`](LICENSE).
