# Raptor OS

**Current version:** v3.0.0

Raptor OS is a Bazzite-based Linux distribution I maintain. It's an atomic image with KDE Plasma, plus the tools I actually want on a desktop: updates, hardware controls, local music, and tasks.

> **Before installing:** Back up important files. Test Raptor OS in a virtual machine or on a separate drive first. Allow at least 50 GB for a dual-boot installation. The installer erases the target disk and expects one disk; multi-disk layouts and custom mount points are not supported by Anaconda's bootc install path yet. The OCI image build and fresh-install ISO build are separate; use only an ISO and checksum published on the official release page.

## What I'm going for

- **Desktop first.** Updates, installing apps, hardware settings and recovery should all have a graphical path. You shouldn't need a terminal for the basics.
- **Keep the base reliable.** Atomic updates, a rollback path, and no system-wide hacks that buy a benchmark point and cost stability.
- **Windows apps.** System Wine is included for normal programs, with optional Proton/UMU for games. Whether a specific app works depends on the app.
- **Test on real hardware.** I call Wi-Fi, Bluetooth, graphics, audio, controllers, sleep and resume fixed after using them on a machine, not after reading the code.
- **Measured changes only.** Performance settings move when there's a reason, and I don't switch off services that other desktop or gaming features need.
- **You pick your apps.** You choose your browser, chat client and everything else. Nothing gets a big default bundle.
- **Say what's tested.** Tested hardware and unfinished work are labelled as such.

This README covers Home Edition, both the Plasma and XFCE versions. Security Edition as well as any future editions has its own repository and configuration.

### How the apps are built

The image is atomic, so apps are baked in at build time instead of being installed at runtime.

What gets written in what:

- **OS image and system glue** → Bash with BlueBuild / rpm-ostree
- **Small desktop utilities** → Python (GTK4 / libadwaita)
- **Core or performance-sensitive apps** → Rust
- **Third-party engines** → leave upstream alone, wrap it, credit it

Naming:

- Display name: `Raptor <Name>`
- Binary: `raptor-<name>`
- Desktop file: `raptor-<name>.desktop`
- Install script: `files/scripts/<name>/install.sh`


### Rolling back

Raptor Update Manager can roll back to the previous OSTree deployment when one exists. It won't roll back Flatpaks, your files, or everything in your home directory.

### The apps

Raptor Tasks stores tasks locally with board and list views, lists, priorities, due dates, notes, tags, search and filters. Raptor Wallpaper provides a searchable gallery and can set the desktop or lock-screen image. Raptor Music uses a wrapper-first design: Raptor provides the unified interface, library, queue, metadata model and playback controls, while provider adapters connect Spotify, YouTube, SoundCloud, Bandcamp, and Audius. The UI stays independent of provider APIs and audio-engine details. Local files remain a first-class source. Jamendo, Apple Music, MusicBrainz and TIDAL are not playable catalogues: their provider code has been removed, and old playlist rows that still name them are refused in the app instead of opening a provider page. They are not requirements for the core app. Provider linking or metadata access does not grant full-track playback rights, so Raptor Music only plays audio it is authorized to stream and never opens a provider player. The normalized `UnifiedTrack` model plus the provider, source and playback-engine layers keep those differences behind the app's provider and playback boundaries.

---

## Gaming and power defaults

When a game asks for GameMode, Raptor switches the power profile and GPU profile to Performance, raises the game's scheduler priority a little (nice -5), checks clients every second, enables low-latency scheduling where supported, pins the game to physical cores, turns off notification popups and shortens KDE's animations. The end hook restores your previous power profile, paused services and desktop settings. None of it touches networking.

## Raptor Update Manager

Updates read rpm-ostree's local status and cached update information instead of resolving an image on every check, with a live check when the cache has nothing useful. Flatpak checks for the system and for you run at the same time, with timeouts. A stale Raptor Wine `rpm-ostree` transaction that says `Transaction in progress: install --idempotent wine` is detected, cancelled and cleared automatically before the check or update runs; any other active package transaction is reported clearly and left alone. **Update & Reboot** runs `rpm-ostree update` itself, so it finds the same update the terminal does even when the saved check says there is nothing new. It asks first, counts down 30 seconds with a Cancel button that works, then restarts once the new deployment is staged. When there is no system update, it says so and does not reboot; Flatpak-only updates don't need a reboot.

Raptor leaves Steam's network and shader cache settings at their defaults and doesn't force GPU power states through GameMode. Controller access rules are still there. USB autosuspend follows the kernel defaults, apart from the per-device recovery settings.

## Wi-Fi power management

NetworkManager keeps its normal Wi-Fi power-saving and scan-MAC defaults. Cortex → Settings → Wi-Fi Compatibility has an opt-in **Disable Wi-Fi power saving** switch for adapters that keep dropping connections or spike in latency with 802.11 power saving on. It's off by default because it costs battery life. Reconnect to Wi-Fi after changing it.

## Steam performance and troubleshooting

GameMode runs when a game asks for it, or when you launch with `gamemoderun %command%`. Raptor doesn't turn on GameMode's global GPU performance overrides: upstream marks those as at-your-own-risk, and forcing them across mixed AMD and NVIDIA hardware isn't a safe default. The power profile and the graphics driver stay in charge.

- Leave Steam's shader pre-caching alone unless you're chasing a specific problem. Turning it off makes the first run of a game stutter more.
- If the Steam store or Big Picture feels sluggish while games run fine, try **Steam → Settings → Interface → Enable GPU accelerated rendering in web views**, then restart Steam. Some NVIDIA setups draw menu artifacts with it on; turn it back off if that happens.
- Downloads can be limited by CPU decompression, verification or disk writes, not just bandwidth. Check CPU and disk activity before touching network settings.

## System Requirements

Raptor OS comes as two images. Both are x86-64 and UEFI only, and legacy BIOS/CSM does not boot them. The Plasma image follows Bazzite's 8 GB minimum. KDE Plasma itself can run in less, but 8 GB is the supported baseline for the Plasma gaming image. The Xfce image is the 4 GB low-memory option, for older GPUs, Kepler cards, and machines where X11 fits better; the section below explains that tuning and what has not been tested yet. For an Intel Processor N200 or N100, an older i3 and a 4 GB machine, pick the Xfce image: it is the one built for that class of hardware. Pick the image that matches the machine, then use its columns.

### Requirements by image

