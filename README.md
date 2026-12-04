# Raptor OS

**Current version:** v3.0.0

Raptor OS is a Bazzite-based Linux distribution I maintain, with KDE Plasma on an atomic image. It includes the tools I want on a desktop: updates, hardware controls, local music, and task management.


> **Before installing:** Back up important files. Test Raptor OS in a virtual machine or on a separate drive first. Allow at least 50 GB for a dual-boot installation. The installer currently expects one disk; multi-disk layouts and custom mount points are not supported by Anaconda's bootc install path yet. The OCI image build and fresh-install ISO build are separate; use only an ISO and checksum published on the official release page.

## Project goals

- **Desktop-first setup:** updates, app installation, hardware settings, and recovery should be accessible through graphical tools.
- **Keep the base reliable:** use the atomic update model and retain a rollback path. Avoid system-wide tweaks that trade stability for small benchmark gains.
- **Windows app support:** use Wine for ordinary Windows programs and the optional Proton/UMU path for games. Compatibility depends on the application.
- **Hardware support:** test Wi-Fi, Bluetooth, graphics, audio, controllers, sleep and resume on real hardware before describing a fix as complete.
- **Measured performance changes:** make changes only when there is a clear benefit, and avoid disabling services that other desktop or gaming features need.
- **Optional software:** you pick your own browsers, chat clients, and other apps instead of installing a large default bundle.
- **Document limitations:** distinguish tested hardware and features from work that is still being developed.

This README covers Home Edition. Security Edition has a separate repository, toolset, and configuration.

### Application architecture & language policy

Raptor OS is an atomic image. Applications are baked into the image at build time rather than installed through a normal package manager at runtime.

**Language ownership:**

- **OS image construction & system glue** → Bash + BlueBuild / rpm-ostree
- **Simple desktop utilities** → Python (GTK4 / libadwaita)
- **Core or performance-sensitive apps** → Rust
- **Third-party engines we package** → Keep upstream, wrap cleanly, credit properly

**Naming conventions:**

- User-facing name: `Raptor <Name>`
- Binary: `raptor-<name>`
- Desktop file: `raptor-<name>.desktop`
- Install script: `files/scripts/<name>/install.sh`

#### Raptor Shroudly specifically

- **Raptor Shroudly is a ported version of upstream Shroudly**, ported and updated for compatibility by Me. The **upstream Shroudly Electron application** is the functional core (engine + UI), sourced from the pinned submodule and credited; Raptor keeps upstream intact and applies its own changes (the footer credit, the Advanced-engine build, and game-UDP handling) as a patch at build time. Its packaged Electron payload is included in the image and verified by the build.
- The **Rust/Slint dashboard** (`files/scripts/shroudly-raptor/crates/shroudly-raptor`) is the future native Raptor layer. It does not yet perform network routing; it is intentionally separate from the upstream project.

This separation is deliberate, not accidental duplication.

### Recovery

Raptor Update Manager can stage a rollback to the previous OSTree deployment when one is available. It does not roll back Flatpak versions, personal files, or every setting in the home directory.

### Raptor desktop apps

Raptor Tasks stores tasks locally with search and filters. Raptor Wallpaper provides a searchable gallery and can set the desktop or lock-screen image. Raptor Music uses a wrapper-first design: Raptor provides the unified interface, library, queue, metadata model and playback controls, while provider adapters connect Spotify, YouTube, SoundCloud, Bandcamp, and Audius. The UI stays independent of provider APIs and audio-engine details. Local files remain a first-class source. Jamendo, Apple Music, MusicBrainz and TIDAL are not playable catalogues: old playlist rows that still name them are refused in the app instead of opening a provider page. They are not requirements for the core app. Provider linking or metadata access does not grant full-track playback rights, so Raptor Music only plays audio it is authorized to stream and never opens a provider player. The normalized `UnifiedTrack`, `AudioSource` and `AudioBackend` layers keep those differences behind the app's provider and playback boundaries.

---

## Gaming and power defaults

When a game requests GameMode, Raptor OS suppresses notification popups and reduces KDE animation duration. The GameMode end hook restores the previous notification state and animation setting. These desktop changes do not alter network settings.

## Raptor Update Manager

System updates use rpm-ostree's local status and cached update information rather than resolving an image on every manual check, with a fast live check when the cache has nothing to say. System and user Flatpak update checks run concurrently with bounded timeouts. Choose **Update & Reboot** to start a system update; a confirmation comes first, then a 30-second countdown with a working Cancel button, and the machine restarts after the new deployment is staged. Flatpak-only updates do not require a reboot.



