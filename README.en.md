<img src="Assets/WallpaperMacLogo.png" width="88" alt="WallpaperMac">

# WallpaperMac

[简体中文](README.md) · **English**

WallpaperMac is a native macOS live wallpaper engine and library manager for **images, videos, web pages, and Wallpaper Engine scenes**. Browse and download Steam Workshop wallpapers, assign independent wallpapers or rotating playlists to each display, and bring scenes to life with mouse-driven X-ray reveals and parallax.

**Version 1.0.0** · macOS 13 or later · Apple Silicon (M-series) only · [MIT License](LICENSE)

**[Official Website](https://wallpapermac.mrleft-zjb.com)** · **[Download DMG](https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/download/v1.0.0/WallpaperMac-v1.0.0-macOS.dmg)** · [Release & Checksums](https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/tag/v1.0.0) · [Changelog](CHANGELOG.md)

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
| Optional Accessibility enhancements, lock screen sync, and a global hide shortcut. | Darkroom, Midnight, Morning Light, Blue Hour, Noon, and Embers. |

## Key Features

- **Four wallpaper types**: Local images, videos (built-in ffmpeg fallback for codecs like AV1/VP9), local HTML projects or online URLs, and Wallpaper Engine scenes.
- **Steam Workshop** supports guest browsing and queries Steam Community directly after sign-in. Presets are hidden by default. Downloads require a Steam account that owns Wallpaper Engine.
- **Multi-display & queues**: Assign a fixed wallpaper or named queue per display, with sequential/random order, fixed-interval or video-completion advance, transitions, and hot-plug recovery.
- **Interactive & power-efficient scenes**: X-ray reveal, parallax, and audio reactivity. Static scenes pause when idle to save power, and moving the pointer across displays clears the previous screen.
- **Library organization**: Custom groups plus a smart "Ungrouped" filter, favorites, multi-tag filtering, bulk actions, missing-asset checks, and password-protected hidden wallpapers.
- **System integration**: Per-wallpaper web click interaction, OS-appropriate lock screen sync, six themes, launch at login, pause on battery/full screen/lock, and in-app updates.

## Installation & Upgrades

### Install from DMG

1. Download `WallpaperMac-v1.0.0-macOS.dmg` using the link above.
2. Open the DMG and drag `WallpaperMac.app` into `Applications`.
3. Launch it from Applications and follow the onboarding prompt to choose a library folder.

> **First launch**: The app is ad-hoc signed and is not notarized with an Apple Developer ID. Download only from this project's release page. If macOS says the developer cannot be verified, confirm the download source and choose "Open Anyway" in **System Settings → Privacy & Security**.

To verify your download, run this in the download folder and compare the output with the DMG entry in `WallpaperMac-v1.0.0-SHA256SUMS.txt` on the [release page](https://github.com/MrLLLLLLLLLL/WallpaperMac/releases/tag/v1.0.0):

```bash
shasum -a 256 WallpaperMac-v1.0.0-macOS.dmg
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
2. Filter by type, age rating, resolution, or tags. Presets are hidden by default. Select **Type → Show presets** to include them alongside regular wallpapers. Clearing filters hides presets again. Pasted links and IDs follow the same setting.
3. Sign in with an account that owns Wallpaper Engine in **Settings → Steam Workshop** or at your first download. After SteamCMD sign-in, searches and page requests go directly to Steam Community.
   - For account-specific results, use **Sign in to Steam Community** in the top-right corner of the Workshop and sign in on Steam’s own page. This session is separate from SteamCMD downloads. On macOS 14 and later the app can retain the Community session across launches. On macOS 13 it lasts until you quit.
   - If the Community query fails, the app indicates when it switches to public results and offers a retry. Signing out of the download account also clears the app’s Community session.
4. Select an item to download:
   - Standalone **videos, web wallpapers, and scenes** show a download button and import automatically when finished.
   - Dependent **Presets**, **Windows applications**, and unknown types are view-only so you don't download unplayable packages.
5. The download queue supports retries and resumable downloads. Adjust retry limits in **Settings → Steam Workshop**.

### 4. Apply to displays

1. Select a wallpaper in your library.
2. In the inspector's **"Displays"** section, click **"Apply"** next to a screen—or click **"Queue"** to assign a playlist instead.
3. Each display can run a different wallpaper or queue. Assignments are remembered when a monitor is unplugged and restored when it reconnects.
4. If the aspect ratio looks off, open **"Wallpaper Configuration" → "Fit Mode"** in the inspector to choose **Fill, Fit, Stretch, or Tile** for that wallpaper.

### 5. Adjust wallpaper properties & web interaction

- **Wallpaper properties**: **"Wallpaper Details"** shows the preview, displays and files. **"Wallpaper Configuration"** groups playback, fit and interaction controls. Web and Scene projects can also define properties in `project.json`. Edit toggles, sliders, colors, or text, then click **"Apply Properties"**. Scene parameters update live (file-based properties reload the scene); web pages reload with the saved configuration.
- **Web interaction**: Toggle **"Web Interaction"** under **"Wallpaper Configuration"**. When enabled, the page receives mouse clicks above desktop icons; when disabled, clicks pass through to the desktop. This is **saved per wallpaper and applies instantly**; newly imported web wallpapers default to off.

### 6. Create rotating playlists

1. Open **"Queues"** in the left sidebar and click **"+"** next to the queue list.
2. Click **"Add Wallpaper"** to pick members, reorder them, or set a custom duration per item.
3. Switch to **"Queue Settings"** on the right to configure:
   - **Playback mode**: Sequential or random;
   - **Advance rule**: Fixed interval, or when a video finishes (images and web pages still use the interval);
   - **Transition**: Cut, crossfade, slide left/right, or zoom.
4. Apply the queue to a display from the Library or Displays workspace.

When an external library disconnects, WallpaperMac pauses saving playback state and tries to reload it after the volume remounts. If the warning remains, check the library folder and choose **Retry Load**. Its `playback-state.backup.json` retains the last complete save of queues, display bindings, wallpaper assignments, and profiles.

### 7. Organize: groups, filters & hidden wallpapers

- **Groups & Ungrouped**: Click **"+"** next to "Groups" in the sidebar. Wallpapers with no group (or whose group was deleted) automatically appear under **"Ungrouped"**. Use the right-click menu to move single or multiple items in and out of groups.
- **Search & filters**: Search by name, filter by type, favorites, or recent use, and combine tags (matches any selected tag). Toggle grid/list view, sorting, and bulk selection in the toolbar.
- **Hidden wallpapers**: Right-click an item to hide it behind a password. Hidden items stay out of the grid and are skipped by queues. Press **`Control + Option + H` (⌃⌥H)** anywhere to re-hide immediately. Click "Show Hidden Wallpapers" at the bottom of the sidebar and enter your password to view them.
  > Hiding controls in-app visibility only; it **does not encrypt files**. If you forget the password, you can reset it from the unlock dialog without losing wallpapers.

### 8. Scene interaction (X-ray, parallax & audio)

- **No mandatory permission**: Pointer tracking, X-ray reveal, and parallax work **without Accessibility permission**, and the app never nags you with permission prompts.
- **Optional Accessibility enhancement**: To distinguish clicks and drags on empty desktop space from desktop icons, tap **"Request Access…"** in **Settings → Interaction → Scene Wallpapers** or under the scene's **"Wallpaper Configuration"**.
- **Multi-display & idle sleep**: Moving the pointer past a screen edge immediately clears the old screen's reveal and drag state. When the pointer stops and parallax settles, static scenes pause rendering to save power and wake on the next move.
- **Troubleshooting**: Check **Settings → Interaction → Scene Wallpapers → Mouse Self-Test** to see live global coordinates (origin at the bottom-left of the main display; secondary displays may report negative values). If coordinates move but the wallpaper doesn't react, that scene may not use pointer input, or it may require **holding the left mouse button** to reveal.
- **Audio reactivity** on macOS 14.2+ is opt-in under **Settings → Interaction → Scene Wallpapers → Audio Reactivity**. In macOS **Screen & System Audio Recording** settings, allow system audio only. WallpaperMac remembers your choice for the same signing identity. macOS manages the actual permission, and you can turn audio reactivity off in the app at any time.

### 9. Lock screen sync

Turn on **Sync Current Wallpaper to Lock Screen** under **Settings → Interaction → Lock Screen Wallpaper**. It is off by default. Each display follows its own active wallpaper or queue. Settings shows the sync status for each display. Older per-wallpaper overrides are ignored but not automatically deleted.

- **macOS 26 or newer** uses [LiveWallpaper's Apple Aerial strategy](https://github.com/NOOB-3301/LiveWallpaper/blob/566acde/Sources/PaperFlowService/LockScreen.swift). Open Wallpaper settings, download and select an Aerial and enable **Show as screen saver**. Videos are muted, scenes become short loops, and images and web snapshots stay still. Each display keeps its latest request, with at least 30 seconds between installs. If no Aerial is available, the app shows instructions and leaves desktop images alone.
- **Independent displays** require different Aerials. Turn off **Show on all Spaces** in [Wallpaper settings](https://support.apple.com/guide/mac-help/mchlp1103/mac), select a different fixed Aerial for each display, wait for downloads to finish and click **Retry** in WallpaperMac. Displays that share an Aerial show the same picture, with priority given to the main display.
- **Sync Hidden Wallpapers** is off by default. Unlock hidden mode in the library and confirm this option separately in lock screen settings. Each time you unlock hidden mode, anyone looking at the lock screen may see those wallpapers. Leaving hidden mode or revoking consent cancels pending private exports and attempts to restore the originals. macOS may retain cached images.
- **Upgrading from still sync to Aerials** requires a new confirmation. If the previous desktop image is unavailable, select an Aerial for each affected display, return to WallpaperMac, click **Retry** and enable sync. The app keeps any snapshot still in use until you change that wallpaper.
- **Older macOS versions** use a still. Identical frames reuse the same file. Each display updates its queued still at most once every six hours. By default, new stills pause when the system image cache reaches 1 GiB. With automatic cleanup enabled, the combined limit below applies instead. Desktop rotation continues as usual.

#### Lock screen storage

Open **Settings → Interaction → Lock Screen** to see the macOS image and Aerial caches separately and in total. Refresh the measurements or open individual folders in Finder. WallpaperMac’s lock screen files include Aerial recovery backups and appear separately, outside the system cache limit.

- **Total limit** triggers cleanup. **Clean down to** sets the target. Both values are editable in GiB to three decimal places and default to 5 and 4. The target must be nonnegative and below the limit. For example, 10 and 6 start cleanup at 10 GiB and aim for 6 GiB.
- **Automatic cleanup** starts off. Saving limits alone keeps it off. After confirmation, WallpaperMac checks at startup, when settings are saved, after sync writes or wake, and about every five minutes while running. At the limit it **permanently deletes** eligible BMP files, least recently used first, bypassing the Trash.
- **Clean Lock Screen Cache…** previews the estimated file count and size. Confirming moves all revalidated candidates to the Trash regardless of the automatic target. Check your desktop and lock screen before deleting those images from the Trash to reclaim space.

Both macOS caches can include other apps’ wallpapers. Both cleanup modes skip identified current images, open files and images used within the last hour. They retain the three newest images per resolution, separately for each Aerial slot. Original images, videos, backups and databases stay intact. Protected files may keep usage above the target, and macOS may rebuild cached images.

> **Scope**: Aerial sync backs up and temporarily replaces the downloaded Aerial videos selected by your displays. The desktop and screen saver may show the same wallpaper. Turning sync off or quitting normally restores the originals when possible. Do not delete `~/Library/Application Support/WallpaperMac/LockScreen/AerialBackups/` before restoration completes. FileVault and the pre-boot login screen aren't changed. Web snapshots can contain private content.

### 10. Menu bar & automatic updates

- **Menu bar app**: Closing the main window keeps WallpaperMac running. Use the menu bar icon to reopen the window, pause/resume playback, mute, hide private wallpapers, or quit.
- While running, WallpaperMac checks GitHub Releases about every five minutes by default. It also checks at launch, on wake and when connectivity returns. A menu bar dot and an **Update Available** button in the main window open the update page. Checks back off on network errors and respect GitHub rate limits.
- In **Settings → Launch & Updates**, check manually or enable optional macOS notifications. Each version triggers one notification when ready to install. **Remind Me Tomorrow** defers reminders and automatic installation for that version for 24 hours.
- Read formatted release notes and copy the original Markdown on the update page. After installing, select **Current Release Notes** to read the bundled notes offline.
- **Automatically Download and Install Updates** is off by default. When enabled, automatic checks trigger a download, SHA-256 and Ed25519 verification, installation and a restart. Failed installations roll back automatically.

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