| Component | Plasma | Xfce |
|---|---|---|
| **CPU / architecture** | **Minimum:** x86-64-v2. Intel Core i3 (2C/4T, 2010 or newer), Intel Processor N200/N100 (4C/4T) or AMD FX-4300 / Ryzen 3 equivalent. Core 2, Phenom II and older cannot boot it. Examples: Intel Core i3-6100, Intel Processor N200, AMD FX-4300.<br>**Recommended:** 6-core Ryzen 5 3600 or Intel Core i5-10400 class or newer. | **Minimum:** x86-64-v2. Intel Core i3 (2C/4T, 2010 or newer), Intel Processor N200/N100 (4C/4T) or AMD FX-4300 / Ryzen 3 equivalent. Core 2, Phenom II and older cannot boot it. The Xfce image is the one to pick for a 4 GB machine or a low-power N-series chip. Examples: Intel Core i3-6100, Intel Processor N200, AMD FX-4300.<br>**Recommended:** 4-core Intel Core i5-8250U or AMD Ryzen 3 2200G class or newer. |
| **Memory** | **Minimum:** 8 GB. Bazzite's baseline for the Plasma image.<br>**Recommended:** 16 GB or more for gaming, browsers and multitasking. | **Minimum:** 4 GB. Shared low-memory profile; 8 GB is the practical floor for gaming and many tabs.<br>**Recommended:** 8 GB or more. |
| **Graphics API** | **Minimum:** Vulkan 1.3+. Intel graphics older than Skylake do not meet this; use Xfce.<br>**Recommended:** A modern discrete or integrated GPU with a current Mesa or vendor driver. | **Minimum:** OpenGL on X11 for the desktop. Vulkan 1.2 on Kepler with the 470 driver. Vulkan 1.3 for modern Proton, DXVK 2.x and VKD3D-Proton.<br>**Recommended:** A card with Vulkan 1.3 for modern games. |
| **AMD GPU** | **Minimum:** GCN 1/2 (HD 7000, R9 200/300) or newer with `amdgpu` and a current RADV; Polaris (RX 460/560) and Vega are the practical baseline. Pre-GCN is OpenGL only.<br>**Recommended:** RX 5000 series, RDNA or newer. | **Minimum:** Any working Mesa driver for the desktop. Vulkan 1.3 works on GCN 1/2 or newer with `amdgpu` and a current RADV; Polaris (RX 460/560) and newer is the safer baseline. Pre-GCN is OpenGL only.<br>**Recommended:** RX 5000 series, RDNA or newer. |
| **Intel GPU** | **Minimum:** HD 520, UHD 620/630 or newer when Mesa ANV exposes Vulkan 1.3. Broadwell and older cannot meet Vulkan 1.3.<br>**Recommended:** Iris Xe or Arc. | **Minimum:** Any working Mesa driver for the desktop. Vulkan 1.3 needs Skylake or newer; Broadwell and older cannot meet it.<br>**Recommended:** Iris Xe or newer. |
| **NVIDIA GPU** | **Minimum:** Nouveau on the generic image: fine for the desktop and light games, slow for 3D. For proprietary 3D use a matching NVIDIA Bazzite image; Maxwell (GTX 750) or newer is the floor.<br>**Recommended:** Pascal (GTX 1060) or newer for proprietary 3D, on the matching image; Turing (GTX 16 / RTX 20) or newer is the comfortable tier. | **Minimum:** Kepler (GTX 780 and similar) on the included 470 legacy driver. Maxwell through Turing also work there.<br>**Recommended:** Kepler on the 470 driver, or a Vulkan 1.3 card on the matching modern NVIDIA image. |
| **Storage** | **Minimum:** 50 GB free on an internal SSD, GPT partitioning.<br>**Recommended:** 120 GB or more on an SSD, plus space for games and optional apps. | **Minimum:** 50 GB free on an internal SSD or eMMC, GPT partitioning.<br>**Recommended:** 120 GB or more. |
| **Firmware** | **Minimum:** UEFI; legacy BIOS/CSM is unsupported.<br>**Recommended:** UEFI with Secure Boot if you want it. | **Minimum:** UEFI; legacy BIOS/CSM is unsupported.<br>**Recommended:** UEFI with Secure Boot if you want it. |
| **Network** | **Minimum:** Internet access for installation, updates and optional app downloads.<br>**Recommended:** Stable broadband. | **Minimum:** Internet access for installation, updates and optional app downloads.<br>**Recommended:** Stable broadband. |

### What makes the Xfce 4 GB profile work

Both images ship the same low-memory profile, but the 4 GB floor is specific to Xfce. Plasma keeps Bazzite's 8 GB minimum. The 4 GB floor comes from the tuning below, not from a finished hardware pass; 8 GB is still the safer choice for gaming.

- **ZRAM and reclaim are tuned for 4 GB:** ZRAM is sized to physical RAM, up to 16 GiB, and uses zstd for tighter compression. The boot profile starts with `vm.swappiness=150`, `vm.page-cluster=0`, a 32 MiB free-page reserve, earlier watermark wakeups and smaller dirty-page writeback; Cortex adjusts swappiness when it applies a power mode.
- **Baloo indexing is off by default.** Tags and ratings still work. The real KDE 6 user units (`kde-baloo.service` and `kde-baloo-idle-monitor.service`) are masked, so an existing profile with indexing enabled cannot start the indexer. To use file search, unmask both units (`systemctl --user unmask kde-baloo.service kde-baloo-idle-monitor.service`) and turn indexing on; if you do, it stays filename-only, skips archives, caps the indexer at 192 MB of soft memory, and runs at a lower CPU and I/O priority.
- **KSM deduplicates identical pages.** `ksmd` runs at a low scan rate and merges zero and identical anonymous pages for processes that opted in: the login manager's session tree (`plasmalogin.service`, so the Xfce desktop and its apps), systemd user services, and the Waydroid container. KSM uses one system-wide pool, so only those opted-in processes are eligible; other system services are not scanned.
- **Waydroid memory guard.** If you use Waydroid, the Android container gets real LXC cgroup limits on its own cgroup (`lxc.payload.waydroid`): a soft limit of 25% of physical RAM, capped at 2 GiB, and a hard limit of 50%, capped at 4 GiB. Android is reclaimed and throttled at the soft limit before it crowds the desktop; the hard limit is a backstop for a runaway container. A helper rewrites `/var/lib/waydroid/lxc/waydroid/config_raptor_memory` at every container start and keeps its `lxc.include` line in the Waydroid config. To give Android more memory, raise or remove those limits (or remove the drop-in, the include line and the file).
- **No duplicate background services or autostarts.** `tuned` is removed so `power-profiles-daemon` alone controls CPU policy, and `uupd.timer` and `dnf-makecache.timer` are masked so nothing updates or refreshes metadata in the background. Running `uupd` or Raptor Update Manager by hand still works. KDE Connect, KUnifiedPush, Baloo and Input Remapper autostart are hidden and their user units are masked; Akonadi's control unit is masked because no PIM apps ship in the base, and Input Remapper's daemon stays off until you enable it. The Baloo indexer stays off. Bazzite's Steam and Bazzite Portal autostart files are removed from the user skeleton, and a one-time cleanup removes the stock copies from existing profiles; Steam starts only when you open it.
- **Browsers and chat clients get low-memory defaults:** Firefox uses 2 content processes, 1 web-isolated process, a 32 MB memory cache and tab unloading; Discord, Vesktop and Equibop get a renderer-process limit on machines with 8 GB or less. Values you set yourself are left alone.
- **Heavy optional apps are not in the base.** Krita, VLC, Thunderbird and the rest live in the app picker, and nothing is preselected, so a 4 GB install is not carrying software you did not choose. System Wine, Winetricks and cabextract are included because Raptor Wine depends on them.
- **`systemd-oomd` stays off.** The service, its socket and its D-Bus alias are masked, and Fedora's `systemd-oomd-defaults` kill policy is removed when present, so only the kernel OOM killer remains as the last resort. Cortex can reclaim memory when you run One-Click Boost or enable the scheduled cleanup, but nothing kills processes early just for using RAM.