Raptor leaves Steam's network and shader-cache settings at their defaults and does not force vendor-specific GPU power states through GameMode. Controller access rules remain available. USB autosuspend follows kernel defaults except for device-specific recovery settings.

## Wi-Fi power management

NetworkManager keeps its normal Wi-Fi power-saving and scan-MAC privacy defaults. Raptor Cortex → Settings → Wi-Fi Compatibility provides an opt-in **Disable Wi-Fi power saving** switch for adapters that exhibit reconnect failures or latency spikes with 802.11 power saving. The workaround is not enabled globally because it can reduce laptop battery life. Reconnect to Wi-Fi after changing the setting.

## Steam performance and troubleshooting

GameMode is available when a game requests it natively or is launched with `gamemoderun %command%`. Raptor does not enable GameMode's global GPU performance-level overrides: upstream labels these at-your-own-risk changes, and forcing them across mixed AMD/NVIDIA hardware is not a safe universal default. The system power profile and graphics driver retain control.

- Leave Steam's shader pre-caching at its own default unless troubleshooting a specific issue; disabling it can increase first-run shader compilation stutter.
- If Steam's store/library interface or Big Picture is sluggish while games run normally, try **Steam → Settings → Interface → Enable GPU accelerated rendering in web views**, then restart Steam. Some NVIDIA setups may show menu-rendering artifacts; turn the option back off if they appear.
- Downloads can be limited by CPU decompression, verification, or storage write speed as well as network bandwidth. Check CPU and disk activity before changing network settings.

## System Requirements

Raptor OS comes as two images. Both are x86-64 and UEFI only, and legacy BIOS/CSM does not boot them. Pick the image that matches the machine, then use its table.

### Raptor OS (Plasma)

This is the desktop image for current hardware.

| Component | Minimum to install and use | Recommended |
|---|---|---|
| **CPU / architecture** | x86-64 (AMD64/Intel 64) with x86-64-v2 support and 4 cores at roughly 2 GHz. Intel Nehalem (2008) and AMD Bulldozer (2011) or newer. Core 2, Phenom II and older CPUs cannot boot it. Examples: Intel Core i5-8250U (4C/8T) or AMD Ryzen 3 2200G (4C/4T). | 6-core Ryzen 5 3600 or Intel Core i5-10400 class or newer |
| **Memory** | 8 GB RAM | 16 GB or more for gaming, browsers and multitasking |
| **Graphics API** | A working Linux graphics driver with **Vulkan 1.3+** | A modern discrete or integrated GPU with a current Mesa or vendor driver |
| **AMD GPU** | Radeon RX 460/560 (Polaris), Vega or newer with `amdgpu` and RADV. Older GCN 1/2 needs a recent kernel and driver. Pre-GCN cards are OpenGL only. | Radeon RX 5000 series, RDNA or newer |
| **Intel GPU** | Intel HD Graphics 520, UHD 620/630 or newer when Mesa ANV exposes Vulkan 1.3. Pre-Broadwell graphics (Gen7 and older, such as HD 4000 and HD 3000) are OpenGL only. | Intel Iris Xe or Arc |
| **NVIDIA GPU** | NVIDIA cards run on Nouveau with the generic image: fine for the desktop and light games, slow for 3D. For proprietary 3D, use a matching NVIDIA Bazzite image; Maxwell (GTX 750) or newer is the compatibility floor, and Pascal (GTX 1060) or newer is the performance recommendation. Kepler cards use the Xfce image for the 470 driver. | Turing (GTX 16 / RTX 20) or newer with the matching NVIDIA driver image |
| **Storage** | 50 GB free on an internal SSD, GPT partitioning | 120 GB or more on an SSD, plus space for games and optional apps |
| **Firmware** | UEFI; legacy BIOS/CSM is unsupported | UEFI with Secure Boot if you want it |
| **Network** | Internet access for installation, updates and optional app downloads | Stable broadband |

### Raptor OS (Xfce)

This is the old-PC image. Use it for older and lower-memory machines, dated CPUs and GPUs, and Kepler cards.