#### Manual check on a real Xfce login

The automated checks use fake cgroups, so run this once on real Xfce hardware with systemd-logind:

1. Update, then log out and back in so the `session-.scope.d` drop-in applies. Check that `systemctl show "session-$XDG_SESSION_ID.scope" -p Delegate` prints `Delegate=memory`, `getfattr -n user.delegate "/sys/fs/cgroup/user.slice/user-$(id -u).slice/session-$XDG_SESSION_ID.scope"` prints `user.delegate="1"` (or `systemd-cgls` shows `user.delegate: 1`), and `systemctl is-active raptor-resource-guard-helper.socket` prints `active`.
2. Open a browser or chat app from the Xfce menu. Lower `MemAvailable` in `/proc/meminfo` below the tier threshold (for the 4 GB low tier, 12% of RAM, about 480 MiB), then run `systemctl --user start raptor-resource-guard.service`.
3. Read `$XDG_RUNTIME_DIR/raptor-resource-guard.state`. The `session-N.scope/raptor-guard/apps` entry must show `reclaimed: true` with `reclaim_bytes` above zero. If the helper had to page out app memory that was charged before the split, `freed_bytes` must be above zero; it is the measured resident-memory drop, so it can be smaller than `advised_bytes` (the `process_madvise` range length). If pages stay resident, `freed_bytes` is `0`; the entry then shows `reclaimed: false` and `reclaim_bytes: 0` only when the apps group has nothing to reclaim either. `session-N.scope/raptor-guard/keep/cgroup.procs` must still hold the desktop, and the `keep` and top-level session `memory.reclaim` files must stay empty.
4. Start Steam and a game, and find the game scope with `systemctl --user list-units --type=scope 'app-steam-app*.scope'`. It sits under `user@$(id -u).service/app.slice` (or a game slice), outside `session-$XDG_SESSION_ID.scope`. Run `systemctl --user start raptor-resource-guard.service` again while memory is low. `protected_scopes` in the state file must list the game scope with `reason: "steam-game"` and `scopes` must not list it; the scope directory must have no `raptor-guard` child and keep the same `cgroup.procs`. Any Steam client scope under `user@$(id -u).service/app.slice` (for example `app-steam-<pid>.scope` or `app-steam-<uuid>.scope`), and the browser or chat apps, must still show `reclaimed: true` with `reclaim_bytes` above zero. A Flatpak Steam game scope (`app-flatpak-com.valvesoftware.Steam-*.scope` with no Steam process) must also be under `protected_scopes`.
5. Watch for the "Memory Shortage Avoided" notification while memory stays low. It appears when a user scope becomes `Result=oom-kill`, which means the kernel OOM killer killed a process. It must not appear after the guard frees memory. If it still happens, record `journalctl -k -b | grep -iE 'out of memory|killed process'`, `systemctl --user show "<scope-from-the-notification>" -p Result -p ControlGroup`, `systemctl --user status raptor-resource-guard.timer`, and `$XDG_RUNTIME_DIR/raptor-resource-guard.state`. If the notification names a Steam game scope, check that the scope is under `protected_scopes` and not under `scopes`, and read `memory.peak` and `memory.events` in its cgroup. The guard never reclaims a game scope, so a game that needs more memory than RAM plus ZRAM can still be killed by the kernel.

These are desktop minimums. Plasma still needs a Vulkan 1.3 GPU; an older i3 with Broadwell or older integrated graphics should use the Xfce image, which runs the desktop on OpenGL. The N200's UHD graphics meets Vulkan 1.3, so either desktop can start on it; at 4 GB use Xfce, which does less work per frame. The journal cap, slow-disk service timeouts and the rest of the general tuning are under [Memory & Low-RAM Tuning](#memory--low-ram-tuning).

Bazzite's legacy proprietary driver covers Pascal, Maxwell and Volta, and its modern open driver covers Turing and newer. Raptor has to be built or rebased on the matching NVIDIA base image; the generic base does not include every NVIDIA driver. The Xfce image installs the 470 driver itself.

Kepler cards stop at Vulkan 1.2. Modern Proton, DXVK 2.x and VKD3D-Proton need Vulkan 1.3, so they do not run on Kepler. Native Linux and OpenGL games, older Proton with DXVK 1.10, and Wine through OpenGL do run. The 470 driver needs X11, and Plasma 6.8 no longer ships an X11 session, which is why the 470 driver lives on the Xfce image. On the Plasma image Kepler cards use Nouveau, which handles the desktop and light games but is slow for 3D because it cannot reclock.

Raptor OS (Xfce) uses Xfce on X11 instead of Plasma on Wayland. It ships Thunar, the Xfce terminal, Mousepad and Ristretto instead of the KDE apps, and it does not include the Plasma-only Raptor HUD shell. Every shared Raptor app carries over: Cortex, Wallpaper, Update Manager, Tasks, Cheatsheet and Music, plus Raptor Wine and Raptor Proton. The Wine and Proton right-click entries run from Thunar instead of Dolphin, and both menu entries join the Raptor OS category. The battery and AC defaults, the GameMode compositor toggle, the window behaviour, the RaptorOS-GTK theme and the Raptor OS menu category also carry over. GNOME Disks replaces KDE Partition Manager. The Wallpaper app sets the Xfce backdrop through xfconf, and the lock-screen button works.

Raptor is x86-64 only, so ARM Chromebooks are unsupported. Bazzite's gaming baseline is a quad-core 2 GHz CPU and 8 GB RAM, and the Plasma image keeps that 8 GB minimum. The Xfce image lowers the memory floor to 4 GB while keeping the same i3-class x86-64-v2 CPU floor, with the tuning above. Gaming at 4 GB is not promised; 8 GB remains the practical floor for modern games. Compatible x86-64 Chromebooks still need UEFI, a supported Wi-Fi device and Vulkan 1.3 graphics. Support is model-specific and not guaranteed, and Vulkan support alone does not mean games will run well.

The Xfce image starts with its compositor off and ships `xfce4-taskmanager` and `xfce4-screenshooter`; the Bluetooth headset fix also applies there.

### What to expect on 4 GB and low-power CPUs

Raptor is built for 4 GB and a low-power CPU on the Xfce image; that is the floor, not a promise of Windows-beating speed. On an Intel Processor N200 (4 cores, 6 W) or an older 2-core i3 with 4 GB, expect:

- **Desktop and the Raptor apps:** Xfce, Thunar, Raptor Tasks, Music, Wallpaper, Cheatsheet and Cortex run normally. The desktop is the light part.
- **Browsing:** one browser with a few tabs is comfortable. Many heavy tabs or a second browser will push into ZRAM and slow down. Firefox already starts with the low-memory values above.
- **Gaming:** native Linux and light games work. Modern 3D games through Proton want more RAM and a stronger GPU; 8 GB is the practical floor there.
- **Replacing Windows:** Raptor can replace Windows for browsing, files, media, office and most Steam games. Check the two things that still stop a full switch before you erase Windows: your games' anti-cheat support, and any Windows-only program you cannot replace. Test on a spare disk or in a VM first.
- **What is not measured yet:** boot time, idle memory use and frame rates on an N200, an i3 or 4 GB have not been benchmarked on real hardware. Treat the numbers in the table as requirements, not results.