| Component | Minimum to install and use | Recommended |
|---|---|---|
| **CPU / architecture** | x86-64 (AMD64/Intel 64) with x86-64-v2 support and 4 cores at roughly 2 GHz. Intel Nehalem (2008) and AMD Bulldozer (2011) or newer. Core 2, Phenom II and older CPUs cannot boot it. | A four-core x86-64-v2 CPU or newer |
| **Memory** | 8 GB RAM. Machines with 4 GB are the optimization target for this image, but 4 GB is not a supported minimum yet. | 8 GB or more |
| **Graphics API** | OpenGL on X11 for the desktop. Vulkan 1.2 on Kepler with the 470 driver. Vulkan 1.3 for modern Proton, DXVK 2.x and VKD3D-Proton. | A card with Vulkan 1.3 for modern games |
| **AMD GPU** | A card with a working Mesa driver for the desktop. Vulkan 1.3 needs Polaris or newer. Older GCN 1/2 needs a recent kernel and driver, and pre-GCN cards are OpenGL only. | Radeon RX 5000 series, RDNA or newer |
| **Intel GPU** | A card with a working Mesa driver for the desktop. Vulkan 1.3 needs Broadwell or newer. Gen7 and older are OpenGL only. | Intel Iris Xe or newer |
| **NVIDIA GPU** | Kepler (GTX 780 and similar) on the included 470 legacy driver. Maxwell, Pascal, Volta and Turing also work on that driver. Newer cards are better served by the matching modern NVIDIA driver image. | Kepler on the 470 driver, or a Vulkan 1.3 card for modern games |
| **Storage** | 50 GB free on an internal SSD or eMMC, GPT partitioning | 120 GB or more |
| **Firmware** | UEFI; legacy BIOS/CSM is unsupported | UEFI with Secure Boot if you want it |
| **Network** | Internet access for installation, updates and optional app downloads | Stable broadband |

Bazzite's legacy proprietary driver covers Pascal, Maxwell and Volta, and its modern open driver covers Turing and newer. Raptor has to be built or rebased on the matching NVIDIA base image; the generic base does not include every NVIDIA driver. The Xfce image installs the 470 driver itself.

Kepler cards stop at Vulkan 1.2. Modern Proton, DXVK 2.x and VKD3D-Proton need Vulkan 1.3, so they do not run on Kepler. Native Linux and OpenGL games, older Proton with DXVK 1.10, and Wine through OpenGL do run. The 470 driver needs X11, and Plasma 6.8 no longer ships an X11 session, which is why the 470 driver lives on the Xfce image. On the Plasma image Kepler cards use Nouveau, which handles the desktop and light games but is slow for 3D because it cannot reclock.

Raptor OS (Xfce) uses Xfce on X11 instead of Plasma on Wayland. It ships Thunar, the Xfce terminal, Mousepad and Ristretto instead of the KDE apps, and it does not include the Plasma-only Raptor HUD shell. The Raptor apps, the Wine menu entries, the battery and AC defaults, the GameMode compositor toggle, the window behaviour and the Raptor OS menu category carry over. The Wallpaper app sets the Xfce backdrop through xfconf, and the lock-screen button works.

Raptor is x86-64 only, so ARM Chromebooks are unsupported. Bazzite's gaming baseline is a quad-core 2 GHz CPU and 8 GB RAM, which puts many entry-level Chromebook processors and 4 GB devices below the supported line. The Xfce image is the one aimed at those machines, but 4 GB remains an optimization target under development, not a supported minimum. Compatible x86-64 Chromebooks still need UEFI, a supported Wi-Fi device and Vulkan 1.3 graphics. Support is model-specific and not guaranteed, and Vulkan support alone does not mean games will run well.

Hardware baseline follows [Bazzite's published gaming requirements](https://docs.bazzite.gg/Gaming/Hardware_compatibility_for_gaming/) and [GPU support notes](https://docs.bazzite.gg/General/FAQ/). GPU examples are API-floor examples, not game-performance guarantees: see Intel's [Vulkan support matrix](https://www.intel.com/content/www/us/en/support/articles/000005524/graphics.html), AMD's [Vulkan 1.3 compatibility notes](https://www.amd.com/en/resources/support-articles/release-notes/RN-RAD-WIN-22-1-2-VULKAN-1-3.html), the [Mesa RADV hardware/API matrix](https://docs.mesa3d.org/drivers/radv.html), and NVIDIA's [Vulkan driver support](https://developer.nvidia.com/vulkan-driver).

---

## Desktop customization

Raptor OS includes an optional **Raptor Flight Deck** panel preset for KDE Plasma 6. Right-click the desktop, choose **Add Panel**, then select **Raptor Flight Deck**. It creates a compact bottom panel with the standard KDE launcher, workspace switcher, running applications, system tray and clock. It does not replace or remove an existing panel; remove the old panel manually after checking the new layout.

Raptor Wallpaper also supports setting the desktop and lock-screen image independently.

## Installation

**Official downloads:** [Raptor OS on Internet Archive](https://archive.org/details/raptor-os_202605). Use an ISO only when the release page lists it with its matching SHA-256 checksum. The image and ISO builds are separate; build artifacts are not stable release downloads. The installer leaves disk selection and partitioning interactive on one disk and does not automatically erase a drive.

After downloading the ISO, flash it to a USB drive:

- **[Rufus](https://rufus.ie/en/)** — select **DD image mode** + **GPT** partition scheme
- **[Ventoy](https://www.ventoy.net)** — copy ISO to Ventoy USB, boot and select it
- **[Fedora Media Writer](https://github.com/FedoraQt/MediaWriter)** — write the ISO to a USB drive

### Rebase from Bazzite (no reinstall)

```bash
# Step 1 — unverified image to start the transition
rpm-ostree rebase ostree-unverified-registry:ghcr.io/cerberus9-dev/raptor-os:latest
systemctl reboot

# Step 2 — switch to the signed image
rpm-ostree rebase ostree-image-signed:docker://ghcr.io/cerberus9-dev/raptor-os:latest
systemctl reboot
```

> **Already on Raptor OS?** Open **Raptor Update Manager** and choose **Update & Reboot** to update the system image and Flatpaks.

---

## First Boot

A one-time **Welcome to Raptor OS Home** dialog appears before the browser, chat-client, and optional-app choices:

1. **Browser choice** — no browser ships in the image; Raptor keeps the default *minimal*. Choose Firefox, Brave, Zen Browser, Floorp, Waterfox, Chromium, Chrome, or Edge (each a one-time Flathub download, Firefox pre-selected). Shows a network check, download progress bar, and retry prompt on failure. "Skip — No Browser" installs nothing and forces no default.
2. **Chat client choice** — choose official Discord, Vesktop (Vencord), Equibop (Equicord), or GoofCord. None is pre-installed. "Skip — Install Neither" is always available.
3. **App picker** — around 140 optional entries across 17 categories, covering communication, productivity, privacy, creative work, media, gaming, emulation, education, development, accessibility, and system utilities. Nothing is pre-selected. Reopen **Raptor App Picker** from the application menu to install more software later. "Skip — Install Nothing" is always available.

---

## What's Included

### Pre-installed (always present)

| Category | Apps |
|---|---|
| **Gaming** | Heroic Games Launcher (Epic/GOG/Amazon), ProtonUp-Qt, Protontricks, Wine, Winetricks |
| **Media** | mpv (lightweight playback) |
| **System** | htop, KDE Partition Manager, Plasma System Monitor, Gwenview, KCalc, Fastfetch, p7zip |
| **Raptor Apps** | Raptor Cortex, Raptor Wallpaper, Raptor Update Manager, Raptor Tasks, Raptor Music, and **Raptor Shroudly** — grouped under their own **Raptor OS** category in the app menu |

| **Overlays** | MangoHud (green palette, Shift+F12), Gamemode |

---

### Choose at First Boot

| Category | Apps |
|---|---|
| **Communication** | Telegram, Signal, Element, Discord, Slack, Zoom, Pidgin, Mumble, Jami, Fractal, KDE Connect, Thunderbird, Proton Mail Bridge |
| **Productivity** | LibreOffice, ONLYOFFICE, Planify, Errands, Super Productivity, Joplin, Obsidian, Standard Notes, MarkText, Zotero, Okular, RSS Guard |
| **Passwords & 2FA** | Bitwarden, KeePassXC, Proton Pass, Authenticator |
| **Privacy & Security** | Tor Browser, Mullvad Browser, OnionShare, Proton VPN, Cryptomator, Metadata Cleaner |
| **De-Googled** | LibreWolf, Ungoogled Chromium, FreeTube, Organic Maps, Nextcloud |
| **Graphics** | GIMP, Krita, Inkscape, Darktable, digiKam, Blender, Pinta, Drawing, Upscayl |
| **Screenshots & Capture** | Flameshot |
| **Video & Streaming** | OBS Studio, Kooha, Boatswain, Kdenlive, Shotcut, HandBrake, Parabolic, MakeMKV |
| **Audio & Players** | VLC, Celluloid, Clapper, Strawberry, Amberol, Spotify, Plex, Audacity, LMMS, Ardour, EasyEffects, Helvum |
| **Gaming** | Heroic Games Launcher, Lutris, Bottles, PortProton, Prism Launcher, Sober, QRookie, Cartridges, GOverlay, Moonlight, Sunshine, Chiaki |
| **Emulators** | RetroArch, Dolphin Emulator, PCSX2, DuckStation, RPCS3, Flycast, ScummVM, OpenRA |
| **Devices & Accessibility** | Solaar, Piper, OpenRGB, Speech Note |
| **Torrents** | qBittorrent, Transmission, Fragments |
| **Education & Science** | LabPlot, Cantor, KAlgebra, Kalzium, Step, KStars, Stellarium, Marble, KGeography, KTurtle, Anki |
| **Development** | VSCodium, VSCodium Native, VS Code, IntelliJ IDEA Community, PyCharm Community, GitHub Desktop, Godot Engine, Pods, GitHub CLI, Neovim, C/C++ toolchain |
| **System & Utilities** | LocalSend, Save Desktop, Gear Lever, Resources, Mission Center, Warehouse, Flatseal, BleachBit, Filelight, File Roller, Impression, Deja Dup, Warp, RustDesk, Remmina, GNOME Boxes, btop |
| **Fun & Reading** | Foliate, Calibre, Tuba, Cavalier |

---

## Raptor Cortex

Cortex is organized into Overview, Graphics, Games, Optimize, and Settings tabs. The Graphics tab groups live GPU temperature, model/load/clock/VRAM telemetry, and GPU performance profiles in one place, while the Overview tab carries the read-only fan sensors next to the CPU temperature. Unsupported readings are omitted rather than fabricated; fan controls remain with firmware and supported kernel interfaces. Memory compression uses ZRAM with conservative sizing.

**Performance and memory manager**

GTK4/Adwaita app with Power Saving / Balanced / Performance modes. **power-profiles-daemon is the sole owner of CPU governor, boost, EPP, frequency and firmware power policy**, keeping KDE Powerdevil's battery slider functional. Cortex applies separate device-level tuning (such as PCIe/NVMe where supported) and reports failures instead of silently claiming success.

- **Live stats** — RAM, swap, ZRAM, CPU boost, CPU temperature (colour-coded), CPU frequency, memory/swap state, and time since the last optimization run. GPU temperature, adapter model/load/clock/VRAM live in the Graphics tab when the driver exposes them, and the read-only fan row sits on Overview next to the CPU temperature
- **Optimize Memory Now** — performs bounded, pressure-aware reclaim; it does not indiscriminately flush useful file/game caches
- **Quick Actions** — One-Click Boost (Performance profile, supported GPU profile, optional indexer pause and pressure-aware memory reclaim), Restore Desktop, Clear Shader Cache
- **Persistent Settings** — apply saved mode on every boot, auto-switch to Performance for games launched from the Game Library, auto-restore the previous mode when they exit
- **Scheduled Cleanup** — optional, disabled-by-default pressure-aware memory reclaim on a configurable timer (5–120 min)
- **Game Mode** — pauses optional file indexers, thumbnail work, and KDE crash reporting while a game is active; audio, networking, Bluetooth, package management, storage maintenance, and user applications remain available. Suspended work is restored when Game Mode ends

## GPU profiles

GPU profile selection is part of **Raptor Cortex → Graphics**. The available choices are Auto Detect, Balanced, Max Performance, Extreme, and Power Saving. A selection is applied immediately and saved for the next boot.

## Raptor Tasks

A GTK4/Libadwaita task list with category filters, keyboard shortcuts, an empty-state message, and per-user JSON storage. Newest tasks show up first, deleting one offers an Undo, and a damaged entry is skipped with a note instead of wiping the list. Saves are atomic so an interrupted write cannot truncate the previous task list; damaged data is preserved for recovery rather than silently discarded.

## Raptor Wallpaper

Wallpaper picker with a thumbnail grid. Select an image to apply it; the gallery includes five Raptor wallpapers and images from your Pictures folder. Fit mode control (Fill/Fit/Stretch/Center/Tile). Right-click any image file in Dolphin → **Set as Raptor Wallpaper** to apply it directly with no window opening. Add the Raptor Wallpaper widget from **Add Widgets** and right-click the desktop to open the picker or jump to the next or a random wallpaper. Settings are saved atomically, damaged preferences are preserved for recovery, and inaccessible image folders no longer prevent the rest of the gallery from loading.

## Raptor Music

Raptor Music uses a provider-neutral `UnifiedTrack` model for online discovery state, persistent provider-track records and queue playback resolution. Slint receives lightweight display rows derived from those records; the queue resolves IDs back through the normalized model before handing a source to the current audio engine. A small compatibility conversion remains at the CPAL player boundary while the decoder API is migrated.

Raptor Music searches Spotify, YouTube, SoundCloud, Audius, and Bandcamp all at once and mixes the results together, so tiny artists, mid-size indie acts, and the big names show up side by side. The same song from two places collapses into one row. No ads, no tracking. Searches, artwork and stream metadata go to the providers you search; Raptor does not send listening history to a server of its own.

Spotify works without a developer app: search uses the same public session the web player hands out to logged-out visitors, and signing in uses the web player's own public client, so your library and playlists sync without registering anything. Tokens stay in the operating-system credential store. Imported Spotify playlists become local playlists whose entries keep their provider IDs and play through the same YouTube audio match as a search result. YouTube is keyless too, through yt-dlp — no API key to set up — and audio comes straight from the video. YouTube Music signs in inside Raptor Music, imports playlists and liked songs as an Imported profile, creates playable local playlists from them, and hands the same private session to yt-dlp for search and playback. Local files show their embedded ID3, FLAC or MP4 cover art, or a `cover.jpg` / `folder.png` beside the track. SoundCloud uses its public API. Bandcamp search uses the public autocomplete endpoint served by Bandcamp's website. That endpoint is undocumented and can change; playback resolves the public track page and plays it through the local audio engine, without extracting protected media URLs or bypassing provider restrictions.

A first track starts from an HTTP range stream so playback can begin after a small probe; when the host cannot provide a trustworthy range stream, Raptor Music falls back to copying the authorized HTTPS response to an unnamed temporary file in 64 KiB chunks and decoding from that file. Both paths bound application RAM use rather than allocating a full-track byte vector. The existing CPAL streaming paths also use temporary disk files. Audius remains available as an independent catalogue source. MusicBrainz, Apple Music and Jamendo are not playable catalogues: MusicBrainz was metadata-only and opened its website, and the other two required developer credentials the app cannot ship. Raptor Music does not bypass subscriptions, ads, DRM or playback restrictions. The database is stored under `$XDG_DATA_HOME/raptor-music/` or `~/.local/share/raptor-music/`.

## Release pipeline (maintainers)

The **Build Raptor OS** job publishes both signed OCI images from one matrix run, Plasma (`raptor-os`) and Xfce (`raptor-os-xfce`), for existing installations and Raptor Update Manager. It does not create an installer ISO.

The separate **Build Raptor OS ISOs** build produces both installer ISOs from those published images in one run, with the Plasma and Xfce jobs running in parallel: `raptor-os-home-edition.iso` for Plasma and `raptor-os-xfce-edition.iso` for Xfce. Each ISO is uploaded as its own workflow artifact with a SHA-256 checksum and the pinned image digest, under `raptor-os-plasma-iso-<run>` and `raptor-os-xfce-iso-<run>`. Download the artifact you want, unzip it, and flash the ISO. The ISOs are network installers built from Fedora 44's Everything netinst image (the images themselves are Fedora 45; the installer environment stays on Fedora 44 for now). Installation needs a working network connection. The build verifies Fedora's signed checksum and the image's cosign signature, installs the image by digest through Anaconda's bootc command, and records the mutable `:latest` tag as the update target, so updates keep arriving through Raptor Update Manager. Publish the ISOs and checksums to the Internet Archive release page before treating them as public releases.

## Discord alternatives

The first-boot chooser offers the official Discord client, Vesktop, Equibop, and GoofCord as optional downloads. Equibop is the Equicord-based Discord desktop client and is available on Flathub as `org.equicord.equibop`. GoofCord is another community Discord client with privacy-focused settings and plugin/theme support.

[Meowcord](https://github.com/meowcorded/meowcord) is also documented as an alternative, but it is **not a desktop Discord client**: it is a self-hosted, federated Discord-like service, currently described by its maintainers as very early alpha. It requires hosting infrastructure and a server instance, so Raptor does not pretend it can be installed as a normal first-boot desktop app. You can explore or self-host it separately.

## Raptor Shroudly

Raptor Shroudly is a ported version of Shroudly, ported and updated for compatibility by Cerberus. The upstream Shroudly desktop app by **umutxyp / Codeshare Technology Ltd** is bundled in the image as the functional core (engine + UI), with the original project credited; Raptor's own changes are applied as a patch at build time, and upstream is not claimed as Raptor's work. It routes supported apps' traffic through the Shroudly engine — Games and apps mode covers Roblox (via Sober) and other Flatpak programs, running the packet engine for UDP only on Linux so game and voice traffic get decoy handling while regular web traffic stays on the proxy — and Advanced mode adds packet-layer handling for game UDP. The separate Rust/Slint dashboard (`files/scripts/shroudly-raptor/crates/shroudly-raptor`) is a future native layer and is not the shipped app.

---

## Performance

### GPU
- **Auto GPU detection** at boot — AMD, NVIDIA, Intel and hybrid configurations; selects supported GPU environment and driver settings. CPU power policy is handled separately by power-profiles-daemon
- **Cortex telemetry** — reports GPU model, utilization, clock, VRAM, and available fan sensors. Fan readings are read-only; Cortex does not write fan speeds or overclock settings.
- **Shader compilation** — driver and game behavior varies by GPU and Mesa version; no fixed performance improvement is claimed.
- **Mesa GL threading** is enabled for Wine/Proton where supported; native applications keep driver defaults to avoid global compatibility regressions
- **`WINE_FULLSCREEN_FSR` and `DXVK_ASYNC` not set globally** — both caused flickering in OpenGL games (Project Zomboid). Set per-game in Steam launch options instead

### Wine & Windows Apps
- **Normal Wine is the default:** use `wine program.exe`, `winecfg`, `wineboot`, `wineserver`, and `winetricks` as expected. The standard `~/.wine` prefix remains the default; no mandatory profile manager, wizard, storefront setup, or custom prefix setup is imposed.
- **Simple desktop integration:** opening a Windows executable can launch it with Wine, and MSI installers are passed to `wine msiexec /i`. KDE's context menu offers a direct **Open with Raptor Wine** action.
- **Optional Proton for games:** **Run with Raptor Proton** uses UMU to launch Windows executables with Proton, its game-focused patches, and supported DXVK/VKD3D translation in the Steam Linux Runtime. The Steam client is not required. UMU may download its runtime and Proton components on first use. MSI installers remain on the normal Wine path (`wine msiexec /i installer.msi`); the Proton helper is for executable game launches.
- **Keep the layers separate:** regular desktop applications stay on Wine by default; you choose Proton only when a game or application benefits from it. Existing Wine commands and user-supplied `WINEPREFIX` values remain usable.
- **Useful components included:** Wine Mono, Gecko, and Winetricks are available for common Windows application dependencies. No global DLL overrides or forced esync/fsync settings are applied.
- **Compatibility is program-specific:** anti-cheat, DRM, kernel drivers, unsupported APIs, and application-specific bugs can still prevent software from running. Raptor does not promise universal Windows compatibility.

### File Manager (Dolphin)
- **Default file browser** — Dolphin, not Nautilus (removed). Folders and image types are bound via system-wide `/etc/xdg/mimeapps.list` (+ skel + login migration for existing accounts)
- **Archive-selection safeguards** — Dolphin's information-panel archive extraction and Baloo content reads are disabled for archive files, and Ark's expensive upstream Compress/Extract plugins are removed to avoid known selection/context-menu stalls. Raptor replaces them with lightweight KIO service menus for **Extract Here**, **Extract To…**, and **Create Archive…**, calling Ark's documented batch interface directly. Double-clicking archives opens Ark; the image includes Ark, 7-Zip and Info-ZIP `unzip`, and common ZIP MIME aliases are routed to Ark to avoid external-open loops. Drag-and-drop extraction remains disabled, and these workarounds do not claim to eliminate every upstream Ark/Dolphin freeze.
- **Preview plugins limited to images + folders** — video/audio/document thumbnail generation could stall selection on large media folders; restricting the enabled thumbnails keeps Dolphin responsive
- **Archive MIME defaults bound to Ark** — double-clicking common ZIP/TAR/7z/RAR formats opens Ark; ZIP MIME aliases are explicitly associated to avoid Dolphin's external-open-as-folder bug

### CPU & Power
- **power-profiles-daemon** owns CPU governor, boost, EPP, frequency limits and supported firmware platform profiles. KDE Powerdevil and Raptor Cortex use this shared interface, so the desktop battery slider remains authoritative
- **Cortex device tuning** is limited to independent controls such as PCIe/NVMe power settings; unsupported hardware is left unchanged
- **Game Mode** avoids repeatedly rewriting CPU policy or performing disruptive memory operations at game launch

### Memory & Low-RAM Tuning
- **ZRAM** — enabled for compressed swap in memory. Capacity and compression behavior are controlled by the image's zram-generator configuration; actual results depend on available RAM, workload, and CPU speed.
- **Kernel reclaim tuned for compressed swap** — `vm.swappiness=180`, `vm.page-cluster=0`, `vm.watermark_boost_factor=0`, `vm.watermark_scale_factor=125`, and smaller dirty-page ratios. This keeps anonymous pages in zram instead of dropping file cache, wakes reclaim earlier, and stops one large write from flooding a slow disk or eMMC. Both images share these settings.
- **Bounded journal** — journald is capped at 200 MB system and 64 MB runtime, so log growth cannot crowd a small SSD or eMMC; old boots are vacuumed automatically.
- **Slow-disk service timeouts** — services get 120 s to start and 30 s to stop. That is enough for a cold start on a spinning disk or a worn eMMC, where systemd's 90 s default could mark a healthy unit failed and tear it down.
- **Baloo** — filename-only indexing with full-text content indexing disabled and a reduced worker count
- **Cortex One-Click Boost** — applies the Performance power profile, pauses configured optional indexers, and requests bounded memory reclaim only under pressure
- Cortex does not flush all caches, change process OOM scores, or force memory compaction as routine optimization.

### Audio
- **PipeWire 512-sample default quantum** (~10.7 ms) for both the native graph and the `pipewire-pulse` compatibility layer used by Electron/Chromium apps; real-time scheduling is enabled with bounded RT runtime
- **ALSA buffering is device-aware** — built-in outputs use a 512-sample period; USB audio uses a more conservative 1024-sample period and avoids USB autosuspend; the general resampling path uses quality 6 while USB audio retains quality 10 for fidelity
- **Audio devices suspend after 60 seconds idle** rather than being held awake indefinitely; Bluetooth profile switching prefers high-quality A2DP when a headset supports it
- **PipeWire, pipewire-pulse and WirePlumber restart on failure**, with systemd start limits to prevent crash loops

### Network
- **BBR congestion control + CAKE qdisc**, **128 MB TCP buffers**, **socket busy-polling**, **TCP fast-open**
- **Network's own DNS wins, fast DoT resolvers on fallback** — the per-link (DHCP) resolver is always used first (so school/corporate DNS and captive portals work out of the box); Cloudflare/Quad9 DoT are consulted only when a network provides no DNS server. Pinning Cloudflare as the *only* resolver broke DPI'd networks that block `1.1.1.1`
- **Bounded Wi-Fi recovery** — NetworkManager gets time to complete normal association; a watchdog now detects activation states stuck for about three minutes, serializes recovery attempts, bounds CLI calls, and uses a radio reset only after checking for a likely saved network. Automatic driver reloads are avoided because they can disrupt hardware and are reserved for explicit recovery. Resume recovery remains separate and respects the user's Wi-Fi-off choice

### Input
- **Bluetooth recovery** — the resume hook checks the controller and restarts the Bluetooth stack when needed. Other USB devices retain the kernel's normal autosuspend policy.
- **Touchpad recovery** — the resume hook rebinds the touchpad driver when required.
- **Hardware recovery after suspend** (`raptor-hardware-fixes.sh`) — reconnects Wi-Fi and Bluetooth with bounded recovery steps and syncs mute LEDs with audio state.

---

## Window management
Raptor OS runs KDE Plasma on Wayland with KWin. Legacy X11 applications run through XWayland; this is not a separate Xorg session.

- **Window decorations** — Raptor Aurorae theme with Minimize, Maximize, and Close controls on the right and the App Menu on the left
- **Titlebar double-click** — maximizes the window
- **Focus behavior** — click-to-focus
- **Window snapping and tiling** — dragging a window to a screen edge or corner snaps it to that half or quarter of the screen, and windows snap to each other and to screen edges while dragging
- **Double-click to open** — files and folders open on a double-click, like Windows
- **Panel** — KDE Plasma's panel uses the Raptor Flight Deck theme. The optional layout preset is available from Plasma's Add Panel menu.

--- 

## Built With
- [BlueBuild](https://blue-build.org) — custom OCI image build system
- [Bazzite](https://bazzite.gg) — base image pinned to `stable-45` (Fedora 45, kernel 7.3), with KDE Plasma 6 on Wayland. The major version is pinned instead of the moving `stable` tag so a future Fedora 46 move is a deliberate change. Package steps use BlueBuild's `dnf` module because Fedora 45 images are bootc images, where `rpm-ostree` cannot modify the build container.

## Changelog
See [changelog.md](changelog.md) for full version history.