Hardware baseline follows [Bazzite's published gaming requirements](https://docs.bazzite.gg/Gaming/Hardware_compatibility_for_gaming/) and [GPU support notes](https://docs.bazzite.gg/General/FAQ/). The GPU examples are API floors, not promises about frame rates: see Intel's [Vulkan support matrix](https://www.intel.com/content/www/us/en/support/articles/000005524/graphics.html), AMD's [Vulkan 1.3 compatibility notes](https://www.amd.com/en/resources/support-articles/release-notes/RN-RAD-WIN-22-1-2-VULKAN-1-3.html), the [Mesa RADV hardware/API matrix](https://docs.mesa3d.org/drivers/radv.html), and NVIDIA's [Vulkan driver support](https://developer.nvidia.com/vulkan-driver).

---

## Desktop customization

Raptor OS includes an optional **Raptor Flight Deck** panel preset for KDE Plasma 6. Right-click the desktop, choose **Add Panel**, then select **Raptor Flight Deck**. It builds a compact bottom panel with the launcher, workspace switcher, running apps, system tray and clock. It doesn't replace or remove your current panel, so remove the old one yourself once you're happy with the new layout.

Raptor Wallpaper can set the desktop and lock-screen image separately.

## Installation

**Official downloads:** [Raptor OS on Internet Archive](https://archive.org/details/raptor-os_202605). Use an ISO only when the release page lists it with its matching SHA-256 checksum. The image and ISO builds are separate; build artifacts are not stable release downloads. Each download is one single ISO file. Everything the installer needs is inside it: the system image, the Raptor kickstart and the script for installing without a USB drive. The USB installer preselects the clear-and-autopart layout on the chosen disk and still lets you change the disk and partitioning method. The no-USB script reuses the same kickstart because it must erase the disk that holds the ISO.

Write the ISO to a USB drive with one of these:

- **[Rufus](https://rufus.ie/en/)**: select **DD image mode** + **GPT** partition scheme
- **[Ventoy](https://www.ventoy.net)**: copy the ISO to the Ventoy drive, boot it and select the ISO
- **[Fedora Media Writer](https://github.com/FedoraQt/MediaWriter)**: write the ISO to a USB drive
- **`dd`** on Linux: replace `/dev/sdX` with the USB drive; this erases the drive:
  ```bash
  sudo dd if=raptor-os-home-edition.iso of=/dev/sdX bs=4M status=progress oflag=sync
  ```

Then boot the USB drive. The boot menu offers **Install Raptor OS Home Edition**; choose it and continue in the installer. It asks for the target disk and erases that disk. Choose the internal disk. Do not choose the USB stick that holds the ISO.

A virtual DVD in a virtual machine works too. Give the VM the memory listed for that image (4 GB for Xfce, 8 GB for Plasma) and a virtual disk of at least 50 GB. GNOME Boxes and most VM tools create a growable qcow2 disk: it uses host space only as the guest writes data, not the full size up front. The installer reads the image directly from the ISO and does not copy an optical disc into RAM.

### Install without a USB drive

Put the ISO on the disk you want to replace, open the ISO with your file manager, and run `install-raptor.sh` from the top of the ISO. The script asks for your password, adds a one-time GRUB entry and asks you to type `ERASE`.

```bash
# From the mounted ISO: the script finds the ISO file itself.
sudo bash /run/media/$USER/RAPTOR_OS/install-raptor.sh

# Or copy install-raptor.sh out and pass the ISO path.
sudo bash install-raptor.sh /path/to/raptor-os-home-edition.iso
# Pick the folder for the ISO copy yourself:
sudo bash install-raptor.sh /path/to/raptor-os-home-edition.iso /boot
```

Reboot and choose **Install Raptor OS (from ISO file)**. The installer copies the ISO into RAM before it erases the disk, so it can overwrite the running system on one SATA, NVMe or USB disk.

GRUB must be able to read the ISO. If the ISO sits on an LVM, RAID or LUKS partition, the script copies it to a plain ext4, btrfs, xfs or fat partition that GRUB can read, and it picks `/boot` when that has room. This path needs about the ISO size plus 1 GB of RAM, and room for a second copy of the ISO. The ISO file and everything else on the target disk are erased.

### Rebase from Bazzite (no reinstall)

```bash
# Step 1, unverified image to start the transition
rpm-ostree rebase ostree-unverified-registry:ghcr.io/cerberus9-dev/raptor-os:latest
systemctl reboot

# Step 2, switch to the signed image
rpm-ostree rebase ostree-image-signed:docker://ghcr.io/cerberus9-dev/raptor-os:latest
systemctl reboot
```

> **Already on Raptor OS?** Open **Raptor Update Manager** and choose **Update & Reboot** to update the system image and Flatpaks.

---

## First Boot

A one-time **Welcome to Raptor OS Home** dialog comes before the browser, chat-client and optional-app choices:

1. **Browser choice**: no browser ships in the image; Raptor keeps the default *minimal*. Choose Firefox, Brave, Zen Browser, Floorp, Waterfox, Chromium, Chrome, or Edge (each a one-time Flathub download, Firefox pre-selected). There's a network check, a progress bar, and a retry prompt if it fails. "Skip, No Browser" installs nothing and forces no default.
2. **Chat client choice**: official Discord, Vesktop (Vencord), Equibop (Equicord), or GoofCord. None is pre-installed. "Skip, Install Neither" is always there.
3. **App picker**: around 140 optional entries across 17 categories: communication, productivity, privacy, creative work, media, gaming, emulation, education, development, accessibility and system utilities. Nothing is pre-selected. Reopen **Raptor App Picker** via the menu to install more later. "Skip, Install Nothing" is always there.

---

## What's Included

### Pre-installed (always present)

| Category | Apps |
|---|---|
| **Gaming** | ProtonUp-Qt, Steam (from the Bazzite base), Wine, Winetricks and cabextract |
| **Media** | mpv (lightweight playback) |
| **System** | htop, KDE Partition Manager, Plasma System Monitor, Gwenview, KCalc, Fastfetch, p7zip, Raptor Ark |
| **Raptor Apps** | Raptor Cortex, Raptor Wallpaper, Raptor Update Manager, Raptor Tasks, Raptor Music, **Raptor Wine**, **Raptor Proton** and **Raptor Proton Tools**: grouped under their own **Raptor OS** category in the app menu on both Plasma and Xfce, each with its own Raptor icon |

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
| **Graphics** | GIMP, Krita, Inkscape, Darktable, digiKam, Blender, Pinta, Drawing |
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

Cortex has six tabs: Overview, Graphics, Games, Optimize, Storage and Settings, each with its own symbolic icon. Graphics holds the live power mode, GPU temperature, model, load, clock and VRAM next to the performance profiles; Overview keeps the read-only fan sensors beside the CPU temperature. The battery icon's power profile syncs to both Overview and Graphics, including through D-Bus when `powerprofilesctl` is unavailable. If the driver doesn't expose a reading, it's left out rather than made up. Fan control stays with the firmware. Memory compression is ZRAM, sized conservatively.

**Power and memory**

It's a GTK4/Adwaita app with Power Saving, Balanced and Performance modes. **power-profiles-daemon owns the CPU side**: governor, boost, EPP, frequency and firmware power policy, which is what keeps KDE's battery slider working. Cortex only does device-level tuning of its own, like PCIe or NVMe where the hardware supports it, and says so when something fails instead of pretending it worked. Power Saving also suspends idle audio codecs, stops background huge-page and proactive compaction, and reclaims unused cache sooner without disabling features.

**Battery care (Charger Bypass).** On laptops that expose charge control, Raptor charges the battery to 100%, then stops charging and runs from the charger instead of cycling the battery. It uses the kernel `charge_behaviour` bypass where available (stops charging when full, resumes at 95% or below), the laptop's percentage charge threshold (end threshold 99% when full and 100% again at 95% or below, with a 95% start threshold where available), or a fixed Lenovo conservation mode, Acer battery health mode or Samsung battery life extender. Those modes normally stop at a lower limit (often 60% or 80%), so Raptor turns the mode on only at 100% and off again at 95% or below: the battery still charges to 100%, then charging stops and the laptop runs from the charger. If the laptop's firmware drains the battery while the mode is on, the 60-second check turns the mode off again at 95%, so the battery still does not sit at 60% or 80%. It is on by default: `raptor-charge-limiter.service` applies it at start-up and `raptor-charge-limiter.timer` re-applies it every 60 seconds, which also covers resume and reconnecting the charger. The switch in Cortex's Battery Care section turns it off (normal charging) or on; it reads **Charger Bypass**, or the name of the fixed battery-care mode. Some laptops do not expose charge control to Linux.

- **Live stats.** RAM, swap, ZRAM, CPU boost, temperature (colour-coded), frequency, memory and swap state, and how long since the last optimisation.
- **Optimize Memory Now.** Bounded reclaim that reacts to pressure. It doesn't throw away useful file or game cache.
- **Quick Actions.** One-Click Boost (Performance profile, the supported GPU profile, optional indexer pause, pressure-aware reclaim), Restore Desktop, Clear Shader Cache.
- **Persistent settings.** Apply the saved mode on every boot, switch to Performance for games launched from the Game Library, and go back when they exit.
- **Scheduled cleanup.** Off by default. Pressure-aware reclaim on a timer you set, anywhere from 5 to 120 minutes.
- **Game Mode.** Pauses optional file indexers, thumbnail work and KDE crash reporting while a game runs. Audio, networking, Bluetooth, package management, storage maintenance and your own apps keep running, and everything resumes when the game exits.

## GPU profiles

GPU profile selection lives in **Raptor Cortex → Graphics**. The choices are Auto Detect, Balanced, Max Performance, Extreme and Power Saving. Picking one applies it immediately and saves it for the next boot.

## Raptor Tasks

A GTK4/Libadwaita task manager with two views. The board shows each list as a column with cards and an inline **New card** box for quick adding, plus a **New list** column. The list view shows all matching tasks in one scrollable list. Each task has a list, priority, optional due date, tags and notes. Search looks in task text, notes, tags and list names, and the toolbar filters by list and status and sorts by smart order, date, priority or title. Tasks can be moved to another list, edited, duplicated, completed, reopened and deleted with Undo. **Clear completed** and list rename, reorder and delete are available from the menus, and a **Manage lists** dialog adds, renames and deletes lists from either view.

Keyboard shortcuts: Ctrl+N adds a task, Ctrl+F searches, Ctrl+1 opens the board and Ctrl+2 opens the list. Data stays in `~/.config/raptor-tasks.json`. Existing task files load as before, and old tasks get the new fields with safe defaults. A damaged entry is skipped with a note instead of wiping the list, saves are atomic, and an unreadable file is kept for recovery rather than thrown away.

## Raptor Wallpaper

A picker with a thumbnail grid. Select an image to apply it. The gallery has five Raptor wallpapers plus anything in your Pictures folder, with Fill, Fit, Stretch, Center and Tile modes. **Whole artwork** is the default and always uses Fit on the prepared frame so the full painting or photo, including edge text, is visible instead of being centre-cropped. The lock screen uses the same prepared image and is written directly to `kscreenlockerrc` (plugin, Image, PreviewImage and FillMode), then the locker is asked to reload. Right-click any image in Dolphin → **Set as Raptor Wallpaper** applies it without opening a window. You can also add the Raptor Wallpaper widget from **Add Widgets** and right-click the desktop to open the picker, jump to the next wallpaper or pick a random one. Settings are saved atomically, damaged preferences are kept for recovery, and an unreadable folder no longer stops the rest of the gallery from loading.

## Raptor Music

Raptor Music uses a provider-neutral `UnifiedTrack` model for online discovery state, persistent provider records and queue resolution. Slint gets lightweight display rows from those records, and the queue resolves IDs back through the model before handing a source to the audio engine. The playback engine owns the CPAL output stream, a small bounded buffer, and all playback state; the UI only reads state and sends commands.

Raptor Music searches Spotify, YouTube, SoundCloud, Audius, and Bandcamp from one search bar and mixes the results together, so tiny artists, mid-size indie acts, and the big names show up side by side. Results cover tracks and each provider's available artists, albums, and playlists; metadata-only rows stay clearly separate from playable tracks. The same song from two places collapses into one row, preferring the copy that plays natively. The first page appears as soon as providers answer, and later pages load in the background within a bounded catalog size. Stale searches are cancelled, a shared page cache merges duplicate requests, and a slow or failing provider never hides another provider's results. No ads, no tracking. Searches, artwork and stream metadata go to the providers you search; Raptor does not send listening history to a server of its own.

Spotify works without a developer app: search uses the same public session the web player hands out to logged-out visitors, and signing in uses the web player's own public client, so your library and playlists sync without registering anything. Tokens stay in the operating-system credential store. Imported Spotify playlists become local playlists whose entries keep their provider IDs and play through the same YouTube audio match as a search result. YouTube is keyless too, through yt-dlp, no API key to set up, and audio comes straight from the video. YouTube Music signs in inside Raptor Music, imports playlists and liked songs as an Imported profile, creates playable local playlists from them, and hands the same private session to yt-dlp for search and playback. Connecting YouTube imports your YouTube playlists as playable video tracks; it opens your browser for the Google sign-in and needs a Google OAuth desktop client in `RAPTOR_GOOGLE_CLIENT_ID` and, for installed-app clients, `RAPTOR_GOOGLE_CLIENT_SECRET`. Set both in the environment that launches Raptor Music. Enable the YouTube Data API for that project and add your account as a test user while its consent screen is in Testing. Local files show their embedded ID3, FLAC or MP4 cover art, or a `cover.jpg` / `folder.png` beside the track. SoundCloud uses its public API, and its albums, playlists, and artist profiles load their available public tracks inside the app. Bandcamp search uses the public autocomplete endpoint served by Bandcamp's website. That endpoint is undocumented and can change; Bandcamp albums open as playable track lists, and playback resolves the public track page and plays it through the local audio engine, without extracting protected media URLs or bypassing provider restrictions. Audius albums, playlists, and artist profiles open inside the app, and Audius seeds use related tracks for radio. Spotify album, playlist, and artist rows are metadata only and say so inside the app instead of claiming audio is available. YouTube and SoundCloud playback use yt-dlp and show a clear error when YouTube asks for sign-in. SoundCloud tracks that expose only encrypted streams are marked as metadata-only, so a playable copy of the same song from another provider can replace them when results merge.

A first track starts from an HTTP range stream so playback can begin after a small probe. When the host rejects range streaming, or a track needs remuxing, Raptor Music downloads the complete audio to a temporary file on disk (in 64 KiB chunks for a plain HTTPS download) and decodes from that file. Both paths keep application memory small instead of holding a full-track byte vector in RAM. Audius remains available as an independent catalogue source. MusicBrainz, Apple Music and Jamendo are not playable catalogues: their provider code has been removed, MusicBrainz was metadata-only, and the other two required developer credentials the app cannot ship. TIDAL is gone for the same reason. Raptor Music does not bypass subscriptions, ads, DRM or playback restrictions. The database is stored under `$XDG_DATA_HOME/raptor-music/` or `~/.local/share/raptor-music/`.

## Release pipeline (maintainers)

The **Build Raptor OS** job publishes both signed OCI images from one matrix run, Plasma (`raptor-os`) and Xfce (`raptor-os-xfce`), for existing installations and Raptor Update Manager. It does not create an installer ISO.

The separate **Build Raptor OS ISOs** build produces both installer ISOs from those published images in one run, with the Plasma and Xfce jobs running in parallel: `raptor-os-home-edition.iso` for Plasma and `raptor-os-xfce-edition.iso` for Xfce. Each ISO is a full installer with the image embedded as an unpacked OCI image layout, built from Fedora 45's netinst with mkksiso, so the installer does not pull the OS payload. Each ISO is uploaded as its own workflow artifact under `raptor-os-plasma-iso-<run>` and `raptor-os-xfce-iso-<run>`, and its SHA-256 is recorded in the run summary. Download the artifact you want, unzip it, and flash the ISO or run the helper. The USB installer preselects the clear-and-autopart layout on the chosen disk and still lets you change the disk and partitioning method. The no-USB helper writes a copy of the same kickstart because it must erase the disk that holds the ISO. The installed system records the mutable `:latest` tag as its update target, so updates keep arriving through Raptor Update Manager. Publish the ISOs and checksums to the Internet Archive release page before treating them as public releases.

## Discord alternatives

The first-boot chooser offers the official Discord client, Vesktop, Equibop and GoofCord as optional downloads. Equibop is the Equicord-based client, on Flathub as `org.equicord.equibop`. GoofCord is a community client with privacy-focused defaults and plugin/theme support.

[Meowcord](https://github.com/meowcorded/meowcord) is listed as an alternative too, but it's **not a desktop Discord client**. It's a self-hosted, federated Discord-like service, and its maintainers call it very early alpha. It needs hosting and a server instance, so Raptor doesn't pretend it's something you can install from the first-boot list. You can try or self-host it separately.


---

## Performance

### GPU
- **Auto GPU detection** at boot handles AMD, NVIDIA, Intel and hybrid setups and sets the supported environment and driver options. CPU power policy is power-profiles-daemon's job.
- **Cortex telemetry** reports GPU model, utilisation, clock, VRAM and whatever fan sensors exist. Fan readings are read-only; Cortex doesn't write fan speeds or overclock anything.
- **Shader compilation** depends on the driver, the GPU and the Mesa version, so I don't claim a fixed improvement.
- **Mesa GL threading** is on for Wine and Proton where it's supported. Native apps keep the driver defaults, because forcing it everywhere caused compatibility problems.
- **`WINE_FULLSCREEN_FSR` and `DXVK_ASYNC` are not set globally.** Both caused flickering in OpenGL games (Project Zomboid). Set them per game in Steam's launch options instead.

### Wine & Windows Apps

System Wine is part of the base image: the `wine` package brings Wine Mono and both Gecko runtimes, plus Winetricks and cabextract. Raptor Wine uses that system Wine and does not download Flatpak Wine, layer packages with `rpm-ostree` or block system updates. If the Wine packages are missing, `raptor-wine-install` (or the **Repair Wine** button in Raptor Proton Tools) restores them with live progress; ordinary launchers only check and explain what is missing.

- **Normal Wine is the default.** `wine program.exe`, `winecfg`, `wineboot`, `wineserver` and `winetricks` behave as you'd expect, and `~/.wine` is still the prefix. There's no mandatory profile manager, wizard, storefront setup or custom prefix. Raptor Wine, Raptor Proton and Raptor Proton Tools have their own matched icons.
- **Simple desktop integration.** Opening a Windows executable can launch it with Wine, MSI installers go to `wine msiexec /i`, and the file manager's context menu has **Run with Raptor Wine** and **Run with Raptor Proton**: Dolphin on Plasma, Thunar on Xfce. Both menu entries are in the **Raptor OS** category.
- **Optional Proton for games.** **Run with Raptor Proton** uses UMU to launch a Windows executable with Proton, its game patches and DXVK/VKD3D in the Steam Linux Runtime. You don't need the Steam client. UMU may download its runtime and Proton pieces on first use. If `umu-run` is missing, install **Protontricks & UMU** from the Raptor App Picker. MSI installers stay on the Wine path; the Proton helper is for game executables.
- **Raptor Proton Tools.** Lists Steam/Proton prefixes by game name and UMU prefixes in one window. Search and filter by prefix type, run an app directly from its prefix or add it as a one-click tool, rename or remove tools, and open the C: drive, program folder or logs folder. `raptor-proton-tools --run SLUG` also starts a saved tool from a terminal.
- **Keep the layers apart.** Desktop applications stay on Wine unless you pick Proton for something that benefits from it. Existing Wine commands and your own `WINEPREFIX` values keep working.
- **What's included.** Wine, Wine Mono, Gecko, Winetricks and cabextract cover the common dependencies. No global DLL overrides, no forced esync or fsync.
- **Compatibility is per program.** Anti-cheat, DRM, kernel drivers, unsupported APIs and plain old app bugs can still stop something from running. Raptor doesn't promise universal Windows compatibility.

### File Manager (Dolphin)
- **Dolphin is the default**, not Nautilus (which is removed). Folders and image types are bound through `/etc/xdg/mimeapps.list`, with a skel copy and a login migration for existing accounts.
- **Archive safeguards.** Dolphin's information-panel extraction and Baloo's content reads are disabled for archives, and Ark's expensive Compress/Extract plugins are removed because they caused selection and context-menu stalls. Raptor replaces them with small KIO service menus for **Extract Here**, **Extract To** and **Create Archive** that call Raptor Ark's stable command interface. **Create Archive** opens Ark's add dialog to ask for the archive name and format instead of failing with the `--autofilename` error. Double-clicking an archive opens Raptor Ark, the Raptor-modified archive manager entry point around the installed Ark engine, with its own Raptor Ark icon; the image ships Ark, 7-Zip and Info-ZIP `unzip`, and common archive MIME aliases point at Raptor Ark so they don't loop through an external handler. Drag-and-drop extraction stays off. None of this claims to fix every upstream Ark or Dolphin freeze.
- **Thumbnails for images and folders only.** Video, audio and document thumbnails could stall selection on big media folders, so they're off.
- **Archive MIME defaults point at Raptor Ark.** Common ZIP, TAR, 7z and RAR files open in Raptor Ark on a double-click, and ZIP aliases are set explicitly to avoid Dolphin's open-as-folder bug.

### CPU & Power
- **power-profiles-daemon** owns the governor, boost, EPP, frequency limits and supported firmware profiles. KDE Powerdevil and Cortex both use that interface, so the battery slider stays authoritative.
- **Cortex device tuning** stays on independent controls such as PCIe and NVMe power settings. Unsupported hardware isn't touched.
- **GameMode** starts faster with a one-second client check, nice -5 game priority, low-latency scheduling, physical-core pinning, a temporary Performance power and GPU profile, and a hook that restores the previous profile on exit without heavy memory operations at launch.

### Memory & Low-RAM Tuning
- **ZRAM**: enabled for compressed swap in memory, sized to physical RAM up to 16 GiB, and using zstd. Capacity and compression behavior are controlled by the image's zram-generator configuration; actual results depend on available RAM, workload, and CPU speed.
- **KSM deduplicates identical pages**: `ksmd` is enabled at boot with zero-page merging and a low scan rate (`pages_to_scan=100`, `sleep_millisecs=50`, about 40% of the kernel default). `MemoryKSM=yes` drop-ins opt in the systemd user manager, the login manager's session tree (`plasmalogin.service`) and the Waydroid container, so Xfce/Plasma apps, Firefox, Electron apps and Android can share identical anonymous pages. KSM has one system-wide pool; only opted-in processes are scanned and other system services are not marked mergeable.
- **Waydroid memory guard**: the Android container gets real LXC cgroup limits on its own cgroup (`lxc.payload.waydroid`): a soft limit of 25% of physical RAM, capped at 2 GiB, and a hard limit of 50%, capped at 4 GiB. Normal pressure hits the soft limit, which reclaims and throttles Android before it crowds the desktop; the hard limit is a backstop for a runaway container. `waydroid-memory-guard` rewrites `/var/lib/waydroid/lxc/waydroid/config_raptor_memory` at every container start and keeps its `lxc.include` line in the Waydroid config. To give Android more memory, raise or remove those limits (or remove the drop-in, the include line and the file).
- **Leftover background units and autostarts are cut**: `tuned` is removed (and `tuned.service` masked if a dependency keeps it) because `power-profiles-daemon` owns CPU policy. `uupd.timer` and `dnf-makecache.timer` are masked so Raptor Update Manager stays the only update path; the `uupd` command still works when run by hand. KDE Connect, KUnifiedPush, Baloo and Input Remapper autostart files are hidden and their user units are masked so they stay off until you enable or start them. Akonadi's `akonadi_control.service` is masked because no PIM apps ship in the base, and `input-remapper.service` stays off until you run `sudo systemctl unmask input-remapper.service` (and remove its hidden autostart override) if you use controller mapping. Bazzite's hidden Steam autostart and Bazzite Portal autostart are removed from `/etc/skel` for new users, and a one-time per-user cleanup removes the stock copies from existing profiles. Opening Steam or KDE Connect from the menu starts them normally.
- **Plasma compositor defaults are lighter**: KWin's heavy default blur effect is off through the real `blurEnabled=false` key in the `[Plugins]` group of `kwinrc`, with `AnimationDurationFactor=0.25`. On medium/low-RAM and integrated-GPU profiles, background contrast, sliding popups, magic lamp, scale, squash, glide, dim-inactive, fade and translucency effects are off and the compositor is capped at 30 FPS, with animations off entirely on low-RAM systems. New users get this from the staged config; `raptor-plasma-lowmem.service` applies and reloads it once per tier for existing profiles, so later changes in System Settings stay.
- **Kernel reclaim tuned for compressed swap**: boots with `vm.swappiness=150`, `vm.page-cluster=0`, `vm.watermark_boost_factor=0`, `vm.watermark_scale_factor=125`, and smaller dirty-page ratios; Cortex adjusts swappiness when it applies a power mode. This keeps anonymous pages in zram instead of dropping file cache, wakes reclaim earlier, and stops one large write from flooding a slow disk or eMMC. A 32 MiB free-page reserve keeps a little headroom on 4 GB machines. Both images share these settings.
- **Bounded journal**: journald is capped at 200 MB system and 64 MB runtime, so log growth cannot crowd a small SSD or eMMC; old boots are vacuumed automatically.
- **Slow-disk service timeouts**: services get 120 s to start and 30 s to stop. That is enough for a cold start on a spinning disk or a worn eMMC, where systemd's 90 s default could mark a healthy unit failed and tear it down.
- **Baloo**: indexing is off by default, so the file indexer does not compete for RAM or disk on low-memory machines; tags and ratings still work. Masking the real KDE 6 user units (`kde-baloo.service`, `kde-baloo-idle-monitor.service`) stops existing profiles from starting it; `baloofilerc` keeps indexing filename-only and skips archives. The `baloo_file.desktop` autostart entry is hidden on both images, and Xfce stages `baloofilerc` too. To use file search, unmask both units and turn indexing on; the indexer is capped at 192 MB of soft memory via a drop-in on `kde-baloo.service` and runs at a lower CPU and I/O priority.
- **No userspace OOM killer**: `systemd-oomd` is permanently disabled on both images. The service, its socket and its D-Bus alias (`dbus-org.freedesktop.oom1.service`) are masked, the `systemd-oomd-defaults` kill policy package is removed when present, a `00-` preset stops updates from re-enabling it, and slice drop-ins clear any ManagedOOM kill policy. The kernel OOM killer remains the last resort.
- **Game launch-option hints fit the RAM tier**: `/etc/raptor/zomboid-launch-options.txt` and `/etc/raptor/unturned-launch-options.txt` are rewritten at each boot from the detected RAM tier. Project Zomboid gets `-Xmx1536m` on 4 GB machines, `-Xmx3072m` on 8 GB machines and `-Xmx4096m` on machines with more than 8 GB; Unturned gets `-gc.maxreserved 128`, `256` or `512`. The hints are suggestions to paste into Steam; Raptor does not edit Steam launch options. Run `sudo /usr/lib/raptor/game-launch-options` after a RAM change.
- **Cortex One-Click Boost**: applies the Performance power profile, pauses configured optional indexers, and requests bounded memory reclaim only under pressure
- Cortex does not flush all caches, change process OOM scores, or force memory compaction as routine optimization.

### Audio
- **PipeWire runs a 512-sample default quantum** (about 10.7 ms) for the native graph and for `pipewire-pulse`, which Electron and Chromium apps use. Real-time scheduling is on, with a bounded RT budget.
- **ALSA buffering depends on the device.** Built-in outputs use a 512-sample period and USB audio a more conservative 1024-sample period, and USB audio doesn't autosuspend. Resampling uses quality 6 generally, and quality 10 for USB audio.
- **Audio devices suspend after 60 seconds idle** instead of being held awake forever. Bluetooth headsets expose their microphone (a duplex A2DP profile counts too): the card moves to HSP/HFP only while an app records and returns to A2DP afterwards, and the headset profile is no longer remembered across reconnects. Playback codec order is LDAC, AAC, SBC-XQ, then SBC. `raptor-bt-fix` reports the adapter, device and microphone-profile state, and connects a paired headset with the actual BlueZ reason when it fails.
- **PipeWire, pipewire-pulse and WirePlumber restart on failure**, with systemd start limits so they can't crash-loop.

### Network
- **BBR congestion control with the CAKE qdisc**, 128 MB TCP buffers, socket busy-polling and TCP fast open.
- **Your network's DNS wins**, with fast DoT resolvers only as a fallback. The DHCP resolver is always asked first, so school and corporate DNS and captive portals work out of the box; Cloudflare and Quad9 DoT are used only when a network hands out no DNS at all. Pinning Cloudflare as the only resolver broke networks that block `1.1.1.1`.
- **Bounded Wi-Fi recovery.** NetworkManager gets its normal chance to associate. After that a watchdog notices an activation stuck for about three minutes, serialises its attempts, bounds every CLI call, and only power-cycles the radio once it has confirmed a saved network is in range. Driver reloads are left to explicit recovery. After a resume, Wi-Fi is reconnected if it was up shortly before the suspend; if you turned the radio off, it stays off.

### Input
- **Bluetooth recovery.** The resume hook checks the controller and restarts the Bluetooth stack when it doesn't come back, gives it time to answer before escalating, re-applies the adapter name, and re-enumerates the USB device as a last resort. Other USB devices keep the kernel's normal autosuspend policy.
- **Touchpad recovery.** The resume hook rebinds the touchpad driver when it comes back dead.
- **Hardware recovery after suspend** (`raptor-hardware-fixes.sh`) reconnects Wi-Fi and Bluetooth with bounded steps and keeps the mute LEDs in sync with the audio state.

---

## Window management

Raptor OS runs KDE Plasma on Wayland with KWin. Older X11 apps go through XWayland; that's not a separate Xorg session.

- **Window decorations** use the Raptor Aurorae theme, with Minimize, Maximize and Close on the right and the App Menu on the left.
- **Double-clicking the title bar** maximizes the window.
- **Focus** is click-to-focus.
- **Snapping and tiling.** Drag a window to an edge or corner and it takes that half or quarter, and windows snap to each other and to screen edges while you drag.
- **Double-click to open** files and folders, like Windows.
- **Panel.** KDE's panel uses the Raptor Flight Deck theme, and the optional layout is in Plasma's Add Panel menu.

---

## Built With
- [BlueBuild](https://blue-build.org), custom OCI image build system
- [Bazzite](https://bazzite.gg), base image pinned to `stable-45` (Fedora 45, kernel 7.3), with KDE Plasma 6 on Wayland. The major version is pinned instead of the moving `stable` tag so a future Fedora 46 move is a deliberate change. Package steps use BlueBuild's `dnf` module because Fedora 45 images are bootc images, where `rpm-ostree` cannot modify the build container.

## Changelog
See [changelog.md](changelog.md) for the full history.
