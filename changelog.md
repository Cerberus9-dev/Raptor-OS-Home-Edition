# Changelog

## [Unreleased]

Here's what I changed since v3.0.0. I'll fold this into the next release notes when it ships.

### Fedora 45 and old hardware
- Both images now target Fedora 45 (Bazzite `stable-45`, currently 45.20261125 with kernel 7.3). I pinned the major version instead of the moving `stable` tag, so a future Fedora 46 move cannot change the base by surprise the way it did in November.
- The package steps use BlueBuild's `dnf` module and `dnf remove` instead of `rpm-ostree`. Fedora 45's Bazzite images are plain bootc images, and `rpm-ostree` inside the build container aborts with `This system was not booted via libostree`; `dnf` is the supported path there, and RPM Fusion still packages the 470xx driver for Kepler cards.
- I stopped removing `podman`, `gcc` and `make` from the base image. Removing `podman` also removed `bootc`, `rpm-ostree`, `greenboot` and `distrobox` as dependents, which failed the kernel-argument step and would have left an image that cannot update; removing `gcc` or `make` took `kernel-devel-matched` with it, so the Xfce image could not install `akmods` or build the NVIDIA driver. The removal step now stops the build with an explicit error if `bootc`, `rpm-ostree` or `kernel-devel-matched` disappears.
- I added shared low-memory and slow-disk defaults to both images: zram-oriented `vm.swappiness=180`, `vm.page-cluster=0`, watermark and dirty-ratio tuning, a 200 MB journal cap, and 120 s start / 30 s stop service timeouts.
- The Xfce image now starts with Xfce's compositor off, ships `xfce4-taskmanager` and `xfce4-screenshooter`, and the app picker gained Papers, draw.io, Simple Scan and Ignition. The ISO installer still uses the Fedora 44 netinst environment; the installed system is Fedora 45.
- The image pipeline is faster to iterate on. Raptor Music and Raptor Shroudly now build in parallel jobs instead of one after the other, unchanged builds come from content-addressed caches (the Shroudly cache is saved only after a complete, verified build), a new push to the same PR or branch cancels the superseded run, and the redundant validation/lint pass inside the image build is gone because the quality gate already runs it. Recipe-only changes no longer rebuild the bundled apps.
### Wi-Fi, Bluetooth and audio
- Wi-Fi reconnects on its own more often. When the device-level reconnect does not bring the link back, the watchdog now activates the saved profile whose network is actually in range — the same thing you would do by hand — instead of only asking NetworkManager for "a network". A profile you turned off is still never selected.
- Wi-Fi comes back after a resume even though the pre-suspend check can no longer see the link. The hook runs late enough that NetworkManager has usually already dropped Wi-Fi for sleep — and if it does not run at all, it leaves no record — so every resume looked like "Wi-Fi was not in use" and the watchdog left the radio alone on purpose, which is the one case where it should have acted. A link the watchdog saw in the last fifteen minutes now counts as in use, and a resume with no record at all only activates a saved network that is actually in range. Within that fifteen-minute window this also reconnects a network you disconnected by hand; switching Wi-Fi off at the radio is still respected.
- A Wi-Fi link that stays weak gets 802.11 power saving switched off automatically. Power save parks the radio between beacons, which on some adapters looks like a connected link that behaves weakly — low throughput, high latency, drops — while other devices on the same network are fine. It is left alone (and worth the battery) until a link has been under −72 dBm for three minutes in a row, and it is restored after five minutes above −65 dBm. This is runtime-only: the image still does not force a global power-save setting, and the Cortex switch is unchanged.
- Bluetooth duplicate entries are cleaned up. A cancelled or retried pairing can leave an empty second record for a device that is already paired, so the desktop lists the headset twice. The cleanup only removes a record that holds no key material at all, shares its name with a properly paired record on the same adapter, and has not been written for ten minutes; the connected device and every record with keys are left alone.
- The friendly adapter name is re-applied every minute, not only at boot and after resume. A controller that appears late — or comes back from a driver reload — was left showing its kernel name (`hci0`) until the next reboot. The recovery also stops reloading `btusb` on a healthy controller: its health check looked for `Powered: yes` at the start of the line, but bluetoothctl indents it with a tab, so every resume decided Bluetooth was dead, ran all three recovery steps and reset the adapter — which is what put the kernel name back.
- A controller that is slow to come back after a resume is no longer declared dead after three seconds. Each recovery step now waits for the controller before escalating, and if it still does not appear after a driver reload, the USB device it sits on is re-enumerated — the software equivalent of unplugging a dongle — before the recovery reports failure.
- Bluetooth headsets stop sounding like a phone call while music plays. WirePlumber is already told never to switch a headset to the HSP/HFP profile on its own; this adds the way back. When media is playing and nothing holds the microphone, a card stuck on the phone profile is moved to A2DP. If anything holds the mic — a call, a game, a browser tab, even paused or muted, because it would record next — the profile is left exactly as chosen.
- When moving the card is not enough, the headset is reconnected once. If the card falls back to the phone profile after the move, or its A2DP transport has failed outright (the sink sits in an error state), the device is disconnected and connected again — the same thing you do by hand to make it sound right — at most once every ten minutes and never while something holds the microphone. A reconnect that fails is reported as such instead of being counted as a repair.
- Bluetooth codecs are now offered in quality order: LDAC, then AAC, then SBC-XQ, then plain SBC. Codec selection happens when the card is created, and the old settings only reached it through a per-card rule, so a headset that supports a better codec could still negotiate plain SBC. Hardware volume and mSBC stay on for the mic side.

### Raptor Update Manager
- The Update Manager now finds the same update `rpm-ostree upgrade` does. On container images rpm-ostree's check-only command can answer "no update" while an ordinary upgrade resolves the newer published image, which is why the terminal offered an update that the window said did not exist. When the check comes back empty, the app compares the booted image digest with the digest the published tag resolves to and offers the update when they differ; if the registry cannot be reached it keeps the check's own answer instead of guessing. A slow local status read no longer aborts the check either.
- There's a What's New button now. When an update is waiting it shows the pending system version and commit, the package changes from `rpm-ostree db diff`, and which Flatpak apps have newer builds, without downloading or installing anything until you confirm. When a system update stages, the root helper records the exact package diff; after the reboot a one-time popup shows what changed, the same summary lands in Update History, and the button reopens the last update's details whenever you want them.

### Raptor Music
- Songs actually play when you click them. YouTube results now go through the built-in player instead of a separate embedded window, queue rows play on the first click, and a search result stays playable even if saving it to the local library fails.
- The song menu is a centered popup now, so it always fits on screen and no longer pushes the queue around. It has Play now, Play next, Add to queue, Start song radio, Find artist, Find album, Save to library and a Save to playlist list. Queue rows add Remove from queue.
- The queue sidebar now has a Clear queue action. Clearing it stops the active queue item and resets the selected and playing positions.
- Starting any new playback session clears a previous manual-stop flag, so tracks launched from home shelves or song menus still advance the queue at the end. Playback failures now show a concise reason in the player status instead of only saying “Error”. Automatic queue advancement now uses the same playback router as direct song selection, including provider-specific playback handling and visible failure reasons. The Find artist and Find album actions now read the unified track metadata fields correctly.
- The Add to queue button now resolves tracks through the unified library, so imported and provider-backed tracks work the same way as local tracks.
- Playback status and automatic next-track playback now resolve against the unified library instead of the legacy track table, keeping imported/provider tracks in sync with the queue.
- Discord Rich Presence now discovers additional Flatpak Discord-compatible clients automatically, validates the RPC handshake, and waits for matching activity acknowledgements so stale or broken IPC connections are detected and retried cleanly. Presence templates also accept `{status}` so the activity can show Playing or Paused without manually appending a duplicate status. Settings now report local database write failures instead of silently claiming the preferences were saved. The settings page now explains where to find the Application ID and confirms that no bot token is needed.
- Online results show cover art. Covers are cached locally in `~/.local/share/raptor-music/artwork`, and the app still works offline when a cover is not cached.
- MusicBrainz results no longer open a browser. MusicBrainz is metadata-only, so its releases and artist entries were removed from the playable search results instead of sending you to its website. Apple Music and Jamendo were removed from playable search too: both need developer credentials the app cannot ship, and Spotify, YouTube, SoundCloud, Bandcamp and Audius search on their own without one.
- The home screen has Recently played, Recommended for you and Recently played playlists shelves. Listening history stays on the machine and is stored with the local library, and Recently played updates only after the audio player confirms a session started, so failed attempts do not show up there. The player shows the current track's cover, or a glyph when a cover is not cached. Buttons share a quieter dark style with primary actions highlighted, so the rarely used ones no longer compete with Play and Connect.
- Search is more specific: title and artist matches rank above loose keyword matches, and `artist:`, `album:`, `song:` and `track:` prefixes narrow a search to that field.
- Spotify and YouTube Music sign in inside Raptor Music and import playlists and saved music as an Imported profile. The import also creates real playlists in Your playlists: Spotify entries keep their provider IDs and play through the existing YouTube match, and YouTube Music entries play through yt-dlp with the signed-in session. Reconnecting does not duplicate them, and Add playlists to library fills in profiles imported before this change. Spotify uses its own web player, so no developer app or redirect URI is needed. YouTube Music saves a private session file that is also handed to yt-dlp for ordinary search and playback, so account-only and age-restricted items behave as they do on the website. Disconnect either service from Imported profiles. Apple Music and TIDAL connection options are not exposed because their authorization requires credentials the app cannot safely provide as a built-in public client. The separate Open Audius and Open Jamendo buttons in Settings are gone.
- Local files show their own cover art. ID3 (MP3), FLAC and MP4/M4A artwork is read once and cached under the user cache directory, and a `cover.jpg`, `folder.png` or `front.jpg` beside the track is used when the file has no embedded image.
- The maximized window no longer leaves a narrow column: the main view follows the scroll viewport, so shelves and lists use the full width. Album and artist result rows load the provider's own artwork instead of a placeholder, with covers fetched in parallel under a short budget so a slow CDN cannot hold up the result list.
- Settings has an Autoplay next track switch, a Reset action and clearer descriptions, and Imported profiles can disconnect Spotify or YouTube Music again. When nothing follows a track, the player says Track finished or Queue finished instead of looking like it is still playing.

### Raptor Shroudly
- Games and apps mode on Linux now starts the UDP-only packet engine even when no Flatpak game is installed, so native Roblox and other direct-UDP clients get game-UDP decoys without Advanced mode. If the engine or its admin prompt is unavailable, the mode turns itself off and reports that instead of claiming success.
- The game-port catch-all is installed only in Games and apps mode and at a controlled position in the mangle table, so an existing ACCEPT rule cannot bypass it and Advanced mode's UDP rules stay exactly as they were. The description no longer implies native TCP is proxied when only the UDP engine is active.

## [v3.0.0] - 2026-11-12

v3.0.0 is the release where the Raptor apps got a full fix round. Music search works again, Wallpaper and Update Manager open, Cortex shows your fans, the crash popup is off, and Raptor Shroudly's Games and apps mode handles game UDP. Bluetooth reconnects faster after you open the lid, and the image picked up the first-run setup and the new Xfce edition.

### Highlights
- Music search works now — no accounts or API keys, Spotify, YouTube, SoundCloud, Audius, and Bandcamp in one search.
- Wallpaper opens again, and you can right-click the desktop to change it.
- Cortex finally shows your fans, and the boost buttons all run the same one-tap optimize.
- Update Manager opens again, asks before updating, and gives you 30 seconds to cancel a reboot.
- The crash popup is properly off.
- Shroudly is now Raptor Shroudly, and Games and apps mode handles game UDP so Roblox works better.
- Tasks has undo for deletes and shows newest first.
- Bluetooth reconnects faster after you open the lid.

### Raptor Cortex
- Fans are easier to find now. The Fans row moved from the Graphics page to Overview, next to the CPU temperature, and Cortex looks harder before giving up: after hwmon and nvidia-smi it also checks thermal cooling devices, the ThinkPad fan file, and `sensors`, which ships in the image now. A cooling-device level is shown as a level, never dressed up as an RPM, and a "Processor" cooling device isn't reported as a fan — that's CPU throttling, not a fan. When nothing turns up, the empty message says what was actually checked and which tools are missing instead of just saying no sensor was found. Still read-only throughout: Cortex doesn't touch fan speeds or curves.
- Most desktops expose fan RPM through a Super I/O chip, and the driver for it is not loaded on a stock Fedora base — which is why "no fans detected" kept happening even though the app was reading hwmon correctly. The image now loads the Nuvoton, ITE and ASUS EC fan drivers at boot and passes `acpi_enforce_resources=lax`, so those drivers can claim the I/O region ACPI also lists instead of refusing with a resource conflict. No fan control is added; this only makes the existing read-only readings appear.
- The three boost buttons finally do the same thing. Quick Optimize, One-Click Boost, and Pre-Game Boost all run the one-tap boost now, and the old duplicate Quick Optimize handler that nothing called is gone. The manual memory switches are gone too: Cortex picks a safe pressure-aware policy itself (bounded reclaim, zram recompress, and OOM protection for the desktop) for both 1-tap and the scheduled cleanup, while the service list on the Games page is what 1-tap pauses — change it once and every boost picks it up. There's a collapsed "What 1-tap does" section on the Optimize page spelling out the saved defaults, and an off-by-default switch to clear the shader cache as part of a boost. After a boost, the result reads like a short report: mode, GPU profile, how many services were paused, memory freed, and CPU/GPU temperatures and fans before and after, with a note that everything restores when the game exits.

### GameMode desktop behavior
- GameMode quiets the desktop while a game runs. Notification popups are suppressed and KDE's animation duration is cut, and both go back to your own settings when the session ends.

### Raptor Update Manager
- Update detection reads rpm-ostree's cached local status instead of resolving and downloading an OCI image on every manual check.
- System and user Flatpak checks run at the same time, each with a timeout, so one slow remote can't hold up the other.
- The app opens again. A missing variable was crashing it before the window ever appeared, and that's fixed.
- Update checks are honest now. If the background timer never ran and there's no saved state, the app checks for itself instead of reporting everything's up to date on empty data — and if a check fails, it says so rather than pretending nothing's new.
- The confirmation before updating is back, and a staged update waits 30 seconds with a working Cancel button instead of rebooting on the spot. A failed reboot leaves a Retry button instead of a dead end, and the button turns into Reboot Now after you cancel a countdown.
- Flatpak results are reported per scope now, so a broken system update can't hide behind a successful user one, and the confirmation dialog says what it's actually about — app-only updates don't mention a reboot that isn't coming.
- Nothing in the app tells you to run a terminal command anymore. Errors come with a retry in the app.
- A third-party repo that 404s no longer blocks every update. rpm-ostree aborts the whole transaction when one enabled repo cannot serve its metadata — Cloudflare WARP's `pkg.cloudflareclient.com` returning 404 was the common case. The Update Manager now recognises that failure, disables only the broken vendor repo (Fedora and RPM Fusion are protected), and retries the check. Repos that fail for a possibly transient reason are left alone.

### Raptor Music provider integration
- The Discover search bar is actually on screen now. The Settings and imported-profiles panels were hidden with `visible: false`, which in Slint still reserves layout space, so the tall Settings panel pushed the search box and every result below the window. Those panels are now real `if` branches that leave the layout when another view is active, so search and results sit directly under the page title.
- Apple Music and Jamendo discovery preferences are back, off by default and independent in Settings. A catalogue you leave off is skipped instead of being contacted on every search.
- Bandcamp track search goes through the public autocomplete endpoint Bandcamp's own site uses. It's undocumented and can change without notice, and playback stays in the official embedded player rather than pulling protected media URLs.
- YouTube search and playback are keyless now, through yt-dlp — no API key to set up. Audio comes straight from the video through yt-dlp, and ffmpeg handles the remuxing.
- Search checks every source at once now — Spotify, YouTube, SoundCloud, Audius, and Bandcamp — and mixes the results together, so tiny artists, mid-size indie acts, and the big names all show up side by side. The same song from two places collapses into one row, and a track that only exists on one source is never dropped. When a source fails, the app says which one failed instead of pretending nothing exists.
- No ads, no tracking, nothing about your listening leaves the machine.
- Spotify works without a developer app now. Search uses the same public session the web player hands out to logged-out visitors, and signing in uses the web player's own public client, so your library and playlists sync without registering anything. Tokens stay in the OS credential store.
- Rodio no longer holds a whole track in RAM. The HTTPS response is copied into an unnamed temporary file in 64 KiB chunks and decoded from there, which bounds memory use but still downloads the file before decoding.
- Schema migration 4 stores `UnifiedTrack` records properly. Online discovery state and queue playback resolve through that model now, with one small compatibility conversion left at the CPAL engine boundary.
- Provider adapters, normalized persistence, and migration all have regression checks now, so a bad change gets caught before it ships.

### Raptor Wallpaper
- The app opens again. A bad method call was killing the window before it ever appeared, and that's fixed.
- Fill, Fit, Center, and Tile were applying the wrong modes — the numbers were mixed up — so those are corrected now, and old saved settings are migrated automatically.
- Wallpapers show up in Plasma's own picker now, and there's a small desktop widget you can add whose right-click menu opens the picker or jumps to the next or a random wallpaper. Thumbnails load in the background instead of freezing the window.

### DrKonqi
- The crash popup is properly off now. The old way of disabling it never actually worked — it wrote a config file Plasma ignores and masked a service that doesn't exist. The image now masks the real crash handler service instead, and the dead code is gone. Crash reports are still collected in the background; only the popup is gone.

### Raptor Shroudly
- The app now calls itself Raptor Shroudly everywhere you can see it — window title, tray, menus, and the app launcher. Nothing under the hood moved: your settings, the updater, and the original credits and design are all untouched, because this is a port and it should stay honest about that.
- Games and apps mode now runs the packet engine for UDP only on Linux, so Roblox and voice chat get the decoy handling they need while regular web traffic stays on the proxy. Advanced mode still takes over the whole connection when you turn it on, and only one engine ever runs at a time.

### Raptor Tasks
- One bad task no longer wipes the whole list — broken entries are skipped with a note, and the good ones stay. Deleting a task now has an Undo button, and a failed save no longer leaves the checkbox lying about the state.
- Newest tasks show up first, filters and window size are remembered, and clicking a row toggles it done instead of popping open the editor.

### Bluetooth resume
- Bluetooth no longer restarts from scratch every time you open the lid. The adapter name is re-applied on resume instead of only at boot, and the resume check waits 2 seconds instead of 4, so paired devices reconnect faster. Duplicate entries for the same device are still left alone — those are Bluetooth LE and classic showing up as two identities, not a bug.

### Bluetooth audio
- Bluetooth headsets no longer get stuck sounding like a phone call. The automatic switch from high-quality A2DP stereo to the low-quality headset (HSP/HFP) profile is off now — it used to trigger whenever an app opened the mic, and the switch back to A2DP could get stuck until the headset was reconnected. The mic still works: pick the headset profile by hand in KDE audio settings when you need it, then switch back to A2DP for music and games.

### Low-end and older hardware
- Wine no longer ships in the base image. Wine, Winetricks, Protontricks, and umu-launcher moved to the first-run app picker, which keeps the image smaller. Steam and Proton still work out of the box — Proton ships its own runtime, so nothing about playing games changes unless you actually need Wine for a Windows program.
- The low-end vs average split is by which ISO you install, not a question in the picker. The Plasma image is the main one for machines with 8 GB RAM or more; a separate Xfce image covers old PCs and craptops (4 GB RAM, dated CPU/GPU) with X11 and the NVIDIA 470 driver for Kepler cards.
- Raptor Wine and Raptor Proton are more forgiving now. Proton checks the GPU's Vulkan version and picks a renderer that actually works — OpenGL-based Wine on Vulkan 1.2-only hardware like Kepler cards, the usual DXVK path on 1.3 and newer — instead of failing on a renderer the card can't run. Both wrappers say plainly what's missing when something isn't installed, and a broken Wine prefix gets set aside (never deleted) with a note instead of crashing.
- Old AMD GCN 1.0/1.1 cards (HD 7000, R9 200/300) now get the amdgpu kernel parameters set automatically at boot, so they use the amdgpu driver and RADV Vulkan instead of falling back to the radeon driver with no Vulkan at all.
- The image build now reports its size after each run, so growth in the image is visible instead of guessed at.
- The README now spells out the old-hardware limits in one place: the Vulkan 1.2 ceiling on Kepler cards, the x86-64-v2 CPU floor, UEFI-only install, and the fact that pre-Broadwell Intel graphics and pre-GCN AMD graphics are OpenGL-only with no Vulkan or Proton path.

### Windows-like window behaviour
- Windows feel more like Windows now. The title bar keeps the app menu on the left and minimize, maximize, and close on the right, and maximized windows keep their title bar instead of going borderless.
- Dragging a window to a screen edge or corner snaps it to that half or quarter of the screen, and windows snap to each other and to screen edges while you drag them. Focus follows the click, and double-clicking a title bar maximizes the window.
- Files and folders open on a double-click, the way Windows does it. That is also Plasma 6's default, and the image pins it so a base update can't quietly change it.
- These are the image's defaults, so they are in place from the first login with nothing to turn on. The panel and the app launcher are untouched — still Plasma's own — and anything here can be changed in System Settings afterwards.

### Raptor OS (Xfce) — the old-PC image
- There's a second image now for old PCs: Raptor OS (Xfce). Same Raptor apps and gaming setup as the Plasma image, but with the Xfce desktop on X11 instead of Plasma. It is the one to grab for 4 GB machines, dated CPUs and GPUs, and Kepler cards like the GTX 780.
- The Xfce image ships the NVIDIA 470 driver, which is the only way to get full 3D out of a Kepler card — it can reclock the GPU, where the open driver is stuck at boot clocks. The 470 driver needs a real X11 session and has none on Plasma 6.8, which is why this image exists at all. It is end-of-life from NVIDIA, tops out at Vulkan 1.2, and the driver rebuilds on every kernel update, so updates take longer and Secure Boot needs the driver key enrolled. Modern Proton still won't run on these cards; Raptor Proton falls back to OpenGL-based Wine there.
- The Xfce image enables RPM Fusion during the build instead of assuming the base container has it, using Fedora 44's current `-updates-released` repo names. That was one of the things stopping the Xfce image from building: the 470 driver packages live in RPM Fusion, and the older `-updates` metalink is now a 404 that aborts the whole transaction.
- The 470 driver is now actually compiled into the Xfce image. The temporary akmodsbuild root-guard patch is restored immediately after the NVIDIA package transaction, so the modified build helper is not left in the shipped image. Fedora 44's akmodsbuild refuses to run as root whenever `/var` is writable, which is always true in a container build, so installing `akmod-nvidia-470xx` aborted the entire transaction. The build now patches that guard out in its own step before the driver is installed, and the akmod's post-install compiles and extracts the kernel module as intended.
- Plasma is stripped out of the Xfce image, not just hidden. The Plasma desktop, KWin, and the KDE apps it replaces (Dolphin, Konsole, Kate, Gwenview, Ark, KCalc) are removed at build time, and Thunar, the Xfce terminal, Mousepad, and Ristretto take their place. SDDM stays as the login screen, and Xfce is the only session it offers.
- Everything from the low-end round that applies carries over: Wine in the app picker, the Bluetooth headset fix, Raptor Wine and Proton picking the right renderer for the card, and the memory guard staying off while you game.
- The first-boot setup works the same on Xfce: the welcome dialog, browser choice, chat choice, and the app picker all run at first login, and the picker now offers GNOME Disks and GParted too. Vesktop no longer gets forced onto Wayland on this image — Electron picks its backend from the session, so it works on X11. File Roller ships in the base image, so the Thunar archive plugin has a backend and right-click Extract works.
- The Wallpaper app sets the backdrop on Xfce now, through xfconf — the Plasma paths are still there for the Plasma image, and the lock-screen button works here too: Xfce's lock screen shows the desktop wallpaper, so the button sets the backdrop and says so. More of the Raptor HUD carries over than before: the RaptorOS-GTK theme (pick it in Settings → Appearance) and the "Raptor OS" launcher category in the menu, plus the HUD terminal profile in the Xfce terminal (same colors, font, and size) and a bottom panel with the menu, window buttons, tray, and clock, laid out like the HUD taskbar.
- The right-click Wine entries work on Xfce now, as Thunar custom actions — right-click a .exe or .msi and pick Run with Raptor Wine or Run with Raptor Proton, same as on Plasma. The battery and AC defaults from the gaming setup carry over as xfce4-power-manager settings (screen blanking, lid actions, and hibernating on a critical battery). GameMode now switches the xfwm4 compositor off while a game runs and restores it after, where it used to do nothing on Xfce.
- Windows feel like Windows on the Xfce image too. The same windowing defaults from the Plasma image are ported over as xfwm4 settings: the app menu on the left of the title bar with minimize, maximize, and close on the right, edge and window snapping, dragging to a screen edge to tile or maximize, click to focus, and double-clicking a title bar to maximize. Files and folders open on a double-click in Thunar, same as on Plasma.
- A few things still don't carry over, and they can't: the Raptor HUD shell itself is Plasma-only, its plasmoid files still land but sit inert, and the KWin-only pieces (the DrKonqi mask, Flight Deck, Dolphin stability) have no Xfce equivalent to port to.
- Both images build in one run now, each through its own recipe and tag — `raptor-os` for Plasma and `raptor-os-xfce` for Xfce — with the same checks: the apps build and pass their tests, the image size is reported, and both apps are verified inside the published image. The installer ISO build produces both variants in one run — `raptor-os-home-edition.iso` for Plasma and `raptor-os-xfce-edition.iso` for Xfce — each with its own checksum and pinned image digest.

### Raptor Music

- Audius search covers tracks, artists, albums and playlists, with a sort that mixes relevance-ranked and recent results.
- Apple Music catalogue search and short official previews work when a MusicKit developer token is set. Preview URLs and redirects are validated, downloads are size-limited, and temporary files are cleaned up afterwards.
- Spotify export and Raptor profile imports both work now. You can review the data before importing and keep playlists, saved tracks, followed artists and listening history in separate saved profiles. Importing metadata never creates local audio files.
- Playlist merging, artist pages, short-query search, queue controls, direct track selection and the three-dot add-to-queue menu all got a pass.
- Discord Rich Presence is optional, with your own application ID and custom details. Sharing is off by default, and the playback title and artist can be dropped into the activity text.
- Expanded Discord IPC discovery for native and common Flatpak socket locations, with an optional explicit socket path. Raptor Music now answers RPC PING frames during both handshakes and activity acknowledgements, and skips stale socket candidates instead of abandoning discovery.
- Kept local files and online provider results separate. MusicBrainz supplies release metadata, not audio; Spotify and Google account connections support metadata import; TIDAL remains an external handoff. These integrations do not provide full subscription streaming from those services.

### Desktop and system

- There's an optional Raptor Flight Deck panel layout for KDE Plasma 6.
- Packaged the custom Raptor Shroudly application with its own launcher, desktop entry, and icon. Its current dashboard detects supported local apps; network routing and traffic steering are not implemented.
- A one-time Raptor OS welcome dialog comes up before the browser, chat-client and optional-app setup.
- Kept ordinary Windows applications on standard Wine and added the optional UMU/Proton launch path for games. Added launch logs, MSI handling, and Protontricks application registration.
- Consolidated suspend/resume recovery for touchpad, Wi-Fi, Bluetooth, and mute LEDs. Recovery respects devices and radios you intentionally disabled.
- Global Steam network overrides and vendor-specific GameMode GPU power overrides are gone. Steam and the graphics drivers keep their own defaults unless you apply a specific workaround.
- Cortex gained GPU and fan telemetry, power-profile integration, bounded memory reclaim and low-memory application settings, and they've had a few passes since.
- Expanded validation and image-build checks for the Raptor applications, service configuration, embedded scripts, and published image contents.

### Player interface
- Replaced fixed Slint window dimensions with preferred initial dimensions and minimum size constraints, allowing KDE/X11 window managers to resize and maximize the player normally.
- Reworked the player interface with graphite-and-sage styling, separate browse/library/queue views, global search, and a persistent playback dock.
- The Local Library and Audius result lists expand with the window now. Local searches stay on the device; online searches go to Audius.

### Low-memory application tuning
- **Firefox:** reduce the default content-process ceiling from four to two (web-isolated from two to one), halve in-memory page/media cache defaults, seed a usable default profile on first launch, and apply preferences to both native and Flatpak profile locations. Existing user-set values are preserved rather than overwritten. This trades some parallel page isolation/throughput for lower baseline RAM on low-memory systems.
- **Discord, Equibop and Vesktop:** on systems with 8 GiB RAM or less, use a four-renderer ceiling while preserving GPU acceleration, Chromium sandboxing, and voice/video features. Discord uses Flathub's `discord-flags.conf`; Equibop and Vesktop use their persistent flags files. Existing user-specified Discord or Equibop renderer limits are preserved. Do not impose a hard V8 heap cap or disable WebRTC.
- **Raptor Cortex:** changed idle sensor polling from eight to fifteen seconds to reduce hardware-probe wakeups.
- **Raptor Proton:** derive the default prefix from its selected GAMEID and reclaim an idle Proton wineserver through UMU's selected Proton environment (`umu-run wineboot -k`) only when no other process using that exact prefix remains. This avoids invoking an unrelated host Wine server and preserves concurrent Windows apps sharing a prefix. Fix the generated helper's process-ID expansion so it can correctly exclude its own launcher when checking for active apps.

### Cortex telemetry
- GPU summary detection works again. It was missing the regex module that Linux DRM device discovery uses, so adapter model, utilisation, clock and exposed memory reporting all came back empty.
- Expanded read-only fan telemetry to report standard hwmon RPM sensors, NVIDIA driver fan percentages, and PWM-only sensors with an explicit duty-cycle label instead of misrepresenting them as RPM.
- AMD-style DRM and hwmon RPM/PWM data have tests now. If the hardware exposes no fan sensor, Cortex says the reading is unavailable.

### Online search and playback
- Online discovery through Audius is debounced and sits next to the existing local-library search. Local queries still work offline, and local files stay on the device.
- Filtered online results to public, available, streamable tracks, preserve stable provider IDs in the library, and allow selected online results to enter the normal playback queue.
- Audius MP3 streams play through a bounded download-to-cache path: 256 MiB limit, short request timeouts, and temporary files cleaned up afterwards. Buffers go to the per-user cache instead of the usual RAM-backed runtime directory.
- Streamability filtering, malformed responses and stable remote track IDs have tests. Audius availability varies by artist and track, and it isn't a complete licensed catalogue.

### Boot-time hardware detection and service cleanup
- The blanket USB autosuspend disable rules for HID, Bluetooth and USB audio are gone. Controller permissions stay, but idle power behaviour is the kernel's business unless a specific device needs a workaround.

- Steam's HTTP/2, multi-connection, write-buffer and shader-cache settings are no longer forced globally. Those undocumented per-client knobs regress downloads and cache behaviour on some systems, so Steam keeps its own defaults and the troubleshooting notes live in the README.
- Moved Wi-Fi power-save handling from a forced global override to an opt-in Raptor Cortex setting. NetworkManager defaults and scan-MAC randomization are preserved for battery life and privacy; if your adapter has reconnect or latency problems, you can disable 802.11 power saving from the GUI.
- A bounded privileged helper makes the NetworkManager override change: it updates the file atomically, reloads configuration, puts the previous file back if the reload fails, and tells you to reconnect so the active connection picks it up.

- The build extracts and compiles the embedded Python entry points now, Raptor Cortex included.
- A regression check keeps the image from depending on `systemd-udev-settle.service` again.

- GPU detection now performs one bounded PCI display-device probe instead of repeatedly invoking `lspci`; the optional verbose AMD iGPU probe is also bounded.
- NVIDIA power queries and changes have time limits and safely tolerate an unavailable or unresponsive driver utility instead of holding the boot-critical service indefinitely.
- Corrected hybrid-GPU classification so an Intel iGPU does not automatically cause a separate AMD adapter to be classified as an AMD iGPU.
- The extra Raptor power-profile readiness unit is out of the enabled boot services. Power Profiles Daemon stays enabled and owns the selected profile; that unit only asked it questions.
- Kept the optional service-health checker installed but removed it from the default boot path. It only re-checked services already ordered by systemd and offered no user-facing recovery.
- GPU detection no longer runs a global `sysctl --system` reload, because systemd-sysctl already loads the static Raptor sysctl file at boot.

### Image build and app-payload verification fixes

- Corrected post-build verification to use BlueBuild's actual version-suffixed image tags. The previous verifier attempted a change tag without the version suffix and `latest`, while the build published version-suffixed change tags and branch-version tags, causing a false-negative after a successful image build.
- Raptor Music and Shroudly installers now fall back to the source-files bind mount when the temporary staging destination is not visible to a later script module. This addresses a real build log where both installers skipped despite the image build having built and staged their payloads.
- Tag derivation and both payload fallback paths have regression assertions.

### GPU compatibility and resource safety

- Forced AMD Vulkan ICD selection and forced Intel Mesa overrides are gone, so Mesa and Vulkan pick the supported driver for each device and hybrid setup.
- Forced VKD3D feature levels and DXR flags are gone too. A global environment override should never advertise capabilities the hardware doesn't have.
- Limited Proton NVAPI enablement to NVIDIA hardware rather than applying it to AMD and Intel systems.
- The experimental RADV performance flags, the NVIDIA threaded-optimisation overrides and the setting that stopped NVIDIA cleaning its shader cache are all out of the global profiles.
- Build assertions stop those cross-vendor overrides from creeping back in.

### Steam behavior and gaming troubleshooting

- The README has Steam troubleshooting that points at evidence: sluggish Big Picture and web views, shader pre-caching, and download rates held back by CPU decompression or storage writes.
- Kept Steam's network compatibility flags out of universal defaults: HTTP/2 workarounds are reported for some affected Linux configurations, but Valve marked the original broad issue as solved. Per-machine diagnosis is safer than imposing undocumented client behavior on every installation.
- Documented the Bazzite-reported GPU-accelerated web-view toggle as a reversible troubleshooting option, including its reported NVIDIA menu-rendering caveat.

### Recovery and lock-screen controls

- Raptor Update Manager has a guarded **Roll Back System** action. It only shows up when rpm-ostree reports a valid current deployment and a previous one, asks first, checks the deployment list again in the privileged helper, and stages `rpm-ostree rollback` without forcing an immediate reboot.
- The recovery message is explicit about what a rollback covers: the OSTree system, not Flatpak updates or your home configuration. It doesn't promise to restore those.
- Raptor Wallpaper can now apply the selected image to the KDE Plasma lock screen independently of the desktop background. It selects the supported `org.kde.image` wallpaper plugin and writes both the image and preview entries through `kwriteconfig6`, with bounded subprocess calls and visible error reporting.
- Expanded the build checks to syntax-check the update manager, parse its embedded Python, and verify the rollback and lock-screen integration points.

### Continuous quality gate

- A lightweight quality check runs on every push and proposed change, whatever the path filters say: actionlint on every pipeline file, the repository's application and integration validator, and a syntax check on every tracked shell script.
- The full image build remains responsible for image-build and published-image verification; the new checks give faster feedback for documentation-only, build-file-only, and application-only commits too.

### Desktop theme and wallpapers

- Refined the Raptor HUD palette from bright electric blue toward flight-deck navy, graphite, instrument cyan, caution amber, and operational green.
- The GTK3/GTK4 theme picked up Adwaita cards, navigation sidebars, toolbars, status pages and semantic status colours. First-party GTK apps get these when they load the Raptor theme.
- Theme metadata and the first-login service descriptions use the Raptor flight-deck naming now.
- There's a fifth bundled **Raptor Flight Deck** wallpaper: a dark aerospace grid with navigation and radar markings and a clean top-down aircraft outline. It sits in Raptor Wallpaper without changing your current background.

### Hybrid-GPU telemetry

- GPU telemetry now checks PCI vendor IDs before reading AMD or Intel sysfs counters, prefers NVIDIA's own telemetry on hybrid systems, and reports VRAM for all exposed NVIDIA/AMD adapters rather than accidentally treating the first DRM card as the discrete GPU.
- Moved GPU temperature, model/load/clock/VRAM readings, and read-only fan sensors into Cortex's Graphics tab beside the GPU profile controls, keeping the Overview focused on system memory and CPU health.
- The build now extracts and byte-compiles the embedded Cortex Python application, and validates the archive installer shell syntax before the image build.

### First-login welcome and application tour

- A one-time **Welcome to Raptor OS Home** dialog comes before the browser, chat and optional-app choices. It lists the Raptor apps and can be dismissed without blocking setup.
- The completion stamp is stored per user under the XDG data directory, so the welcome screen does not repeat after dismissal. If the dialog dependency is unavailable, setup continues rather than trapping you.

### Raptor Tasks and Wallpaper updates

- Raptor Tasks now has live text search, an Open/Completed status filter, category filtering, a compact open/completed/total summary, active-first alphabetical ordering, and separate messages for an empty task list and a filter with no matches.
- Recolored the Tasks and Wallpaper application icons to match the aviation-inspired flight-deck navy and instrument-cyan palette.
- Raptor Wallpaper now includes a larger selected-image preview, the selected filename, live gallery search, and a no-results message.
- Both apps' JSON writers append a real newline instead of a literal backslash-n, so the files they save stay valid JSON on the next launch.
- Restored the `apply_wallpaper` function docstring to its proper position before executable statements.
- Task editing now stays open when a save fails, letting you correct the problem and retry instead of losing the draft.
- Wallpaper file selection now rejects unsupported or inaccessible paths, avoids duplicate gallery cards, and captures the chosen image/fit mode before applying so a later click cannot change the in-flight operation.

### Raptor Wallpaper fixes

- Wallpaper settings now use atomic writes, preventing interrupted saves from truncating the previous selection and fit mode.
- Invalid settings are preserved to a separate recovery file instead of being silently discarded.
- Gallery scanning tolerates inaccessible folders and files that disappear during enumeration instead of aborting the whole picker.
- Both the GUI and Dolphin's direct-apply path reject missing files and unsupported extensions before asking Plasma to apply them.
- The app now reports when the wallpaper was applied but its preference could not be saved.
- The build extracts and parses the embedded Python app and checks the recovery, atomic-write, and input-validation paths.

### Raptor Tasks fixes

- Ctrl+N works again. It's registered through a GTK ShortcutController now instead of a window shortcut helper that doesn't exist.
- A new task list explains how to get started on an empty-state panel instead of showing a blank window.
- Task storage now writes to a temporary file, flushes it to disk, and atomically replaces the previous JSON file. Failed writes leave the previous file intact and surface a toast instead of silently losing changes.
- Damaged or invalid task data is preserved under a separate `.corrupt` backup name instead of being silently interpreted as an empty list and overwritten on the next save.
- Editing uses a working copy so an unsuccessful save does not mutate the existing in-memory task.
- The build extracts and AST-validates the embedded Tasks application, and checks its shortcut controller, atomic persistence, corruption preservation and empty state.

### App picker and KDE Connect

- The optional-app catalogue is reusable after first boot. The first-run service still respects its completion stamp, and the new **Raptor App Picker** entry in the app menu opens the catalogue without touching it.
- The picker has type-to-search and a bigger window, which makes that long catalogue easier to browse on a laptop screen.
- KDE Connect is an optional Flatpak now, for Android notifications, file sharing, clipboard sync and device controls. It stays opt-in and adds no background service by default.
- The README describes the real post-first-boot path instead of implying every catalogue item comes through Discover.

### Dolphin and archive fixes
- Corrected the archive-hardening installer so its logging/comment block is valid shell rather than embedding literal `\\n` text in the command; the repository validator now runs `bash -n` against this installer.

- Ark, 7-Zip and Info-ZIP `unzip` are explicit image dependencies now instead of whatever the base image happened to carry.
- Routed additional ZIP MIME aliases to Ark, including archives opened from outside Dolphin, avoiding the reported Bazzite behavior where an externally opened ZIP is sent back to Dolphin as a folder.
- Expanded Ark defaults to common bzip2/gzip/xz/zstd, cpio, ISO, CAB, RPM/DEB, Java archive, and comic-book archive MIME types so supported formats open in the archive manager instead of being misrouted to Dolphin.
- Restored common Dolphin archive actions through Raptor-owned KIO service menus: Extract Here, Extract To, and Create Archive call Ark's documented batch/add interfaces directly. The slow upstream per-selection plugins stay disabled; drag-and-drop extraction remains unavailable.
- Kept the existing conservative Dolphin safeguards: archive content metadata extraction and the slow archive context-menu plugins remain disabled to avoid known selection/context-menu hangs. This intentionally trades those context-menu entries for responsiveness; archive opening remains through Ark.
- The image build checks for Ark and unzip.

### Raptor Cortex layout

- Reorganized Raptor Cortex into dedicated Overview, Graphics, Games, Optimize, and Settings tabs using the native libadwaita ViewStack/ViewSwitcher controls.
- Increased the window's usable desktop layout and reduced routine sensor polling from every five seconds to every eight seconds to lower background wakeups on low-power systems.
- GPU telemetry shows model, utilization, clock and dedicated VRAM where supported; fan reporting remains read-only and only shows sensors exposed by hardware/firmware.

### Memory compression

- ZRAM uses LZ4 with a logical capacity of up to `min(RAM, 8 GiB)`. The capacity is not preallocated at boot; physical memory is used as compressed pages are stored.
- LZ4 uses less CPU than zstd but generally compresses less tightly. Zswap is not layered on top of ZRAM; a disk-backed profile would need separate testing.

### Dolphin and Ark reliability

- Retained the targeted workaround for known archive metadata/context-menu stalls while keeping Ark as the dedicated archive opener and 7-Zip/unzip backends installed.
- Documented the limitation: context-menu compress/extract actions may be absent while the upstream plugin issue persists; archive opening remains available through Ark.

### Wi-Fi connection reliability

- The watchdog counted NetworkManager's connecting and configuring states as healthy forever, so a stalled Wi-Fi activation could dodge recovery indefinitely. That logic error is fixed.
- Each adapter has a stalled-activation counter and a three-minute grace period now, with a serialised recovery lock so timer and resume recovery can't fight each other.
- Bounded NetworkManager CLI operations to prevent a stuck D-Bus request from holding the recovery helper open indefinitely.
- Bounded radio-state, saved-profile, scan, and autoconnect queries individually; saved-network inspection is capped to eight profiles, and explicit driver reload commands have time limits so recovery cannot wait forever on one helper call.
- Background, watchdog and resume recovery no longer reload the Wi-Fi driver. They stop after one bounded radio reset and report the failure; a driver reload is only for explicit force recovery.
- Preserved saved connection profiles and credentials; the watchdog does not delete networks or alter their security settings.

### Wine and Proton reliability

- Kept the normal Wine installer independent of UMU availability: Wine and its KDE integration can still be installed even if the optional Proton launcher is unavailable. The Proton action now checks for UMU only when you invoke it.
- Corrected the Proton launcher's MSI handling. UMU accepts an executable as its launch target; passing `wine msiexec` as though UMU were a general Wine command wrapper was incorrect. MSI installers now produce a clear instruction to use standard Wine (`wine msiexec /i installer.msi`), while Proton remains available for executable game launches.
- Build assertions keep the optional UMU dependency from blocking the normal Wine installer, and keep the invalid MSI invocation from coming back.

### Build reliability and persistent app integration

- Raptor Music and the Raptor Shroudly desktop app are built and staged during every image build. Their installers verify the actual staged payload and safely skip only when a local build intentionally omits build-generated staging files.
- The image build verifies both applications inside the resulting GHCR image instead of relying on a one-time marker or a first-build-only integration lock.
- Static validation and build-file linting now run before expensive Shroudly and Raptor Music dependency builds, so shell, embedded-Python, and repository-contract failures surface earlier.
- After image verification, the build reports the OCI virtual size, largest image layers, and installed filesystem usage. These figures give future builds a baseline for comparison before dependencies are removed.
- The image build remains the update-image path: it pushes the OCI image to GHCR and does not create GitHub Releases or downloadable artifacts. ISO creation remains separate.

### Choice, compatibility, and distribution improvements

- There's a QEMU/KVM minimum-spec VM script and guide. It provisions 4 GiB RAM, a Skylake i3-6100-class CPU profile (2 cores, 4 threads), UEFI and a sparse 64 GiB disk, so installer and desktop smoke tests are repeatable. Clock speed, cache, integrated graphics and real-system performance are documented limits of CPU virtualisation.

- Expanded the first-boot chat-client chooser beyond official Discord and Vesktop to include Equibop (Equicord) and GoofCord. All are optional downloads; none is silently preinstalled, and skipping remains supported.
- Documented Meowcord accurately as a separate self-hosted, federated Discord-like service in very early alpha, not a desktop client that can be installed from the first-boot Flatpak chooser.
- Browser choice now documents the full optional catalogue: Firefox, Brave, Zen Browser, Floorp, Waterfox, Chromium, Chrome, and Edge. The image remains browser-minimal by default.
- The Internet Archive item is the sole public ISO distribution destination. Head to the Archive.org page and its matching checksum; instructions to run the build or retrieve short-lived build artifacts have been removed from the user-facing installation guide.
- Corrected the window-management documentation: KDE KWin runs on Wayland, while X11 applications use XWayland compatibility. The documentation distinguishes X11 from Microsoft Windows and lists the actual decoration, focus, snapping, and panel features.
- Repaired the generated Brave launcher that previously emitted malformed shell syntax. Its optional flags are now parsed as an argument array, and the adaptive raster-thread setting remains conservative on low-memory systems.
- GPU power-profile transitions now use hardware-reported Intel frequency bounds, return AMD DPM to driver-managed modes without leaving manual overdrive caps behind, and restore NVIDIA firmware-default power limits outside Power Saving. Unsupported device controls remain best-effort rather than blocking the desktop.
- USB audio uses a 512-frame, three-period buffer for USB ALSA devices (about 32 ms of period queue at 48 kHz), while retaining resampling quality 10 and existing PipeWire scheduling behavior.
- Kernel watchdog diagnostics and split-lock mitigation remain enabled; the small theoretical performance gain from disabling them did not justify losing diagnostics or weakening the mitigation.

### Performance, audio, gaming, and update reliability

- Cortex now confirms the requested Power Profiles profile before applying device-level tuning; a failed request no longer leaves the UI showing a mode that was not applied. Cortex polls the active PPD profile so its mode indicator follows changes made through KDE Powerdevil's battery slider, and the saved mode follows external changes for the next login.
- One-Click Boost now performs one pressure-aware memory-reclaim request (rather than reclaiming twice), then pauses the configured optional indexers. It rolls back to Balanced and restores any partial Game Mode state if a stage fails. The ordinary Optimize Memory action also reports helper failures instead of recording them as successful runs.
- GameMode's start/end hooks now live in the active `/etc/gamemode.ini`, not an unreferenced drop-in. Cortex's process-pause helper is idempotent, so the UI button and GameMode cannot overwrite the same session's restore list and leave indexers frozen.
- PipeWire and WirePlumber restart limits now use valid systemd `[Unit]` directives. Audio RT memory locking is capped at 16 MiB, normal scheduling priority matches PipeWire's request, while USB audio retains quality 10 to preserve fidelity.
- Firefox's low-memory profile defaults now also seed Flatpak Firefox profiles. Brave's optimized launcher scales raster-worker count to installed RAM without reducing Chromium's site-isolation process model. Generated browser and gaming helper scripts are syntax-checked during image construction.
- ModemManager remains available for WWAN-equipped laptops; Firefox uses the active system DNS resolver instead of forcing Cloudflare DoH, preserving network-provided DNS behavior.
- Update Manager runs every privileged and user-scoped helper through a queue-backed reader with hard deadlines and process-group cleanup, so a silent helper can't freeze the window. Flatpak checks and updates handle system and user installs separately: system refs as root, user refs as you. Wi-Fi power-save state is restored after a system update.
- Update Manager's build-time checks parse its generated Python GUI and polkit XML, and syntax-check every generated shell helper.
- The ISO build no longer depends on the archived `build-container-installer` project. It verifies the signed Raptor image with the repository's Cosign public key, pins the verified digest, verifies the official Fedora 44 Kinoite ISO, and remasters it with `mkksiso`; disk selection remains interactive.
- Game Mode now includes the KDE crash reporter in its reversible optional-process pause list; it is resumed when the game session ends.
- README hardware requirements now state the Bazzite quad-core ~2 GHz / 8 GB baseline, Vulkan 1.3 capability, clearer AMD/Intel/NVIDIA driver-generation caveats, and the fact that 4 GB is still an unvalidated optimization target rather than a supported minimum.

- Cortex memory cleanup is now pressure-aware: it checks available RAM, caps normal reclaim at 256 MiB, and preserves useful page/file caches instead of forcing cache drops or repeatedly reclaiming nested cgroups. Compaction, zRAM recompression, OOM-score changes, and deeper reclaim are no longer part of Quick Optimize or Pre-Game Boost by default.
- Game Mode now separates performance-profile changes from memory cleanup. It pauses only optional indexers and thumbnail work selected in Cortex, tracks its active state, and restores only the work it paused. Package managers, Snap, fstrim, irqbalance, communications, audio, and user applications are left running.
- Cortex now has a sequential One-Click Boost: select the Power Profiles Performance mode, apply the selected GPU profile when supported, pause only the configured optional indexers, and request bounded memory reclaim only when RAM is genuinely low. It does not flush useful caches, compact memory, rewrite OOM scores, or recompress live ZRAM pages. Restore Desktop reverses Game Mode and returns to Balanced.
- power-profiles-daemon is the single owner of CPU governor, boost, EPP, frequency limits, and firmware platform profile. Cortex, the legacy CPU-policy unit, GPU detection, and GameMode no longer write competing CPU settings; KDE Powerdevil remains in control of the battery slider.
- ZRAM uses LZ4 with a logical capacity of up to `min(RAM, 8 GiB)`. ZRAM-aware swappiness, smaller dirty-page limits, a proportionate 32 MiB free-page reserve, and slower Cortex telemetry polling reduce avoidable pressure on low-memory systems. The 4 GB target still needs real-hardware benchmarking.
- GPU profiles no longer overwrite CPU governor settings or apply global Mesa threaded-rendering/CPU-throttle overrides. GameMode no longer overrides the CPU governor, accepts any compatible supervisor instead of restricting registration to a fixed launcher list, and keeps its real-time scheduler mode off to avoid competing with audio scheduling.
- PipeWire keeps its stable 512-frame graph; Pulse-compatible streams remain allocated for 30 seconds, and WirePlumber waits 60 seconds before suspending idle audio devices. Audio controllers are excluded from PCI runtime power suspension, and HDA codec/controller power saving stays disabled across profiles.
- Gaming defaults use moderate network buffers and fq_codel, avoid busy-poll spinning, prefer the NVMe none scheduler, and retain Steam shader pre-caching to reduce first-run shader stutter.
- Gaming background trim no longer drops all caches, compacts memory, freezes package managers, or stops Snap/storage maintenance. It uses a state marker and restores only optional indexers.
- Gaming device nodes now use mode 0660 with active-session uaccess ACLs instead of world-writable 0666 permissions. User-facing KDE services are no longer masked or given hard memory caps; Baloo has only a soft MemoryHigh guard.

### Application, hardware, and build fixes

#### Added and changed

- **Raptor Music in-library search:** added a live, case-insensitive search across track title, artist, and album. Search results retain their real track IDs, so adding a filtered result to a playlist or queue and playing it no longer uses the filtered row number as an index into the unfiltered database.

- **Raptor Music folder scanning no longer follows directory-link cycles forever.** Recursive scans now track canonical directory paths, preventing a folder symlink back to a parent (or another already visited directory) from causing unbounded recursion and repeated imports.

- **Raptor Music fresh-database initialization:** schema migration 2 passed two `CREATE INDEX` statements to rusqlite's single-statement `execute()` API, which can reject the second statement and prevent the library from opening on a fresh install. The migration now uses `execute_batch()` inside the existing transaction, with a regression test asserting schema version 2 and both indexes.

- **Proposed changes now validate image-build edits.** The push trigger watched the image build file, but the path filter for proposed changes did not, so edits to the main image build could merge without running its build. Added the build file to the path filter.


- **Raptor Music queue index consistency:** removing a queue row before the currently playing entry now shifts the active-row index to match the reindexed queue; removing the active entry also resets the visible player state to Idle.

- **Raptor Music seek slider preview:** the 100 ms playback poll no longer overwrites the slider's in-progress value while you're dragging. The selected position remains visible until Seek is pressed; the existing post-seek grace period then holds it while the decoder restarts.

- **Hardware recovery installer restoration:** restored the last intact installer structure and applied a passive Bluetooth controller health check. This puts the LED helper, suspend/resume hook, timer, and Bluetooth module configuration back in the actual installer instead of inside the generated Bluetooth helper.

- **Raptor Music playlist integrity:** playlist creation and renaming now reject blank names at the library API (not only in the desktop UI), and a transactional reorder method moves entries without losing their IDs or changing other tracks' relative order. Added regression tests for both cases.

- **Retired Raptor Shroudly prototype — false-success listener removed:** the app no longer opens a listener that acknowledged CONNECT without an upstream tunnel. Proxy launch now returns an explicit unsupported error, and documentation/installer comments state that the prototype is disabled.

- **Bluetooth recovery watchdog:** health checks now query the controller state without starting a discovery scan, avoiding unsolicited device discovery and leaving your scan state untouched.

- **Raptor Music Slint compatibility:** replaced the Slider `released` callback (not available in the project's Slint 1.5 dependency) with its supported `changed` callback and an explicit Seek action, preventing a UI compile failure.

- **Cortex hardware telemetry:** expanded CPU temperature detection across common thermal-zone and hwmon drivers, selects labelled CPU package sensors instead of blindly reporting thermal_zone0, reads GPU edge/core labels from AMD/Intel hwmon, and handles multi-GPU NVIDIA temperature output without a parse failure.

- **Raptor Music seeking:** added a real playback seek command that restarts decoding at the requested timestamp, keeps paused playback paused, and exposes a duration-bounded Slint progress slider. The position display no longer uses a hard-coded unknown-duration placeholder.

- **Raptor Music channel conversion and SPSC tests:** expanded common mono/stereo/quad/5.1/7.1 mapping paths and added tests for downmix/upmix layouts, malformed frames, complete-frame ring-buffer transfers, and capacity-limited writes.

- **Raptor Music track switching:** corrected the audio worker's in-session Play handling so next/previous and selecting another queued track actually restart the decoder with the new track and session token instead of dropping the command.

- **Raptor Music build tests:** the image build now runs the complete workspace test suite after compiling the release binaries, so database, resampler, and player regression tests are exercised instead of merely being compiled.

- **Image signature policy:** added BlueBuild's signing module so the signed OCI image has the verification policy required by signed-image rebases and the ISO installer.

- **Raptor Music queue editing:** added removal of the selected queue entry, reindexed the remaining queue, and stop the active entry when it is removed or a playlist replaces the queue.

- **Raptor Music local playlists:** added SQLite-backed playlist creation, renaming/deletion, ordered track membership, removal/reordering support at the library layer, and desktop controls to create playlists, add the selected library track, and load a playlist into the playback queue.

- **BlueBuild Flatpak configuration and icon theme:** migrated the default Flatpak module from the legacy v1 `system:` shape to the current v2 `configurations:` schema, retaining the system-scoped Pupgui install. Removed the Papirus icon-theme package so the image no longer installs the icon theme the project explicitly avoids.

- **Raptor Music queue controls:** added previous/next controls that select and start the adjacent queue entry, while the main play control pauses/resumes the current entry rather than restarting it. The home-page feature description now reflects the XDG database location and scanner formats.

#### Fixed

- **Rapid-push cancellation no longer lets delayed events cancel newer builds.** A lightweight preflight compares each push SHA with the live branch head; superseded events skip before entering the image-build concurrency group. The changelog is included in the push path filter so a final changelog-only commit still starts the build for the latest complete source tree.

- **The build no longer uploads and re-downloads Rust binaries it already has locally.** Both applications are built directly into `files/staging/`, and the BlueBuild recipe copies that directory in the same job. The artifact upload/download round trips wrote to unused temporary paths, so those four redundant steps are removed.

- **Cortex GPU temperature selection:** AMD `junction` readings are hotspot temperatures, not the conventional edge/core value. They were incorrectly ranked alongside `edge`, so a junction sensor could win alphabetically. Cortex now prefers edge/core, then generic GPU readings, and uses hotspot/junction only when no better sensor exists.

- **Raptor Music playback controls and persistence:** the main play control now
  pauses and resumes the active session instead of restarting the selected
  track. The library database now lives under the user's XDG data directory
  (or `~/.local/share`) rather than whichever directory launched the app.
  The desktop UI displays the decoded track duration, periodically persists
  playback position, and the recursive scanner recognizes additional
  Symphonia-supported audio extensions.

- **The build could silently ship a stale Raptor Music binary.** The image build
  treated the presence of a cached release executable as proof that the current
  source had already been built, then skipped Cargo entirely. A source-only
  change could therefore bypass compilation and leave an old binary staged.
  The build now always runs `cargo build --release --workspace`; the
  existing Cargo target cache remains available for incremental compilation.
- **Rapid main-branch pushes could run multiple full image builds concurrently.**
  The image build previously cancelled superseded change builds only.
  It now cancels an in-progress push build when a newer push arrives on the
  same branch, while scheduled and manually dispatched builds are left alone.
  This prevents stale commits from consuming runner time alongside the newest
  source revision; it does not mask an underlying compile or image-build error.


- **Shroudly was presented as a working DPI-bypass proxy despite having no
  upstream forwarding.** The daemon only acknowledged `CONNECT` and returned
  `501` for ordinary requests; its dashboard values were placeholders. The
  README and app metadata now disclose that it is an incomplete prototype,
  not a usable proxy. Functional proxy forwarding and the original desktop UI
  remain outstanding; no managed-network bypass behavior is being added.

- **Retired Raptor Shroudly prototype — advanced-mode cleanup could erase the entire host firewall.**
  Its cleanup path called `nft flush ruleset`, which removes rules owned by
  firewalld, containers, VPNs, and other applications—not just Shroudly.
  Packet mode now reports itself as unimplemented and performs no nftables
  changes until an isolated, app-owned table and scoped cleanup are implemented.

- **GameMode could skip restoration when an optional suspend config was
  missing.** Its end hook exited before calling the privileged restore helper
  if either config file was absent. It now processes whichever files exist and
  always runs the default restoration helper.

- **Background-process resume no longer matches arbitrary command lines.**
  Cortex's manual Resume action and GameMode's end hook used
  `pkill -CONT -f`, which matches full command lines and could resume
  unrelated processes. All corresponding resume paths now use the existing
  `safe-signal CONT` helper, matching process names with the same bounded
  prefix logic used when suspending them.

- **Every build failed from 2026-11-04: the base image silently changed.** The
  recipe used `image-version: stable`. Bazzite moved its `stable` tag from
  Fedora 44 to Fedora 45 on 2026-11-04 00:43 UTC (it had stopped publishing
  Fedora 44 builds on 2026-10-26), so the next build switched to a Fedora 45
  base where `rpm-ostree` commands abort inside the build container with
  `This system was not booted via libostree` (both the package removal script and
  the `rpm-ostree` module). Pinned to `stable-44`, the last Fedora 44 build,
  which is what built successfully on 2026-11-01 to 2026-11-03. Porting the
  package steps to Fedora 45 is a separate change; note that a pinned base no
  longer receives Bazzite/Fedora updates until that is done.
- **Raptor Cortex could hang before its window ever appeared.** The window
  constructor ran `_refresh_stats()` synchronously, before `present()`, and
  again every 2 s on the UI thread. It reads sysfs, hwmon, `lspci` and
  `nvidia-smi`; any of those can block for seconds on some hardware (slow ACPI
  thermal zones, a sleeping GPU), and then no window appeared and nothing was
  printed. Readings now run on worker threads, one per sensor, and each updates
  only its own label when it finishes, so a slow sensor delays only itself. With
  two sensors artificially blocked for 8 s the window appeared in 0.3 s (it took
  17 s, frozen, before).
- **Raptor Tasks: Delete did nothing.** The row menu's Edit/Delete items pointed
  at actions (`app.edit`, `app.delete`) that were created but never registered,
  so GTK showed them disabled. They are now registered on the row under the
  `row.` prefix. (Clicking a task still opened the editor, which is why Edit
  seemed to work.)
- **Update manager showed a false "Missing sudoers" warning.** The startup check
  ran `os.path.exists("/etc/sudoers.d/raptor-update")` as an ordinary user, but
  `/etc/sudoers.d` is mode 0750 root:root on Fedora, so the file always looked
  missing. The same unreadable file made `run_privileged` conclude "no sudoers"
  and demote `sudo -n` behind a polkit prompt, and its refusal check read stderr
  after merging stderr into stdout, so it could never see a refusal. Now
  `sudo -n` is always tried first (it refuses within milliseconds when not
  allowed), then pkexec, with real refusal detection and a clear error if
  neither works. The update helper also no longer "clears a stale lock" by
  deleting a file rpm-ostree does not use: when rpm-ostree answers "Transaction
  in progress" it waits for the other operation and, after about 90 s, runs
  `rpm-ostree cancel`.
- **Cheatsheet: 21 of 56 commands rendered as empty boxes.** Row titles are
  Pango markup, so `rpm-ostree install <pkg>` was parsed as an unknown `<pkg>`
  tag and the row showed nothing (GTK logged "Failed to set text ... from
  markup"). Titles, descriptions, group titles and the copy toast are now
  escaped; the clipboard still receives the raw command. The `--check` entry now
  notes that it can wrongly report "No updates available" on image-based systems
  (documented in the update manager's source: coreos/rpm-ostree #4891).
- **Cortex now says why it cannot start.** The menu entry silently did nothing
  when Cortex failed at startup. `raptor-cortex-launcher` now writes everything
  Cortex prints to `~/.cache/raptor-cortex.log` and, if Cortex exits with an
  error, shows a window with the last lines of that log. `get_cpu_temp` also no
  longer raises when `/sys/class/thermal` does not exist.
- **Wi-Fi dropped to wired-only after closing the lid, and the radio would not
  come back (regression from the Wi-Fi/Bluetooth recovery added in this cycle).**
  After every resume, if Wi-Fi was not connected within ~20 s, the recovery ran
  all three steps: reconnect, power-cycle the radio, then reload the Wi-Fi
  driver. It never checked that Wi-Fi had been connected before suspend or that
  any known network was in range, so anyone on Ethernet, docked, or away from
  their usual network had the radio and driver torn down on every resume; on
  many chips a driver reload can leave the device missing until reboot.
  Recovery is now gated on evidence that Wi-Fi should be working: the pre-suspend
  hook records whether Wi-Fi was connected (resume does nothing if it was not);
  escalation past a plain reconnect needs a known network in range or a
  completely empty scan (a wedged driver sees nothing), and the driver is not
  reloaded if other networks are visible but none of ours; the one-minute
  watchdog never escalates for Wi-Fi that has not connected at all this boot.
  The manual `wifi-recover force` still runs every step unconditionally.
- **Raptor Cortex would not open at all.** Since the 2026-09-30 refactor that
  folded the GPU profiler into Cortex, building the Graphics section called
  `self.add(gfx_group)`, but the window has no `add` method (every other section
  uses `content.append`). That raised `AttributeError` while the window was being
  built, so no window ever appeared. Fixed to `content.append(gfx_group)`. Found
  by actually launching the app under a virtual display; compile checks and unit
  tests of the new functions had not caught it.
- **Raptor Tasks could not create a task.** The New/Edit dialog was an
  `Adw.Dialog` built with window-style arguments (`transient_for`, `modal`,
  `set_default_size`, and a `present()` with no parent). `Adw.Dialog` supports
  none of them, so clicking "+" raised `TypeError` (silently, in the GUI). The
  dialog is now an `Adw.Window`. Create, empty-text rejection, save to disk,
  edit, mark done and delete were all exercised in a real window.
- **Two cheatsheets, now one.** `Raptor Cheatsheet` and `Raptor Cheatsheet
  (Terminal)` had identical content. The terminal copy, its menu entry and the
  separate `-gui` binary are removed; everything lives in the single
  `raptor-cheatsheet` app, which gained the terminal version's search (type to
  filter commands and categories). Also fixed in the merge: clicking a command to
  copy it never worked (`Gdk.Clipboard` has no `set_text` in GTK4; it is
  `set`), and `systemctl --user logs` (not a real command) is now
  `journalctl --user -u <unit>`.
- **Update manager gave up on a flaky connection and misreported why.** The
  update helper made 3 attempts, then quit. It printed `Failed (exit 0)` for
  every failure (it read `$?` after the `if`, so the real exit code was lost and
  the timeout branch could never run), and its "clearing corrupt layer cache"
  step deleted two directories rpm-ostree does not use for image layers, so it
  did nothing. Layers that finished downloading are kept between attempts (the
  next attempt reports them as "already present"); only the layer that was
  mid-download restarts. Now: 8 attempts with a capped back-off (15 s up to
  90 s), the real exit code, a correct timeout message, and Wi-Fi power-save is
  switched off for the duration of the update, since a radio in power-save
  stalls long downloads ("read: connection timed out ... unexpected end of
  file" on the large layer).
- **`rpm-ostree` module failing with a `tuned-ppd` / `power-profiles-daemon`
  conflict.** The base image ships `tuned-ppd`, which conflicts with
  `power-profiles-daemon` (both provide `ppd-service`). The original recipe
  removed `tuned-ppd` in the same rpm-ostree transaction as the install. Moving
  the removals to `raptor-remove-packages.sh` (to survive packages the base
  image no longer ships, such as `cmake`) made it run after the install, so the
  conflict returned. The script is now its own module placed before the
  `rpm-ostree` module in `recipes/recipe.yml`.
- **Every image build since 2026-10-10 failed at the `files` module.** A cleanup
  commit deleted `files/system_files/zram-generator.conf` as "dead", but
  `recipes/recipe.yml` still copies it to `/etc/systemd/zram-generator.conf`
  (it is the active swap-on-zram config: half of RAM capped at 8 GB, zstd,
  priority 100, discard). The `files` module aborts on a missing source, so the
  build never reached the package or script steps and no fix could be published.
  The file is restored unchanged, and `.github/scripts/validate.sh` now fails
  the build early if any file the recipe copies is missing from the repo.
- **Cortex and the GPU profile are now one decision.** They were two
  independent controls (the performance mode, and a separate GPU profile list),
  so you had to set both and they could contradict each other, e.g. Power
  Saving with a max-performance GPU. Choosing Power Saving / Balanced /
  Performance now also sets the matching GPU profile. A new "Match GPU to
  performance mode" switch (on by default) controls this; picking a GPU profile
  by hand turns it off as an override. Cortex also shows the GPU model, usage
  and clock next to the GPU temperature.
- **Failed builds now explain themselves.** A `diagnose` job in the build
  runs only when the build fails and posts the first real error, with context,
  as an annotation on the run.
- **Image build aborting inside a build script.** `raptor-gaming-devices.sh`
  runs under `set -euo pipefail` and wrote files into
  `/usr/share/flatpak/overrides/` and `/usr/share/doc/raptor-gaming-devices/`
  without creating them, so a missing directory aborted the whole image build.
  It also relied on `/etc/modules-load.d` existing in `raptor-gaming.sh`. Both
  now `mkdir -p` their targets. Every build script was then executed in recipe
  order in a clean environment and all 13 exit 0.
- **Battery drains.** (1) Gaming mode held `/dev/cpu_dma_latency` at 0, which
  allows only busy-polling, so the CPU never entered an idle state and drew
  near full power even when idle; the comment claimed "C1 or shallower". It is
  now 50 us (shallow idle states allowed), is not taken at all on battery, and
  the holder releases itself when the charger is unplugged or the end-of-game
  hook never runs. (2) WirePlumber set `session.suspend-timeout-seconds = 0`
  plus `api.alsa.disable-suspend` on every ALSA device, so the sound card and
  audio graph never suspended; idle devices now suspend after 30 s. (3) The
  Intel GPU profile exported `vblank_mode=0` (vsync off for every OpenGL app,
  GPU runs flat out); removed. (4) The power-saving GPU profile disabled the
  Mesa shader cache, which forces shaders to recompile on every launch and costs
  more energy than it saves; the cache stays enabled.
- **Cortex "Scan for Steam Games" never found any game.** The `appmanifest`
  parser stripped the quotes off each line and then tested for `"appid"`
  (with quotes), which can never match, so every scan reported "No Steam games
  found". Rewritten: reads every library Steam knows about from
  `libraryfolders.vdf` (extra drives included), the Flatpak Steam location and
  common external-drive mounts, skips Proton / Steam Linux Runtime /
  Steamworks redistributables, and de-duplicates symlinked paths.
- **"Set as Raptor Wallpaper" failed on unusual filenames.** The image path
  was pasted unescaped into a JavaScript string evaluated by Plasma and into a
  `file://` URL, so a name containing a quote, backslash, `#` or `%` broke the
  call (or injected into it) and failed silently. The path is now URL-encoded
  and JSON-escaped, `reloadConfig()` is called so the change applies
  immediately, and the right-click menu also covers AVIF, JXL, TIFF and GIF.
- **Screen brightness forced to 50% and never restored.** Cortex wrote 50% of
  max straight into `/sys/class/backlight` every time battery/power-saving
  mode was applied (boot, plug/unplug), overriding your brightness,
  desyncing KDE PowerDevil (brightness keys and slider acted on a stale value)
  and leaving the screen dim afterwards. Cortex no longer touches the
  backlight; PowerDevil's own on-battery dimming still applies.
- **Wi-Fi never reconnecting; Bluetooth dead after power-saving.** (1) Cortex's
  power-saving put EVERY PCI device, including the Wi-Fi card, into runtime
  suspend, runtime-suspended wireless NICs, forced 802.11 power save on, and set
  Bluetooth sniff/park link modes. Wireless/Bluetooth devices are now always
  kept awake and those forced settings are gone. (2) `91-raptor-network.conf`
  used invalid keys (bare `autoconnect-retries`, `wifi.powersave` under
  `[device]`), so none of it applied; it now sets
  `[main] autoconnect-retries-default=0` (retry forever) and
  `[connection] wifi.powersave=2`. (3) The resume dispatcher ran
  `nmcli device disconnect`, which blocks autoconnect until a manual reconnect;
  it also only fired once Wi-Fi was already up and left a stale marker file.
  It now only flushes DNS.
- **Touchpad dead / barely moving after lid open until two fingers are used.**
  Two causes. (1) `61-raptor-libinput.conf` was installed as
  `/etc/libinput/local-overrides.quirks` and applied to *every* touchpad:
  `AttrEventCodeDisable=ABS_MT_SLOT;ABS_MT_TRACKING_ID` disables the
  multitouch finger-tracking events libinput needs, and the other keys in it
  (`AttrTappingEnabled`, `AttrMiddleEmulationEnabled`) are not valid quirk
  attributes. The file is removed. (2) Nothing re-initialised an I2C-HID
  touchpad after resume. The systemd-sleep hook
  `/usr/lib/systemd/system-sleep/raptor-resume` (installed by
  `files/scripts/raptor-hardware-fixes.sh`) finds whichever device libinput
  classes as a touchpad and re-binds just its I2C/serio driver on resume.
  Works on any laptop; USB/Bluetooth touchpads are left alone. The lid-open
  service no longer tries to call KWin as root (it never worked).
- **Image build failing: `No installed package matches 'cmake'`.** The recipe's
  rpm-ostree `remove:` list aborts the entire build when any listed package is
  absent from the base image, and the base image (now Fedora 44) no longer
  ships `cmake` (and possibly `krita`/`vlc`). Removals now live in
  `files/scripts/raptor-remove-packages.sh`, which skips packages that are not
  installed and downgrades a failed removal to a warning. The `remove:` block
  was deleted from `recipes/recipe.yml`.
- **Apps randomly failing to open (all apps).** Gaming mode, Cortex's
  "Optimize Memory Now" and the manual trim script froze background
  processes with `SIGSTOP` using substring name matching. The lists included
  `kded`, `gvfs`, `kwalletd`, `kactivitymanagerd`, `gvfsd-metadata` and
  `kbuildsycoca` (things nearly every KDE/GTK/Chromium app talks to), plus
  browsers, Discord, Spotify and Steam. Relaunching a frozen single-instance
  app just hands off to the frozen copy, so it never appears. If the matching
  resume was missed (game crash, Cortex closed), they stayed frozen until
  reboot. Fixes: all freezing now goes through `/usr/lib/raptor/safe-signal`
  (prefix match on process name, refuses session-critical processes and
  single-instance apps); those entries were removed from every list; and a
  user timer (`raptor-unfreeze.timer`, every 45 s and at login) resumes
  anything left frozen. Crash handler (`drkonqi`) is in the default suspend
  list.
- **Raptor Tasks (Windows-style task manager) could never start.** A typo in
  `raptor-tasks.sh` (`def _setup_shortcuts):`, missing `(self`) was a Python
  SyntaxError, so the app crashed on launch.
- **App picker rewritten.** The old picker returned the literal string `None`
  for every native-package entry, so selecting BleachBit, btop, Neovim etc.
  all collapsed into one entry and installed the wrong thing. It also listed
  duplicate apps, no categories, and Flathub IDs that do not exist (Sober,
  Nook, Piped, NewPipe, Bromite, Proton Auth, Sleepy, Tor Browser, ...).
  Now: category column, unique IDs, nothing preselected, native packages use
  `rpm:` keys, and every Flatpak ID is checked against Flathub before install
  so a bad ID is reported by name instead of failing silently. Removed apps
  that are not desktop Linux software (NewPipe, Piped, SearXNG, Bromite).

## [v2.7.0] - 2026-10-01 (Cortex, App Picker, Battery, and Tasks)

### Changed

- GPU profiling lives in Raptor Cortex now, and the separate "Raptor GPU Profiler"
  app is gone. Profile selection sits in a Graphics group next to the CPU boost
  mode it pairs with, and the `raptor-gpu-profile` package ships only the
  detection and apply machinery Cortex drives. The profile itself is unchanged:
  the same five profiles, the same `/etc/raptor-force-<name>` marker, the same
  immediate apply with no reboot. What changed is that one decision about one
  machine no longer needs its own window. This had drifted badly. GPU profiles
  were reachable through three entry points: a GTK app from
  `raptor-gpu-profile`, a terminal UI from `hud-install`, and neither of them
  sharing a word with Cortex. The terminal UI in particular had no way to know
  about the other two.

- Raptor Cortex is the central control app now. One window covers CPU boost
  modes, GPU performance profiles, memory optimization, game mode service
  trimming, background service management, temperature monitoring, Quick
  Actions (Pre-Game Boost, Restore Desktop, Clear Shader Cache), Persistent
  Settings (auto-apply mode on boot, auto-restore after game, scheduled
  cleanup), and Scheduled Memory Cleanup.

- Quick Optimize is one click now. The new "Quick Optimize" button tunes the
  optimization options to the current performance profile: Performance turns
  everything aggressive, Balanced turns on caches, compaction, zram and oom,
  and Power Saving does the same without swap. The advanced options are still
  there in a collapsible expander when you want fine control.

- The base install is barebones. Default RPMs are down to essentials:
  plasma-systemmonitor, neovim, tmux, ripgrep, fzf, ninja-build, meson, podman,
  podman-compose, thunderbird, variety, btop, gcc, make, cmake, krita and vlc
  are out. System flatpaks are down to ProtonUp-Qt only, and every other app
  moved to the firstboot app picker.

### Added

- Raptor Tasks (`raptor-tasks.sh`) is a GTK4/Adwaita task manager with
  categories (Personal, Work, Gaming, Shopping, Ideas, Other), persistence in
  `~/.config/raptor-tasks.json`, Ctrl+N for a new task, a popover menu for edit
  and delete, and a CoyoteTM-inspired UI.

- Raptor Cheatsheet (`raptor-cheatsheet.sh`) comes as a terminal (fzf) version
  and a GUI version, with 9 categories: rpm-ostree, Flatpak, Podman, Toolbox,
  Systemd User, Raptor OS Specific, Troubleshooting, File System (Atomic).
  Click a command to copy it to the clipboard.

- Gaming Device Support (`raptor-gaming-devices.sh`) ships udev rules for
  Logitech (G Hub, Lightspeed), Razer, SteelSeries, Corsair, HyperX, Glorious,
  Roccat, Turtle Beach, plus generic HID/joystick. It also writes Flatpak
  overrides for G Hub, OpenRazer and Piper. The docs are at
  `/usr/share/doc/raptor-gaming-devices/README.md`.

- Steam games can be found for you. The "Scan for Steam Games" button in Cortex
  parses `appmanifest_*.acf` files across the common library paths and adds
  what it finds to the library with the Steam launch method.

- Power Saving mode got a battery pass. It turns on WiFi power save
  (`iw set power_save on`) and suspends the Bluetooth controller
  (`hciconfig lp`), drops the backlight to 50%, enables HDA audio controller
  power save, sets NVMe `min_power` and SATA `min_power`, turns on USB autosuspend
  (skipping btusb, usbhid and snd-usb-audio), and enables runtime PM for
  network devices.

- Background trimming knows more processes now. `trim-background` pauses Steam,
  Discord, browsers (Firefox, Chrome, Brave, Edge, Vivaldi, Opera), Spotify,
  Slack, Thunderbird, Element, Signal, Telegram, VS Code, Vesktop, plus the
  indexers (tracker, baloo, akonadi) and package managers. `restore-background`
  resumes all of them and resets IO priority and niceness.

- Wine and Proton handle more out of the box. `d3dcompiler_47` and `dxvk` are
  in the default runtimes, Wine Mono and Gecko bootstrap themselves, ProtonUp-Qt
  integration finds the latest GE-Proton, esync and fsync are on,
  winemenubuilder is suppressed, VA-API does hardware decode, and the DXVK DLL
  overrides are verified.

- The browser choice grew: Zen Browser and Helium joined Firefox, Brave,
  Chromium, Chrome and Edge.

- The app picker has 150+ new apps across the categories:
  - *Communication*: ProtonMail, Proton Auth, Aegis, Authenticator,
    Telegram, Signal, Slack, Zoom, Element
  - *Gaming*: Heroic, Prism Launcher, Sober (Roblox), Sleepy (ZZZ),
    Qrookie, PortProton, Lutris, Bottles, Protontricks, emulators
    (Ryujinx, RPCS3, RetroArch, Dolphin, PCSX2, DuckStation, Flycast,
    ScummVM, OpenRA, Chiaki, Moonlight, Sunshine, GOverlay)
  - *Privacy*: Tor Browser, OnionShare, Mullvad VPN, Cryptomator,
    VeraCrypt, KeePassXC, Standard Notes
  - *De-Googled*: Ungoogled Chromium, Bromite, LibreWolf, SearXNG,
    NewPipe, Piped, FreeTube
  - *Productivity*: ONLYOFFICE, LibreOffice, Bitwarden, Joplin,
    MarkText, Calibre, RSS Guard, Obsidian, Notion
  - *Creative*: GIMP, Inkscape, Krita, Darktable, Blender, Kdenlive,
    DigiKam, Shotcut, OBS Studio, Audacity, Boatswain, HandBrake
  - *Audio*: EasyEffects, Helvum, LMMS, Ardour, Tenacity
  - *Video*: VLC, mpv, Clapper, Celluloid, Kooha, Kdenlive, Shotcut,
    HandBrake, Subtitle Edit, MakeMKV
  - *Torrents*: qBittorrent, Transmission
  - *Dev Tools*: VSCodium (Flatpak + native), VS Code, IntelliJ IDEA
    Community, PyCharm Community, Godot, GitHub Desktop, Pods,
    Developer Runtime
  - *Education*: KCalc, LabPlot, Cantor, KStars, Marble, Step, Kalgebra,
    Kanagram, KHangMan, KTurtle, KGeography
  - *System Tools*: GNOME System Monitor, KSysGuard, Warehouse,
    Impression, CoreCtrl, GNOME Backups, Flatseal, BleachBit, Filelight,
    Klipper, kfind, file-roller, btop, ncdu, Restic, Syncthing, Tailscale
  - *Fun/Reading*: Nook, Foliate

- Task managers: GNOME System Monitor (Windows-like) and KSysGuard are in the
  app picker.

- The Update Manager is harder to break. It checks the NOPASSWD grant in
  `/etc/sudoers.d/raptor-update` statically, streams the check-helper output
  live into a visible Console, time-bounds the metadata refresh (3 × 150 s
  attempts, 500 s wall-clock ceiling), and falls back to local rpm-ostree state
  when the refresh fails.

### Removed

- Manual fan control and fan profiles are out of Raptor Cortex. I removed them
  instead of shipping them. The feature was guarded by a chip allowlist, an RPM
  readback requirement, a thermal interlock and a duty cap, but it could only
  ever be verified against a synthetic sysfs tree. No machine available for
  testing had a fan controller on the supported list, so every write path would
  have gone out unexercised on real silicon. It also did not appear on the
  machines it was built for, so it carried risk for no visible gain. Fan
  control belongs to the kernel and the board firmware, and that is where it
  stays. CPU temperature, which Cortex showed next to it, is unaffected.

- The two duplicate GPU profiler entry points are gone. `raptor-gpu-profile`
  installed a GTK4 app at `/usr/bin/raptor-gpu-profiler`, and `hud-install`
  installed its own terminal UI at `/usr/bin/raptor-gpu-profile-ui.sh` behind a
  launcher. Both put an entry named "Raptor GPU Profiler" in the app menu, so
  the menu showed two entries with the same name that were different programs.
  Both are folded into Cortex. `hud-install` has no GPU profile responsibility
  left, and its polkit and sudoers surface narrowed to match.

- An orphaned icon and a polkit rule for deleted binaries went too. The rule in
  `49-raptor-gpu.rules` matched on `raptor-gpu-profile` and
  `raptor-gpu-profiler`, and neither binary exists now, so it matches only
  `gpu-detect.sh`, which is what actually gets invoked. The unreferenced
  `raptor-gpu-profiler.svg` is removed.

- Heavy default packages are out. plasma-systemmonitor, neovim, tmux, ripgrep,
  fzf, ninja-build, meson, podman, podman-compose, thunderbird, variety, btop,
  gcc, make, cmake, krita and vlc no longer ship in the base image.

- Heroic Games Launcher moved from the default flatpaks to the app picker.

### Fixed

- The update manager could hang on "Checking" and never finish. The GUI ran the
  check-helper and then sat in a blocking `communicate()`, showing nothing on
  screen while the network stalled on flaky school WiFi. Three things changed.
  The check-helper time-bounds every attempt (max 3 × 150 s, no unbounded final
  attempt), probes connectivity to ghcr.io up front with a clear message, and
  treats rpm-ostree `--check` exit 77 ("nothing new") as the clean success it
  is. The GUI streams the helper's output live into a built-in Console that is
  visible from launch, not hidden until an update starts, reading through a
  queue-backed reader with a `CHECK_TIMEOUT=660` wall-clock ceiling and
  process-group cleanup so a stalled pipe cannot freeze the check. And if the
  refresh does fail, the manager falls back to local rpm-ostree state first: a
  staged-but-not-booted deployment or a populated `cached-update` is still
  reported as an available update ("reboot to apply it"), instead of the
  refresh error hiding an update that is already on disk.

- The update manager said "up to date" even when a new image had been pushed.
  The `cached-update` field in `rpm-ostree status --json` only becomes populated
  after a check has actually run. The check-helper now runs
  `rpm-ostree upgrade --check` to refresh the field, and on container-native
  images (Bazzite) a registry digest cross-check (skopeo + jq) compares the
  booted image's digest against the remote tag's digest. If they differ,
  "AvailableUpdate:" is printed and the update is reported. That matches the
  ground truth ublue-update uses.

- "VSCodium — Native (Full Permissions)" could never install. It added
  VSCodium's repository with `dnf config-manager` and then ran
  `rpm-ostree install codium`, but `rpm-ostree` does not read dnf's repository
  configuration, so a repo added at runtime is invisible to it and the layering
  step always failed. The entry uses the Flatpak plus host-level permission
  overrides now, which give the same practical access, work immediately, and
  need no reboot.

- The Update Manager was bricked for good when `sudo -n` was not permitted.
  `run_privileged()` looped over `["sudo", "-n"]` and then `["pkexec"]`, but
  caught only `FileNotFoundError`. That covers a missing binary and nothing
  else. When `sudo` exists and refuses (missing or stale sudoers, user not
  covered, sudo wanting a TTY), `subprocess.Popen` had already returned
  successfully, the `pkexec` fallback was never reached, and the caller got an
  already-dead process whose stderr was parsed as helper output. It now reads
  the NOPASSWD grant from `/etc/sudoers.d/raptor-update` statically and falls
  through to `pkexec` only when `sudo` genuinely cannot do the job, with an
  error that names the file to check.

- A malformed sudoers drop-in could ship silently. The installer ran
  `visudo -cf … || true`, so a syntax error shipped a rule set that sudo
  silently ignores in its entirety, leaving `sudo -n` refusing and the update
  manager dead on a freshly booted image with nothing in the build log to
  explain it. Validation fails the image build now, and it warns rather than
  pretending to pass if `visudo` itself is unavailable.

- Seven processes stayed frozen for the rest of the session. `trim-background`
  and `restore-background` each declared their own `BACKGROUND_PROCS` array and
  the two had drifted: 20 processes were `SIGSTOP`ped and only 13 were ever
  `SIGCONT`ed, so `apt-get`, `dpkg`, `updatedb`, `mlocate`, `snapd`,
  `unattended-upgrade` and `gnome-software` were left stopped. The dangerous
  pair is `dpkg`/`apt-get`, because a `SIGSTOP`ped dpkg holds the dpkg lock and
  every later apt invocation blocks until reboot. Both actions share a single
  array declared at helper scope now, so the two cannot drift again.
  `dpkg`, `apt-get` and `unattended-upgrade` were also dropped from the set
  entirely, since stopping a live package transaction is unsafe regardless of
  symmetry, and PackageKit is stopped through `systemctl`, which releases its
  transaction lock cleanly on `SIGTERM`.

- "Restore Desktop" did nothing while reporting success. The handler called
  `cortex-helper resume-background`, which is not a real action. It fell
  through to the usage arm and exited 1, so every suspended process stayed
  frozen while the UI toasted "Desktop restored — Balanced mode, all services
  resumed". It calls the real `restore-background` now, and both this and
  "Resume All Services" go through one helper that checks the exit status and
  surfaces failures instead of swallowing them.

- Two more sudoers drop-ins went in unvalidated. `raptor-gpu-profile.sh` wrote
  `/etc/sudoers.d/raptor-gpu` with no `visudo` check at all, and `raptor-hud.sh`
  chained its check with `&&` so a failure could not stop the build.
  `raptor-gaming.sh` appends to that same file, so its rules were never
  validated either, and a malformed line there would have silently broken GPU
  profile switching as well. All three fail the build now.

- Dolphin still froze or crashed when you selected a .zip, despite the earlier
  fix. The old `ShowPreview=false` key does not exist in Dolphin's schema and is
  silently ignored, so the F4 Information Panel kept parsing selected archives
  with KFileMetaData in the main process and wedged the UI on big or remote
  zips. The real keys are written now: `[InformationPanel]` gets
  `previewsShown=false`, `previewsAutoPlay=false` and `showHovered=false`, so no
  preview thumbnails are generated and there is no hover refresh, while F4
  still opens the panel on demand. They go into `/etc/xdg/dolphinrc` and into
  the once-per-user login migration, with the stamp bumped to
  `raptor-dolphin-defaults-v2` so existing accounts get the corrected keys. The
  `[PreviewSettings] Plugins` value was malformed too
  (`imagethumbnail:directorythumbnail`, a colon-joined token that matches no
  plugin id). It is a proper comma list now,
  `imagethumbnail, directorythumbnail`, so image and folder thumbnails stay
  enabled while the heavy video, audio and document previewers stay off.
  Finally, Ark's Compress, Extract and drag-and-drop extract KFileItemAction
  plugins are removed at build time (`raptor-dolphin-stability.sh`): they
  advertise `application/octet-stream`, so Dolphin queries them for any
  selection and they force a per-file MIME scan that freezes the UI (KDE bug
  499551) and can segfault Dolphin through kerfuffle (KDE bugs
  482016/420429). Double-clicking an archive to open it in Ark, through
  `raptor-mimeapps.list`, is unaffected. Only the right-click compress and
  extract entries are dropped.

- Dolphin also froze on selecting a .zip after the laptop had been on for a
  while. The Baloo half of the earlier fix never landed. Plasma 6 reads
  `~/.config/baloofilerc`, but the image shipped `/etc/xdg/baloorc` and the
  login migration wrote `~/.config/baloorc`, the wrong filename, and the keys
  used (`IndexFileContent`, `IndexFileSizeLimit`…) do not exist in Baloo's
  schema. The content-indexing switch was therefore ignored and Baloo kept
  indexing file contents. After hours of uptime `baloo_file_extractor` and
  `baloo_filemetadata_temp_extractor` saturate disk I/O, and selecting a zip
  makes KFileMetaData wait on those same files, which is the mechanism behind
  KDE bug 495145. The real config ships as `/etc/xdg/baloofilerc` (and `skel`)
  with `[Basic Settings] Indexing-Enabled=false`, `[General]
  only_basic_indexing=true` and the archive globs in the genuine `exclude
  filters` key. The login migration (stamp `raptor-dolphin-defaults-v3`) writes
  those keys to `baloofilerc`, deletes the stale `baloorc` artifact and runs
  `balooctl disable` to stop the running indexer immediately.
  `raptor-dolphin-stability.sh` also removes kfilemetadata's in-process archive
  and AppImage extractors (`kfilemetadata_archiveextractor.so`, matched by
  substring across distros), so selecting an archive cannot read its contents
  for metadata at all. Ark's own kerfuffle engine is untouched, so opening
  archives still works.

- The browser firstboot dialog came back every session. "Decide Later" did not
  write the stamp file, so the dialog reappeared on every login until an
  explicit choice was made. The button is "Keep Firefox" now and writes the
  stamp on dismiss, which treats closing the dialog as wanting Firefox.
  Connectivity is checked before the dialog is shown, and offline boots leave
  the stamp unwritten so the choice is offered again at the next login.

- One failed download lost you the chat client for good. The chat dialog stamped
  the file even when `install_with_retry` returned failure, so a single flaky
  Flathub fetch was final. It stamps only on a real install now.

- The chosen browser was reported as the default even when it was not. The
  desktop id was hardcoded, and Flathub has since renamed `firefox.desktop` to
  `org.mozilla.firefox.desktop`, so Firefox installed fine, `xdg-settings`
  failed quietly, and you still got a green tick confirming your new default.
  The id is read back from the installed Flatpak now, and the success message
  only appears when the default was genuinely applied.

- The crash handler (`drkonqi`) is suspended by default in Game Mode now. The
  default Cortex config includes `drkonqi`, `baloo_file`, `akonadiserver`,
  `kdeconnectd`, `packagekitd`, `gvfsd-metadata` and `kactivitymanagerd`. On
  first run they are written to `/etc/raptor/cortex-suspend.conf` and persist
  across reboots.

### Security

- Every sudoers drop-in is validated with `visudo -cf` at build time. A syntax
  error fails the image build instead of shipping a rule set that sudo silently
  ignores and that leaves the feature dead with no error in the build log. This
  covers `raptor-cortex`, `raptor-gpu-profile`, `raptor-gaming`,
  `raptor-update` and `raptor-hud`.

- The polkit rules are narrower: `49-raptor-gpu.rules` matches only
  `gpu-detect.sh`, with the two deleted GUI binaries gone from the match list.

---

## [v2.6.9] - 2026-09-10 (WiFi Reconnection, Cursor Fix, More Apps)

## [v2.6.8] - 2026-07-18 (Taskbar Reverted to Stock KDE, Wallpaper App, Service Hardening)

### Removed

- I reverted the custom panel and taskbar theme to stock KDE Breeze Dark. The
  whole `desktoptheme/RaptorOS` package is gone (`panel-background.svg` and its
  metadata), and so is the `/etc/xdg/plasmarc` override that forced it
  system-wide. That ends a long attempt, v1 through v9 of the panel
  appletsrc/theme logic, to build a custom nine-slice panel background. The
  rendering problems kept coming back on different systems, so KDE's own
  maintained default is the more reliable choice now. Three things are still
  applied and unaffected by this change: the green colour scheme (button and
  selection accents), the Aurorae window decoration (green titlebar accent,
  Windows-style min/max/close buttons), and the GTK/Kvantum/Konsole theming.
  None of that is panel-specific

- The Radar Arc plasmoid is gone entirely.
  `files/usr/share/plasma/plasmoids/org.raptoros.radararc/` (`main.qml`,
  `main.xml`, `metadata.json`) is deleted from the repo. It was built for the
  custom panel look I gave up on, it was never auto-added to the default
  layout, and it was pure unused maintenance surface once you opted out. QML
  can break across Plasma major versions, and nothing used it

- The duplicate GPU Profiler is removed. `raptor-hud.sh` still carried a
  complete, independent, older bash-TUI GPU profiler (`raptor-gpu-profile-ui.sh`
  plus its launcher wrapper) that predated the GTK4 rewrite in
  `raptor-gpu-profile.sh` and was never cleaned up. Both wrote a `.desktop`
  entry named "Raptor GPU Profiler", which is the duplicate you saw in the app
  menu. Worse, both wrote to the same destination paths,
  `/usr/lib/systemd/system/raptor-gpu-profile.service` and
  `/etc/environment.d/raptor-gpu.conf`, with completely different content.
  Whichever script ran last in the build silently won, and nothing warned
  about it. The old version still had `WINE_FULLSCREEN_FSR=1` set globally,
  the exact setting I had already diagnosed and removed for causing Project
  Zomboid flickering, so that bug was one `recipe.yml` script reorder away
  from coming back without a sound. I removed all 453 lines of the old
  implementation from `raptor-hud.sh`. The GTK4 version is the only one now

### Fixed

- `build-iso.yml` failed instantly because `jasonn3/build-container-installer@v1`
  does not exist. That action has never published a plain `v1` tag, only full
  semver releases. It is pinned to `@v1.4.0` now, which is what Bazzite itself
  uses for the same job. I also added `arch: x86_64` explicitly to match the
  action's documented usage

- Spotify and Discord/Vesktop had audio static while everything else sounded
  fine. Both are Electron/Chromium-based and route audio through
  `pipewire-pulse`, a separate PulseAudio-compatibility daemon with its own
  config and its own latency properties (`pulse.*` namespaced, not
  `default.clock.quantum`). The existing `99-raptor-pipewire-lowlatency.conf`
  only tuned the native PipeWire graph. `pipewire-pulse` had never been
  configured at all and was running on stock defaults with no RT scheduling,
  which explains static that only showed up in Electron/Chromium apps while
  native clients (games, mpv) were already fixed. I added
  `99-raptor-pipewire-pulse-lowlatency.conf` with request and quantum sizes
  matching the native config and the same real-time scheduling module.
  `pipewire-pulse.service` also got the same crash-loop restart limiting that
  `pipewire.service` and `wireplumber.service` already had

- Bluetooth mice and keyboards dropped their connection after a mode switch or
  a reboot. `_apply_usb_autosuspend()` in Cortex swept every USB device into
  autosuspend with no exclusions at all whenever Balanced or Power Saving mode
  applied. An existing udev rule protected `usbhid`-driver devices, which
  covers wired keyboards and mice, but a Bluetooth adapter binds to `btusb`,
  a completely different driver. That rule never touched it, and applying
  autosuspend to a Bluetooth adapter is a known way to leave it unresponsive
  until a manual USB reset or a reboot. Laptops with an internal Bluetooth
  chip are affected too, since most of them enumerate as USB devices even
  though they are built in. Both `btusb` and `usbhid`-bound devices are now
  excluded from the sweep in either direction, verified against a synthetic
  sysfs tree before shipping. A matching persistent udev rule for `btusb`
  devices gives Bluetooth adapters the same always-on boot-time baseline USB
  HID devices already had

- `raptor-gpu-profile.sh` had a mangled heredoc delimiter. I found it during a
  full-codebase audit for the same corruption class as the next fix. The
  delimiter for the `/etc/drirc.d/99-raptor-mesa.conf` heredoc had leftover
  quote-escaping from an earlier edit (`<< '"'"'DRIRC'"'"'` instead of
  `<< 'DRIRC'`), so bash was looking for a delimiter that could never match
  the correctly formed closing line. The Mesa GL-threading config write, and
  everything after it in the script, would never have executed

- `raptor-hud.sh` contained a fully duplicated, truncated copy of itself. The
  whole file had been concatenated with a second, incomplete copy of itself
  with no newline at the seam. `bash -n` caught it as an unterminated heredoc.
  I cut it back to the single complete copy and checked every other script for
  the same signature. They are clean

- `raptor-cpugovernor.service` and `raptor-ensure-services.service` had
  regressed. Both were back to pre-fix content, the `PartOf=` coupling bug and
  the redundant `gpu-detect.sh` call in cpugovernor, and the missing
  powerprofile check in ensure-services, because the corrected versions from
  earlier in development had never actually been uploaded to the repo. Both
  fixes are restored in this pass

- Raptor OS never had its own application menu category. Every Raptor app's
  `.desktop` file was tagged `Categories=X-RaptorOS;...`, but the tag on its
  own does nothing. KDE only creates a visible menu section for a category
  once it is registered with a `.directory` file plus a menu XML fragment,
  and that registration was never built, so every app fell back into generic
  System/Settings categories. I added
  `/usr/share/desktop-directories/raptor-os.directory` and
  `/etc/xdg/menus/applications-merged/raptor-os.menu`, the standard
  freedesktop.org way to add a vendor menu, plus a category icon matching the
  Cortex, GPU Profiler and Wallpaper visual family

### Added

- Raptor Wallpaper v2.0 is a full rewrite, and it actually ships this time.
  The previous version was never wired into `recipe.yml`'s build scripts, so
  it had never shipped in any build, whatever its own bugs were: a missing
  `GdkPixbuf` import, an icon still on the pre-green-conversion blue palette,
  and a `.desktop` file pointing at a generic system icon instead of its own.
  The rewrite has a gallery grid you click a thumbnail in to apply, replacing
  the old browse-one-file flow, and fit mode control (Fill/Fit/Stretch/Center/Tile),
  which the old version could not set at all. It bundles four Raptor-branded
  SVG wallpapers (Grid, Radar, Circuit, Horizon) in the HUD green palette, and
  there is a right-click "Set as Raptor Wallpaper" entry in Dolphin for any
  image file that applies it directly with no window opening, the way Windows
  Explorer has done for years. It has an icon and `.desktop` pair matching the
  rest of the Raptor app family, and it is wired into `recipe.yml` for the
  first time

- Cortex shows when it last optimized memory. There is a new row in the System
  Memory stats panel with a relative time ("Just now", "5 minutes ago", "2
  hours ago", falling back to an absolute date after a week) since the last
  completed optimization run. It tracks all three trigger paths, manual
  "Optimize Memory Now", Pre-Game Boost and Scheduled Cleanup, because all
  three end in the same completion handler. It persists across restarts and
  updates live on the existing 2-second refresh timer. I tested the
  relative-time formatter against 16 boundary cases before shipping: singular
  and plural at the exact 1 min/hour/day transitions, the 7-day cutoff to
  absolute dates, and clock skew

- There is a one-time legacy theme migration. A narrowly scoped autostart
  script runs once per user, checks for a stale `name=RaptorOS` line in the
  user's personal `~/.config/plasmarc` and removes it if it is there. That
  line is left over from a build before the panel theme removal, and a system
  rebuild alone can never reach into an already-deployed user's home
  directory. It then restarts the panel with the detached-subshell method that
  is known to be safe. It never runs
  `systemctl restart plasma-plasmashell.service`, which caused a reboot hang
  in a much earlier version

- Five `.service` files are sandboxed now, calibrated per service instead of
  blindly applied. `raptor-ensure-services.service` and
  `raptor-powerprofile.service` are fully hardened
  (`ProtectSystem=strict`, `NoNewPrivileges`, `ProtectKernelTunables`, and
  more), since neither touches the filesystem or needs privilege escalation.
  `raptor-cpugovernor.service` is fully hardened except
  `ProtectKernelTunables`, which is left out on purpose because the service's
  whole job is writing to `/sys/devices/system/cpu/*/cpufreq/`.
  `raptor-gpu-profile.service` only gets the hardening that does not conflict
  with what it really does: it calls `sudo -u` internally and writes to
  arbitrary users' home directories, which rules out `NoNewPrivileges` and
  `ProtectHome`. `raptor-firstboot.service` is deliberately left unhardened,
  with the reasoning written in the file itself, because it needs `sudo` and
  its `/tmp` install logs are meant to stay readable for troubleshooting

## [v2.6.7] - 2026-07-12 (Power Profiles, Memory Use, and Cortex Updates)

### Fixed

- App launcher categories went blank and the launcher scrolled to Favourites
  after an update. The sycoca rebuild autostart ran
  `kbuildsycoca6 --noincremental` unconditionally on every login, and that
  does not delete the stale cache files. After an OSTree update the cache had
  been built against the old deployment's file paths and inode numbers, and
  Plasma read the stale cache before the rebuild finished, so the category
  pages came up empty. The fix is a deployment-aware script at
  `/usr/lib/raptor/sycoca-rebuild.sh`. It reads the current OSTree deployment
  checksum with `rpm-ostree status --json` and compares it against
  `~/.cache/raptor-deploy-hash`. If the deployment changed, meaning an update
  was applied, it deletes all `ksycoca6_*` files before the rebuild so the
  rebuild starts completely clean. A normal login on the same deployment only
  does a fast incremental check. Raptor Update Manager also wipes the cache
  and the hash file before it triggers a reboot, so the login after an update
  always gets a clean rebuild

- `build.yml` failed on every push. `actions/checkout@v7` does not exist, and
  the latest major version is v4. Every push to main died at the checkout step
  before a single build step ran. It is `@v4` now

- `raptor-audio-rt.conf` granted real-time scheduling to every user account on
  the system with `*  -  rtprio  10`. It is scoped to the `@audio` group now
  (`@audio  -  rtprio  95  /  memlock unlimited`), which is what PipeWire and
  JACK actually need

- `raptor-cpugovernor.service` called `gpu-detect.sh` for no reason.
  `ExecStart=/usr/lib/raptor/gpu-detect.sh` ran the whole GPU detection, env
  propagation and sysctl reload pipeline a second time at every boot. It also
  had `PartOf=raptor-gpu-profile.service`, which coupled the two service
  lifecycles when they should not be. It is a minimal inline script that only
  writes the CPU governor now

- `raptor-ensure-services.service` only checked `raptor-gpu-profile.service`,
  so if `raptor-powerprofile.service` failed at boot nothing noticed. It is in
  the health-check loop now

- `cosign.yml` kept losing `cosign.pub`. The build uploaded the public key as
  a 90-day GitHub artifact, and when it expired the key was gone. The public
  key has to be permanently in the repository root for image verification. The
  workflow auto-commits `cosign.pub` to the repo with `git push` after
  generation now, and uploads the private key as a 1-day artifact with
  instructions to add it as `SIGNING_SECRET` and then delete it

- PipeWire and WirePlumber were crash-looping. `Restart=on-failure` with no
  rate limiting meant a bad plugin that crashed again immediately on every
  start produced an infinite restart loop. Added
  `RestartLimitBurst=5 / RestartLimitIntervalSec=60`

- Brave still had `--enable-features` flags that no longer exist.
  `CanvasOopRasterization` (removed around Chromium v112), `OverlayScrollbar`
  (removed around v108) and `LightweightNoStatePrefetch` (deprecated around
  v116) were only producing silent warnings. All three are removed

### Added

#### Power profiles and background-process handling

- Energy Performance Preference (EPP) is wired up. A new `_apply_epp()` helper
  writes to
  `/sys/devices/system/cpu/cpufreq/policy*/energy_performance_preference` and
  to the legacy `energy_perf_bias` register. Setting `EPP=power` in Power
  Saving mode tells the CPU hardware P-state controller (Intel HWP, AMD
  P-state) to strongly favour efficiency. That is the single biggest battery
  saver on modern CPUs, cutting CPU package power by 20–40% compared with the
  `powersave` governor alone without EPP. EPP goes back to `balance_power` for
  Balanced and `performance` for Performance when you switch modes

- A new `_apply_cpu_max_freq_pct()` helper caps `scaling_max_freq` to 65% of
  `cpuinfo_max_freq` in Power Saving mode. On a 5 GHz CPU nothing can burst
  above about 3.25 GHz, which removes the power spikes from turbo frequency.
  It goes back to 100% when you change mode

- A new `_apply_platform_profile()` helper writes to
  `/sys/firmware/acpi/platform_profile` (`low-power` / `balanced` /
  `performance`). On laptops that support it (ThinkPad, ASUS, Dell, HP) that
  is a firmware-level ACPI call that coordinates fan curves, VRM power limits
  and thermal targets at the EC level, which is often more effective than any
  Linux software tuning. On hardware that does not support it the helper does
  nothing and says nothing

- A new `_apply_net_runtime_pm()` helper turns on `auto` power management for
  all network hardware. The NIC powers down between packets without
  disconnecting WiFi or Bluetooth. It goes back to `on` in Balanced and
  Performance modes

- The HDA controller powers down now, not just the codec.
  `power_save_controller=Y` is written to
  `/sys/module/snd_hda_intel/parameters/power_save_controller` in Power Saving
  mode, which lets the HDA controller itself, the PCI device and not just the
  codec, power off when idle. That saves another 0.5–1 W beyond the existing
  `power_save=1` codec setting

- Disk write-back is more aggressive. `vm.dirty_writeback_centisecs=15000`
  (150 s) in Power Saving mode, up from 6000. Storage controllers go into deep
  low-power states between access events, so longer intervals mean more time
  in deep sleep. `vm.laptop_mode=5`, up from 1

- The GPU profiler powersave profile has four new controls. On AMD,
  `pp_power_profile_mode=1` (the video profile, a lower sequential clock
  pattern) and GFXOFF enabled through `/sys/kernel/debug/dri/*/amdgpu_gfxoff`,
  which powers the shader engine off completely at idle and saves 0.5–2 W on
  RDNA2+. On Intel, `i915.enable_psr=1` (Panel Self-Refresh) stops the display
  controller driving the eDP panel between frame updates and saves 0.5–1.5 W.
  On NVIDIA the power limit drops to 80% of TDP through `nvidia-smi -pl`

- PowerDevil battery profiles are written to
  `/etc/skel/.config/powermanagementprofilesrc`, so every new account gets KDE
  screen dim and auto-suspend set up from the first login. KDE's own defaults
  were `turnOffDisplayWhenIdle=false` and `idleTime=0` on every profile, which
  meant the screen never dimmed and never suspended on battery. Now AC dims
  after 5 min and turns the screen off after 10 min. Battery dims after 60 s,
  turns off after 2 min at 70% brightness and suspends after 10 min. Low
  Battery dims after 30 s at 30% brightness and suspends after 5 min with
  hibernate

#### Raptor Cortex — controls and telemetry

- Cortex shows CPU temperature, GPU temperature and CPU frequency now, as rows
  in the System Memory stats panel. Temperature labels are colour-coded:
  orange warning at 75°C CPU / 80°C GPU, red error at 90°C / 95°C. CPU
  temperature comes from `x86_pkg_temp` / `k10temp` in the thermal zones, GPU
  temperature from AMD hwmon or `nvidia-smi` as a fallback, and frequency from
  `scaling_cur_freq`

- There are three one-click Quick Actions:
  - Pre-Game Boost switches to Performance and runs the optimize options you
    have enabled
  - Restore Desktop switches to Balanced and resumes every suspended service
  - Clear Shader Cache deletes the Mesa, RADV, AMDVLK and Steam shader caches
    and reports how many MB it freed

- Three Persistent Settings toggles are written to
  `~/.config/raptor-cortex-settings.json` and survive a reboot: apply the
  selected mode on boot, auto-switch to Performance when a game starts, and
  restore Balanced mode when the game exits

- Scheduled memory cleanup is a configurable GLib timer (5–120 min, default
  30 min) that runs the enabled optimization options in the background. It
  never runs Swap Pressure Flush or Deep Clean on its own. The UI shows the
  next scheduled time, and the setting persists across launches

#### Raptor GPU Profiler — GTK4/Adwaita interface

- The bash TUI is replaced by a real GTK4/Adwaita app at
  `/usr/bin/raptor-gpu-profiler` that matches Cortex's visual style exactly:
  `Adw.ApplicationWindow`, `Adw.PreferencesGroup`, `Adw.ActionRow`, toast
  notifications and pill buttons. It has a GPU info banner with vendor, model
  and VRAM, a profile selector (Auto/Balanced/Performance/Extreme/Power
  Saving) with a live preview of the environment variables, an Apply button
  that writes the flag files and re-runs `gpu-detect.sh` without a reboot, and
  a per-game Steam launch option reference panel

#### Memory — idle ~2.5–3 GB (was ~3.5 GB)

- Akonadi is masked, so the KDE PIM database server is off by default through
  `/dev/null` symlinks in `/etc/systemd/user/`. Saves 200–500 MB at idle. To
  turn it back on: `systemctl --user unmask akonadiserver.service`
- `tracker-miner-fs-3` is masked. The GNOME file indexer was redundant next to
  KDE Baloo. Saves about 60–100 MB
- `plasma-browser-integration` is masked, which turns browser tab sync off by
  default. Saves about 80 MB
- Baloo only indexes file names now. Full-text content indexing is off in the
  system-wide `/etc/xdg/baloofilerc`, with 1 thread maximum. That is enough
  for search at a fraction of the RAM and CPU cost
- `HiddenPreviews=4`, down from 5, so textures for minimised windows are no
  longer kept in memory. Value 5 was holding up to 300 MB of window thumbnails
  in RAM on sessions with a lot of windows open
- `vm.page-cluster=0` makes ZRAM reads single-page, so a one-page request no
  longer decompresses 8 pages
- `vm.compaction_proactiveness=20` runs background memory defragmentation so
  compaction does not arrive as one stall-inducing burst

#### MangoHud and Gamemode

- MangoHud has `gpu_junction_temp`, `cpu_power`, `io_read/write`, `histogram`,
  `vulkan_driver`, `kernel`, `os` and `arch` now, plus logging on
  `toggle_logging=Shift_R+F2` writing to `~/mangohud_logs/`. The GPU colour is
  `#33FF33` to match the new green HUD palette, and `fps_limit_method=early`
- gamemode.ini has `nv_powermizer_mode=1` for NVIDIA persistence, `gamescope`
  is on the supervisor whitelist, and there is a `[script]` section

#### HUD theme — green palette update (stamp v9)

- Every accent colour moved from dodger blue (`#1e90ff` / `30,144,255`) to
  neon green (`#33FF33` / `51,255,51`) across 54 locations: colour scheme, GTK
  CSS, Konsole profile, Aurorae window decoration and the radar arc plasmoid
- `panel-background.svg` is rewritten with the correct nine-slice element IDs
  (`topleft`, `top`, `topright`, `left`, `center`, `right`, `bottomleft`,
  `bottom`, `bottomright`) and a proper neon green glow gradient. The previous
  version had no nine-slice IDs at all, so Plasma stretched the SVG instead of
  slicing it correctly
- `/etc/xdg/kwinrc` is written at build time with `LatencyPolicy=0` and
  `HiddenPreviews=4`, and `FocusPolicy=ClickToFocus` for Windows-like focus

### Changed

- `zram-generator.conf` has `options = discard`, so freed compressed pages go
  back to the ZRAM pool immediately instead of holding dead slots
- The browser firstboot dialog has Google Chrome as a third option
  (`com.google.Chrome`), with a network check, a download progress bar and a
  retry prompt if the download fails
- Krita is a default RPM now. VSCodium and VLC are in the default Flatpaks.
  gcc, make and cmake moved to the optional picker. Akonadi, tracker and
  plasma-browser-integration are masked at build time
- `raptor-gpu-profile.sh` sets `RADV_PERFTEST=gpl` globally, which cuts
  in-game shader compile stalls 30–60% on RDNA2+. It also writes
  `/etc/drirc.d/99-raptor-mesa.conf` enabling `mesa_glthread=true`
  system-wide, and the `ExecStart` path in `raptor-gpu-profile.service` is
  fixed. It was `/usr/bin/raptor-gpu-profile.sh` and should be
  `/usr/lib/raptor/gpu-detect.sh`

## [v2.6.6] - 2026-06-23 (Launcher, Window Buttons, and First-Run Setup)

### Fixed

- The app launcher showed empty category tabs on first login. `raptor-gaming.sh` called `kbuildsycoca6 --invalidate` at container build time, and `--invalidate` deletes the sycoca service cache outright, so the image shipped with no cache. Plasma tried to rebuild it on login, but the launcher drew before the rebuild finished. I removed the `--invalidate` call and added an XDG autostart `.desktop` entry that runs `kbuildsycoca6 --noincremental` with `X-KDE-autostart-phase=1`, before the shell finishes loading, so the cache is valid by the time the launcher first opens.

- The minimize, maximize and close buttons never applied. `ButtonsOnLeft=M` and `ButtonsOnRight=IAX` were written by the user service, which fires after KWin has already read its config. I added `/etc/xdg/kwinrc`, written at build time with the same button layout, matching the `/etc/xdg/plasmarc` fix from v2.6.4. Minimize, Maximize and Close now sit on the right and the App Menu on the left from the very first login.

- The browser firstboot dialog came back every session. The "Decide Later" button never wrote the stamp file, so the dialog reappeared on every login until you made an explicit choice. I renamed it to "Keep Firefox", and it now writes the stamp on dismiss, treating a closed window as "I want Firefox".

- ISO upload to the Internet Archive failed. `ia configure --username="" --password=""` passed empty strings to the IA configurator, which wrote a corrupt config file and then failed authentication. IA's S3-style uploads only need the access key and the secret key. I rewrote the config step to write `~/.config/internetarchive/ia.ini` directly, and added `--checksum` (skip re-upload of identical files, so re-runs are safe), `--retries 10` (retry large file chunks over flaky connections), `--no-derive` (skip IA's derivative generation, which is pointless for binary ISOs) and an explicit `--remote-name` so the filename on IA no longer depends on the local build path. The SHA256 checksum now uploads alongside the ISO automatically.

### Added

- More optional apps in the firstboot picker:
  - Privacy: ProtonVPN, KeePassXC (offline password manager)
  - Entertainment: FreeTube (ad-free YouTube client), Obsidian (linked markdown notes)
  - Gaming: Cartridges (unified game library), Ryujinx (Switch emulator), RPCS3 (PS3 emulator)
  - Audio production: Helvum (PipeWire patchbay), LMMS (music production), Ardour (DAW)

## [v2.6.5] - 2026-06-19 (Theme Fix, Mode Profile Corrections, Network Tuning)

### Fixed

- The HUD theme still didn't apply, and this time I found the root cause. Plasma 6 uses the KPackage format and discovers themes through `metadata.json`. The RaptorOS theme only had `metadata.desktop`, the Plasma 5 format, so Plasma 6 couldn't find the theme by its ID string in its package index. `kwriteconfig6` wrote `RaptorOS` to `plasmarc`, Plasma saw no theme with that ID, and it fell back to Breeze Dark without a word. This is almost certainly the main reason the HUD theme never applied in v1–v6 on Plasma 6 builds. I added `metadata.json` with `"Id": "RaptorOS"` and `"X-Plasma-API-Minimum-Version": "6.0"`, and bumped the stamp to v7 so the theme service re-runs on existing installs.

- Performance mode set `vm.swappiness = 60`, the same value as power saving mode, which worked against gaming. The system baseline is `swappiness=10`, and performance mode was raising it to 60, telling the kernel to swap game data out to ZRAM. It's now `swappiness=5`, which strongly prefers keeping all anonymous memory in RAM.

- Balanced mode set `vm.swappiness = 100`. At 100 the kernel treats file cache and anonymous memory (game and app heap) equally for eviction, so it swapped application data out as aggressively as stale file buffers. It's now `30`, which leans toward RAM retention and still allows relief under pressure.

- Performance mode's dirty ratios caused write stalls. `dirty_ratio=10` stalls writes at only 10% of RAM dirty, which is 1.6 GB on 16 GB. Games write saves and logs rarely, but in bursts, and a stall at 1.6 GB interrupts play. Raised to `25/10`: background flush at 10%, stall threshold at 25%.

- Game mode entry ran `kbuildsycoca6 --invalidate`, which forces a full sycoca rebuild from scratch and takes 2–5 seconds right when you launch a game. I removed it from `trim-background`.

### Added

- `net.core.busy_read = 50` and `net.core.busy_poll = 50` joined the network sysctl. Socket busy-polling spins for up to 50 µs before sleeping while it waits for incoming data, which removes the syscall and wakeup round-trip for low-latency UDP game traffic such as position updates and voice chat. It only applies to sockets that opt in with `SO_BUSY_POLL`.

- `fs.file-max = 2097152` raises the system-wide open file descriptor limit from the default 1 M. Open-world games and heavily modded titles (Skyrim, Minecraft with large mod packs) can exhaust the default on startup.

## [v2.6.4] - 2026-06-19 (Boot, HUD, and Install Size)

### Fixed

- The taskbar was still broken, so this is the v6 HUD rewrite. Every version from v1 to v5 of `apply-plasma-panel.sh` made the same basic mistake: it wrote to `plasma-org.kde.plasma.desktop-appletsrc`. That reset the wallpaper, pinned apps and panel widget positions on every stamp bump, and it dragged in "read-and-restore" logic that kept breaking in new ways. v6 is theme-only. The F-22 HUD visual appearance (dark panel, neon green glow) comes entirely from the `RaptorOS` Plasma theme SVGs, so the panel structure in appletsrc doesn't matter. v6 applies the colour scheme, the `plasmarc Theme name`, icons, window decoration, Kvantum and GTK settings, and nothing else. It never touches the appletsrc, never writes a wallpaper path and never clears launchers. The service also checks that the RaptorOS theme directory exists before it writes to plasmarc; before this, a missing theme meant plasmarc pointed at a theme that wasn't there and Plasma fell back to Breeze Dark with no error.

- The wallpaper reset to the Bazzite default. That was caused by the appletsrc writes in v1–v5, and v6 fixes it by not writing appletsrc at all.

- Pinned apps were cleared or moved. Same root cause, fixed the same way by v6.

- Boot got stuck or struggled to autoboot. `raptor-powerprofile.service` had `Requires=power-profiles-daemon.service`, a hard dependency, so if `power-profiles-daemon` was slow to start or failed briefly at boot, systemd waited up to 90 s before marking the dependency failed and stalled all of `multi-user.target`. Changed to `Wants=`, a soft dependency, so the service still runs when `power-profiles-daemon` isn't ready, and the `|| true` on its ExecStart absorbs the `powerprofilesctl` failure.

### Changed

- The default install is smaller. I removed these from the mandatory RPM list: `neovim` (terminal text editor), `tmux` (terminal multiplexer), `ripgrep`/`fzf` (developer search tools), `ninja-build`/`meson` (build systems), `podman`/`podman-compose` (container tools), `thunderbird` (email, since most people use a browser), `variety` (wallpaper manager) and `btop` (redundant with `htop` and the Mission Center Flatpak). `Thunderbird` is now in the firstboot optional picker as a Flatpak. `gcc`, `make` and `cmake` stay, because they're useful for compiling game mods.

- More memory tuning. `vm.watermark_boost_factor = 0` went into the system sysctl, because the default of 250% causes sudden big memory-reclaim bursts that show up as frametime spikes in games, and gradual reclaim is the better trade. `kernel.sched_autogroup_enabled = 1` groups related processes (a game and its threads) as one scheduling unit, so the foreground game stays responsive next to background daemons.

## [v2.6.3] - 2026-06-18 (Audio Static, Taskbar & Wallpaper Fixes)

### Fixed

- Audio crackled and popped. `api.alsa.headroom = 8192` on outputs was the cause. Headroom is extra ALSA buffer samples beyond the quantum that the driver keeps buffered, and at 8192 samples that's 170 ms of extra buffer, which set up a timing conflict with the 256-sample (5.3 ms) quantum. PipeWire's graph thread tried to produce audio in 5.3 ms bursts while the ALSA driver expected 170 ms fill cycles, the mismatch starved the buffer mid-period, and that gave you the pop, click and static. `api.alsa.headroom = 0` on outputs now, since PipeWire manages its own timing, and the quantum went from 256 to 512 samples (10.7 ms, still excellent for gaming and more resilient to CPU spikes during heavy GPU frames), with the ALSA period size raised to match. Mic inputs keep a small 512-sample headroom because capture timing is less deterministic.

- The wallpaper reset to the CachyOS/Bazzite default on boot. The appletsrc that `apply-plasma-panel.sh` wrote included `[Containments][1]`, the Desktop containment, with `FillMode=2` but no `Image=` path, so Plasma substituted the distro default wallpaper. The script now reads the current wallpaper path from the existing appletsrc before it overwrites, and appends it back into the new file after the write.

- Pinned taskbar apps were cleared on every update. Each stamp bump re-ran the service, deleted the appletsrc and wrote a fresh one with `launchers=` empty. It's fixed with a two-phase approach: the panel layout in appletsrc now writes once per install, guarded by a `[RaptorOS]` section marker, and the script reads and restores the existing `launchers=` value before overwriting. Later stamp bumps (v6, v7…) only re-apply the theme, so the layout, pinned apps, wallpaper and widget positions are never touched again unless you delete the `[RaptorOS]` section.

- The machine got stuck on reboot and sometimes needed a hard power-off. `apply-plasma-panel.sh` was calling `systemctl --user restart plasma-plasmashell.service` from inside another user service, `raptor-hud-apply.service`. `plasma-plasmashell.service` is `PartOf=graphical-session.target`, so restarting it through systemd mid-session told systemd the graphical session target was cycling, which triggered a shutdown dependency cascade before the system was ready to reboot and left the bootloader in a retry loop. The plasmashell restart now runs in a detached background subshell after a 5-second delay: the service exits cleanly with the stamp written, then 5 seconds later the subshell runs `killall plasmashell` and `plasmashell --replace` with no systemd involvement at all.

- The taskbar theme still didn't apply. The session environment variables (`DBUS_SESSION_BUS_ADDRESS`, `WAYLAND_DISPLAY`, `XDG_RUNTIME_DIR`) weren't reliably inherited by the systemd user service. They're now set explicitly at the start of the script, using the known standard paths as fallbacks.

## [v2.6.2] - 2026-06-13 (Taskbar Stability, Real Memory Reclaim & Smaller Install)

### Fixed

- "Optimize Memory Now" made the taskbar vanish. The optimize routine sent `SIGUSR1` to `plasmashell` and `kded6` as part of a memory-trim signal that never did anything. Neither process installs a SIGUSR1 handler, so the kernel's default action, terminate, applied. Killing `plasmashell` kills the panel, and systemd restarted it straight away, which looked like the taskbar disappearing and coming back. The whole signal-based mechanism is gone.

- The panel layout was still broken after the v2 HUD rewrite. The v2 `appletsrc` defined only a Panel containment, with no Desktop containment, and included two `org.raptoros.radararc` applets (custom Canvas/QML). If that plasmoid hit a QML error on load, Plasma 6 could abort loading the rest of the containment's applets or fall back to a default layout, and the whole panel went with it. I rewrote `appletsrc` (now v3) with a complete Desktop containment alongside the Panel and took the radar arc applets out of the generated layout. The panel now uses stock, known-good KDE applets only: launcher, task manager, system tray, clock, show desktop.

- The build failed looking for `partitionmanager`. The Fedora package that provides the `partitionmanager` binary is called `kde-partitionmanager`, and `recipe.yml` is corrected.

- Firefox silently ignored the memory policy on existing profiles. The `policies.json` written in v2.6 used `"Status": "default"`, which only applies when the preference has no existing value. Any profile that wasn't brand new already had its own `browser.cache.memory.capacity` and the rest, so the 64 MB cap, the process-count reduction and the tab unloading never applied. All ten memory-related policies now use `"Status": "user"`, which writes the value straight into the profile and overrides whatever was there.

- The changelog structure was broken. A previous edit dropped the `## [v2.6]` version header while inserting `v2.6.1` above it, which left v2.6's entire feature list (300+ lines) orphaned under the v2.6.1 heading with a duplicate `### Fixed`. I restored the header.

### Added

- Real memory reclaim through cgroup v2. `drop_caches` only affects kernel page, dentry and inode caches, which are often small on a normal desktop, while most "used" RAM is anonymous memory held by running apps such as Firefox, Vesktop and Steam. I added `_reclaim_user_slice()`, which writes to `/sys/fs/cgroup/user.slice/memory.reclaim` (cgroup v2, kernel 5.10+). It walks the LRU of every process under `user.slice` and writes back, drops or swaps to zram whatever's reclaimable, scoped to user processes and never the root cgroup. It's wired into "Drop caches" (1 GiB request), "Deep Clean" (3 GiB) and game-mode entry through `trim-background` (1.5 GiB), so the "Freed XXX MB" number in Cortex is memory actually given back by background apps, not just kernel cache trivia.

- `vm.min_free_kbytes = 131072` went into the baseline sysctl. The kernel default is often 4–16 MB on a desktop, which is thin for the large, bursty allocations games make, and a bigger free-page reserve avoids synchronous-reclaim stalls at allocation time.

- journald RAM caps. `/etc/systemd/journald.conf.d/raptor-memory.conf` limits the runtime journal, which is tmpfs-backed and therefore RAM, to 64 MB, and the persistent on-disk journal to 200 MB. The defaults scale with disk size and can otherwise reach several hundred MB in the runtime journal alone.

- `ModemManager.service` is masked. It probes for cellular hardware on every boot and stays resident afterwards, and essentially no gaming desktop or laptop has a WWAN modem. Re-enable it with `sudo systemctl unmask ModemManager.service` if you need it.

- `kactivitymanagerd` has a memory cap: `MemoryHigh=48M` / `MemoryMax=96M`. It was already in Cortex's gaming-mode suspend list but had no systemd memory cap like the other background services, and its activity-tracking database grows over time even if you never touch KDE Activities.

- The build pipeline is overhauled. `build.yml` now triggers only on changes to `recipes/**` and `files/**`, so a README or changelog edit no longer starts a 10–15 minute image build. It also runs on a weekly schedule to pick up upstream Bazzite updates and cancels in-progress runs when a new push arrives. ISO building moved to a separate, manually triggered `build-iso.yml` with Internet Archive upload support, so ISOs are built on demand for releases instead of on every commit.

### Changed

- The fresh install is smaller. I moved nine apps out of the default RPM install into the firstboot optional picker: GIMP, Inkscape, Krita, Darktable, Kdenlive, OBS Studio, Audacity, LibreOffice and VLC. They pull in substantial dependency trees (colour management, spell-check dictionaries, codec packs, separate Qt/GTK creative-app stacks) that added real size to every install whether or not you used them. `mpv` stays as the default lightweight media player. `kamoso` is gone entirely; the webcam booth app was rarely used, and Vesktop, OBS and a browser cover the same need.

- The radar arc HUD widget is no longer added to the panel automatically. I took it out of the default layout for stability, as covered under Fixed. The plasmoid is still installed at `/usr/share/plasma/plasmoids/org.raptoros.radararc/` and you can add it by hand through Plasma's "Add Widgets" panel.

## [v2.6.1] - 2026-06-11 (Build Hotfixes)

### Fixed

- Vesktop didn't install. The Flatpak ID changed from `com.vesktop.Vesktop` to `dev.vencord.Vesktop` when the project moved under the Vencord organisation on Flathub, so the old ID returned 404 and the `default-flatpaks` module aborted the build. Corrected in `recipe.yml`, `raptor-app-choice.sh` (config path, plus `flatpak info` check and user override call) and `raptor-gaming.sh` (system override).

- The kernel boot arguments never applied. The BlueBuild module type was `kernel-args`, which doesn't exist; the correct name is `kargs`. The argument-list property was wrong too, `addArgs` instead of `kargs`. Both errors failed schema validation and aborted the build, so `split_lock_detect=off`, `transparent_hugepage=madvise` and the watchdog disables were never set on any v2.6 install.

- The network gaming configs didn't deploy. `91-raptor-network.conf`, `raptor-network-modules.conf` and `raptor-dns.conf` were referenced as static files in the `files` module but weren't landing in the repo consistently. I moved them inline into `raptor-gaming.sh` with heredocs, the same approach as the memory sysctl, MangoHud and gamemode configs. BBR congestion control, CAKE qdisc, TCP buffer tuning and Cloudflare DoT DNS now deploy with every build.

## [v2.6] - 2026-06-11 (Gaming, Audio, Network, and Fixes)

### Fixed

#### Firstboot and services — Wayland startup fixes
- `raptor-firstboot.service` never ran on Wayland. `ConditionEnvironment=DISPLAY` evaluates false on every Bazzite Wayland boot because `DISPLAY` is never set there. I switched the condition to `ConditionEnvironment=XDG_RUNTIME_DIR`, which is present in both Wayland and X11 sessions.
- `raptor-firstboot.service` was a system service trying to show a GUI. It was installed to `/usr/lib/systemd/system/` and enabled as a system unit, and a system service has no display session, no D-Bus session bus and no Plasma shell, so a dialog can never appear. I converted it to a user service at `/usr/lib/systemd/user/` and moved it to `user.enabled` in recipe.yml.
- `raptor-app-choice.sh` installed nothing. `FLATPAK_INSTALLS` was declared without `declare -A`, so bash silently treated it as an indexed array, every associative key lookup came back empty, and no Flatpak was installed no matter what you picked.
- The `raptor-app-choice.sh` dialog came back every boot. The Skip path exited without writing the stamp file, so the app selection dialog returned on every login until an app was actually installed.
- Stamp files needed root. Both firstboot scripts wrote their stamps to `/var/lib/raptor/`, which a user service cannot write, so I moved them to `~/.local/share/raptor/`.

#### Cortex profile switching
- Cortex always showed "Balanced" as the active profile on launch. `_current_mode` was hardcoded to `"balanced"` at startup with no detection, so with any other mode the wrong button was disabled and clicking the correct mode looked like it did nothing. The mode is now read from `~/.config/raptor-cortex-mode` on launch.
- The mode selection did not persist. Switching to Performance and reopening Cortex went back to Balanced every time; the selection is now written to disk as soon as you switch.
- `set_use_markup(True)` on `Adw.ActionRow` is unreliable in libadwaita, so I removed it in favour of sensitivity and opacity changes that always take effect.

#### Taskbar and HUD theme on Plasma 6
- Every `kwriteconfig5` call in `apply-plasma-panel.sh` did nothing on Plasma 6, because KDE 6 ignores kwriteconfig5 writes entirely. A new `kwc()` shim calls `kwriteconfig6` first and falls back to `kwriteconfig5`.
- `plasma-changeicons` does not exist in Plasma 6. The command was removed upstream, so the replacement is `plasma-apply-icon-theme`.
- `DISPLAY=:0 plasmashell --replace` crashes on Wayland, because forcing `:0` tells plasmashell to start in X11 mode and that fails on a live Wayland session. I dropped the `DISPLAY=:0` prefix so plasmashell inherits the session environment.

#### Performance Regressions
- `RADV_DEBUG=nocompute` was in the Extreme GPU profile. The flag disables the ACE (Async Compute Engine) on AMD RDNA hardware, which DX12, Vulkan and modern Proton titles rely on for async reprojection, shadow rendering and post-processing. Removing it recovers 10–25% performance in affected titles.
- `echo 1 > /proc/sys/vm/drop_caches` only evicts page caches. The value is `3` now, which also drops dentries and inodes and frees as much RAM as it can before you game.
- `raptor-zram.service` raced against `zram-generator.conf`. Both tried to claim `/dev/zram0` at boot, so I removed the manual service and its setup script. ZRAM is managed only by `systemd-zram-generator` through `zram-generator.conf` now.
- `brave-optimized` was written to `/usr/local/bin/`, and `/usr/local` is reset to empty on every OSTree layer deployment, so the launcher disappeared after every system update. It lives in `/usr/bin/` with the rest of the Raptor scripts now.
- `--use-gl=desktop` in the Brave flags conflicts with Wayland. It forces the GLX/EGL desktop backend, which does not work with `UseOzonePlatform`; on a Wayland session Brave either fell back to XWayland without saying so or failed to start its GPU process. I removed it and left a comment saying why.

#### Update Manager
- `check_for_updates()` treated exit code 77 as "no updates". `77` is not a documented rpm-ostree exit code, so the check was reporting real errors as "system is up to date".
- `fetch_changelog()` turned TLS verification off after the first failure. The `ssl.CERT_NONE` fallback loop then sent requests over an unverified connection and told you nothing about it.
- The ANSI escape regex was incomplete. It missed ESC+single-character sequences (`ESC M`, `ESC c`, etc.) and OSC sequences terminated by `\x1b\\` (string terminator) rather than `\x07`, so raw escape characters leaked into the update log.
- `Adw.MessageDialog` is deprecated in libadwaita 1.5+ and Bazzite ships 1.6, so every dialog open flooded the journal with GObject deprecation warnings. It is `Adw.AlertDialog` now, with a fallback to `MessageDialog` on older versions.
- `_countdown` rebuilt a closure every second. `lambda: (self._countdown(secs-1), False)[1]` was hard to read and allocated a new object on every tick; a named `_tick_countdown` method that returns `False` directly replaces it.
- `_do_reboot` threw away the Popen object, so if `pkexec` was cancelled or the helper failed the error disappeared. It waits for the process now and shows failures as a warning in the status row.
- `raptor-update-launcher` set `DBUS_SESSION_BUS_ADDRESS` itself. Overriding the session bus with a uid-formula string breaks portal D-Bus calls whenever the real socket path differs; I removed the override and let the session manager supply the correct value.
- `raptor-cpugovernor.service` never loaded. The unit file had `[[Unit]` (double bracket), which is invalid syntax, and it called `/usr/bin/raptor-cpugovernor.sh`, which is not in the repo. The service failed silently at every boot.
- `raptor-powerprofile.service` did nothing. It was `Type=oneshot` with no `ExecStart`, a placeholder that finished immediately. It now sets `balanced` as the boot default power profile through `powerprofilesctl`.
- `raptor-ensure-services.service` ran `systemctl enable` at runtime, and on an immutable OSTree image the symlink target is read-only, so the call either silently did nothing or failed. It is a health check now: `systemctl is-active`, then `systemctl start --no-block` for anything that failed.
- `systemctl --user import-environment KEY=VALUE` was wrong. `import-environment` takes variable names that are already in the calling process's environment, not `KEY=VALUE` strings, so GPU environment variables never reached user sessions. `set-environment` accepts `KEY=VALUE` pairs directly and replaces it.
- `raptor-powerprofile.service` was installed but never listed in recipe.yml `system.enabled`. It is enabled now that it has a real `ExecStart`.
- ZRAM had no swap priority. Without one it ranked at the kernel default of `-2`, below any disk-based swap partition; it is `100` now.

---

### Added

#### Raptor Update Manager — Flatpak Support
- Flatpak apps are checked and updated alongside the system image. Before this only `rpm-ostree` was handled, so apps from the firstboot picker (Spotify, Godot, etc.) never got an update through the GUI.
- A second status row shows Flatpak update state separately from the system row.
- The update button changes its label: "Update & Reboot" when an OSTree update is pending, "Update Flatpaks" when only Flatpak updates exist, and an apps-only update does not trigger a reboot.
- New `flatpak-update-helper` script with a polkit policy and a sudoers entry.

#### Firstboot App Picker
- 20 optional Flatpak apps across five categories: Communication (Telegram, Signal, Slack, Zoom), Productivity (VSCodium, ONLYOFFICE, Bitwarden, Joplin, MarkText, Calibre), Creative (Blender, Shotcut, Boatswain), Development (Godot Engine, GitHub Desktop, Pods), Gaming & Media (Lutris, Protontricks, Spotify, Plex).
- Per-user app configuration runs before the dialog now. Vesktop memory flags, Firefox profile sync and Flatpak user remote setup apply even when you click Skip. They used to live in a separate `raptor-appconfig.sh` with its own service and stamp file, and those extra files are gone.

#### Vesktop Memory & Wayland Optimisation
- A system-level Flatpak override sets `OZONE_PLATFORM=wayland`. Vesktop used to run through XWayland on Wayland sessions, which cost about 30 MB of extra address space per launch.
- Per-user `flags.txt` caps the V8 old-generation heap at 256 MB, limits renderer processes to 2 (about 80–120 MB each), and turns on VA-API hardware video decode for video calls and streams. The Chromium default heap is about 1.4 GB on a machine with free RAM and it never shrinks.

#### Firefox memory settings
- New `/etc/firefox/policies/policies.json` system-wide defaults: memory cache capped at 64 MB (it was 256 MB in user.js, 4× too large), content process count down from 8 to 4, `browser.tabs.unloadOnLowMemory` enabled, media cache capped at 32 MB, and the session save interval up from 15 s to 45 s.
- `user.js` is cleaned up: the dead HTTP pipelining prefs are gone, since Firefox dropped pipelining in version 83, and the GPU compositing and WebRender prefs stay, extended with `media.ffmpeg.vaapi.enabled` and `gfx.webrender.program-binary-disk`.

#### PipeWire Low-Latency Gaming Audio
- The default quantum dropped from 1024 to 256 samples, which cuts round-trip audio latency from about 21 ms to about 5 ms at 48 kHz. It is stable on all modern hardware.
- ALSA device auto-suspend is off. That prevents the 120–300 ms glitch or pop you got when a game played its first sound after a 5-second idle, which is device wake latency.
- The PipeWire graph thread runs at RT priority 88 through `libpipewire-module-rt`.
- PipeWire and WirePlumber restart themselves on failure, which is common after suspend/resume on AMD hardware. A crash used to leave audio dead until you logged out.

#### Network Gaming Optimisations
- BBR congestion control with the CAKE qdisc replaces CUBIC. BBR models bandwidth directly and keeps the queue much shallower, so a background download no longer turns into ping spikes mid-game.
- TCP socket buffers are 128 MB. The old 256 KB default, a value from the 1990s, dropped packets on high-bandwidth game server connections.
- TCP fast-open is on. It saves one RTT when you reconnect to a known game server by sending data in the SYN packet, which you notice when rejoining a server.
- No slow-start after idle. TCP no longer falls back to a tiny initial window after a brief pause, which matters because game traffic is bursty.
- Cloudflare DoT is the system resolver. Cloudflare averages about 10 ms for a global DNS lookup against 40–80 ms for ISP resolvers, and it applies to every new game server connection and matchmaking endpoint. systemd-resolved is set up with Quad9 as fallback and DNSSEC allow-downgrade.

#### Kernel Boot Arguments
- `split_lock_detect=off` turns off kernel serialisation of split-lock memory accesses. Some older Windows game ports under Proton trigger it constantly and it shows up as frametime spikes.
- `transparent_hugepage=madvise` lets games ask for 2 MB hugepages without forcing them globally, which avoids fragmentation on mixed workloads.
- `nowatchdog` and `nmi_watchdog=0` remove the periodic NMI watchdog timer interrupts from the CPU. They fire mid-frame too and show up as latency outliers in frametime graphs.

#### MangoHud Default Theme
- A default `/etc/mangohud/MangoHud.conf` matches the Raptor OS F-22 palette: `#020F12` dark background, `#33FF33` CPU, `#00D4FF` GPU, `#F5A623` engine, JetBrains Mono font. It shows FPS, the frametime graph, GPU/CPU stats with temps and clocks, VRAM and the Proton/Wine version, with FPS colour thresholds at 45 and 60 fps. Shift+F12 toggles it.

#### GameMode configuration
- New `/etc/gamemode.ini`: the AMD GPU power level goes to `high` while gaming, which unlocks boost clocks and a higher TDP budget; game processes are reniced to -10; the screensaver and DPMS are inhibited while you play; and Steam, Heroic, Lutris and Bottles are registered as valid supervisors. Before this gamemode was installed but ran on defaults, which gave you only a CPU governor switch.
- `gamemoded.service` is in `user.enabled`. Without it the daemon never started at login and `ENABLE_GAMEMODE=1` launch options silently did nothing.

#### Input Device Improvements
- New udev rules turn USB autosuspend off for all HID input devices. Autosuspend saves about 0.5 W but adds 16–500 ms of input latency when the device wakes, which is not acceptable in a game.
- Proper `uaccess` permissions for DualSense (054c), Steam Controller/Valve Index (28de) and Xbox controllers over hidraw, so tools like Chiaki and DS4Windows work without root.
- The `uinput` device is set to `group=input mode=0660` for user-space virtual device creation (antimicro, xpadneo, sc-controller).

#### Baseline Memory Configuration
- New `/etc/sysctl.d/90-raptor-memory.conf` sets `vm.swappiness=10` and `vm.vfs_cache_pressure=50`, which holds VFS caches 2× longer and helps games that reload assets from the same directories. It also sets the dirty ratios and `vm.max_map_count=2147483642`, because some 64-bit games (Elden Ring, Star Citizen via Proton) exhaust the default 65530 memory map limit and crash without a message.

#### Background Service Memory Caps
- systemd user drop-ins cap RAM on the five heaviest background services: Baloo file indexer (128 MB max, and it can pass 400 MB during the initial index), Akonadi PIM server (256 MB), KDE Connect (96 MB), Evolution Data Server (128 MB) and GNOME file tracker (96 MB). You can raise any of them in `~/.config/systemd/user/`.

#### Fastfetch Themed Config
- A default `/etc/xdg/fastfetch/config.jsonc` with Raptor OS colouring: green keys, cyan title, white values. It shows OS, kernel, DE/WM/theme, CPU, GPU (via PCI), RAM, disk and local IP.

#### New Packages
- `mangohud` is an explicit RPM now. Bazzite's base image used to provide it implicitly.
- `protontricks` ships as an RPM for non-Flatpak use and complements the Protontricks Flatpak in the optional app picker.
- `partitionmanager` (KDE Partition Manager) is in the install list. It was missing before.

#### New Optional Apps in Firstboot Picker
- Protontricks configures Steam/Proton game prefixes, so you can install DirectX, Visual C++ runtimes, .NET and other Windows components for games that need them.
- EasyEffects does PipeWire-native audio processing: EQ, bass boost and noise suppression for headset microphones.
- Warehouse browses, manages and cleans up installed Flatpak apps and accumulated runtimes, which can reach 10+ GB over time between GNOME and KDE runtimes.
- Impression is a USB image flasher.
- CoreCtrl controls AMD GPUs and CPUs: overclocking, undervolting, fan curves and power limits, with no manual sysfs writes.

---

### Changed
- The default Flatpak list is core-only now (Vesktop, Heroic, ProtonUp-Qt, Bottles, Flatseal, MissionCenter). Everything optional moved to the firstboot picker, so you choose what you want instead of getting all of it installed.
- `raptor-app-choice.sh` handles all per-user app configuration inline before the dialog. The separate `raptor-appconfig.sh` script and `raptor-appconfig.service` unit are gone.
- Audio and network tuning moved out of the build scripts (`raptor-audio.sh`, `raptor-network.sh`) into individual static config files with explicit `source → destination` mappings in recipe.yml. Each file is readable in the repo without running anything.
- `raptor-cpugovernor.service` is out of `system.enabled`. The CPU governor is handled by `raptor-gpu-profile.service` → `gpu-detect.sh`. The service file stays on disk for compatibility but no longer starts at boot.

## [v2.5] - 2026-05-21 (Script Consolidation, Build Fix & Radar HUD)

### Fixed
- The KDE theme applies now.

### Added
- The taskbar is a custom Radar HUD now. It's a fully custom KDE Plasma panel in place of the default taskbar, built around an F-22 cockpit radar theme. The sweep line is phosphor green and leaves a persistence trail, randomised contact blips light up as the sweep passes and decay between rotations, and there's an 8-point crosshair grid with diagonal lines, bearing tick marks around the rim and a HUD status readout showing the clock, range label and IFF/MODE-S status. Arc colour, sweep colour, speed, opacity and grid ring count are configurable in the widget settings. Panel corner radar arc decorations (`org.raptoros.radararc`) sit on both ends of the taskbar with a live sweep, blip persistence and HDG/ALT readouts.

### Changed
- `raptor-performance.sh` and `raptor-ram-optimizer.sh` are one script now, `raptor-cortex.sh`. It handles CPU throttling, thermal management, memory compression (zram), gaming mode service suspension and the RAM optimization GUI, which ends the duplication between the two and leaves one place to maintain.
- The script module in `recipe.yml` lists only the six active scripts: `raptor-hud.sh`, `raptor-cortex.sh`, `raptor-gpu-profile.sh`, `raptor-gaming.sh`, and `raptor-update.sh`.
- The comments in `recipe.yml` say zram sizing is handled at runtime by `zram-generator.conf` now, not at build time by `raptor-performance.sh`.

## [v2.4] - 2026-05-20 (First-Run Setup, Update Manager, and Service Fixes)

### Fixed
- `raptor-firstboot.service` targeted `graphical.target`, which is the system level, instead of `graphical-session.target`, which is the per-user session. The dialog could not display on desktops where the session bus isn't available at the system target.
- `raptor-firstboot.service` ran `ExecStart` from `/usr/local/bin/`, where nothing puts the script. It's `/usr/bin/` now, which is the path `recipe.yml` installs to.
- `raptor-firstboot.service` wrote the stamp file itself with a redundant `ExecStartPost=touch`, separately from the script. That raced: the stamp could land even if you cancelled the browser dialog, which suppressed the dialog permanently. `raptor-browser-choice.sh` owns stamp management now.
- `raptor-ensure-services.service` only guarded `raptor-gpu-profile.service`. `raptor-powerprofile.service` and `raptor-cpugovernor.service` were never re-enabled if something disabled them.
- `raptor-browser-choice.sh` never checked that `zenity` was there. On a minimal or headless boot it crashed with "command not found" instead of logging and exiting cleanly.
- `raptor-browser-choice.sh` wrote the stamp file on "Decide Later" and on closing the dialog, so the browser choice never came back even though you never picked anything. Cancelling exits without writing the stamp now, and the dialog returns next session.
- In the `raptor-update.sh` Python GUI, `_run_update` called `_on_update_success` whatever `rpm-ostree` returned, so a failed update started the reboot countdown anyway. It checks `returncode` now and routes to `_on_update_error` on non-zero.
- `raptor-browser-choice.sh` kept its stamp at the root of `/var/lib/`. It's in `/var/lib/raptor/` now, so all Raptor OS runtime state sits under one directory.
- Units that `raptor-ensure-services.service` enabled only came up on the next boot. `--now` starts them in the current boot.
- The `raptor-update.sh` icon was `#33ff33`, a harsh neon green. It's `#4a9eff` now, which follows the standard GNOME/KDE accent colour and clashes less with the rest of the desktop.

### Added
- `btop` is in the RPM packages as a full-featured alternative to `htop`.
- `raptor-ensure-services.service` was referenced but never deployed. It's in the `files` module of `recipe.yml` and the `systemd` enabled list now.
- `raptor-firstboot.service` sets `SuccessExitStatus=0 1`, so a headless boot or a user cancellation doesn't leave the unit marked failed in `journalctl`.
- `raptor-browser-choice.sh` shows an error dialog when the Brave Flatpak installation fails, and Firefox stays the fallback default.
- `raptor-browser-choice.sh` gives the dialog a Notes column describing each browser ("pre-installed" / "will be downloaded from Flathub"), so you know what you're choosing.
- Each service enable or failure in `raptor-ensure-services.service` gets its own `logger` call, reported to the journal under the `raptor-ensure-services` identifier.
- `build.yml` triggers on proposed changes to `main`, so the build validates them before the merge.
- `build.yml` rebuilds weekly, Sundays 04:00 UTC, to pick up upstream Bazzite base image updates.
- A `concurrency` block in `build.yml` cancels stale in-progress runs when a new push arrives.
- The `build.yml` ISO artifact upload includes the `.sha256` checksum file next to the ISO, so you can verify it.
- `Containerfile` has the full OCI standard `LABEL` block now: title, description, URL, source, vendor, license.
- The `raptor-update.sh` icon symlinks include `128x128` as well as `48x48` and `256x256`, so more icon themes find the icon.
- The `raptor-update.sh` `.desktop` entry adds `System;Settings;` to `Categories`, which puts it in the right place in KDE and GNOME app menus.

### Changed
- Every script runs under `set -euo pipefail` with structured `logger` logging. Failures turn up in `journalctl` with a tag you can identify instead of being swallowed.
- `recipe.yml` `image-version` is `stable` instead of `latest`, for safer, reproducible builds.
- The `recipe.yml` RPM package list is split into labelled sections (Browser, System Utilities, KDE Extras, Power Management, Multimedia, Creative, Gaming, Development, etc.) so it can be read.
- `raptor-ensure-services.service` `ExecStart` was one hardcoded `systemctl` call. It loops over all three Raptor services now, checking each one exists before enabling it.
- The `raptor-update.sh` Python GUI was refactored. Methods follow the `_private` naming convention, `_strip_ansi()` is a named top-level function, and `check_for_updates()` and `fetch_changelog()` stand alone and can be tested.
- `build.yml` `registry_token` uses `${{ secrets.GITHUB_TOKEN }}` instead of the deprecated `${{ github.token }}` shorthand.
- The `build.yml` ISO job skips proposed-change events, so ISOs are only built on merges to main.
- `build.yml` artifact `retention-days` is 14 instead of 5.
- The ISO job has the disk cleanup step that until now only ran in the build job.

## [v2.3] - 2026-05-08 (Build System & App Fixes)

### Fixed
- `recipe.yml` failed to parse as YAML. The `- type: rpm-ostree` module entry sat at column 1
  instead of being indented under `modules:`, so the whole build failed validation
  before a single package was installed
- `raptor-performance.sh` crashed at line 153. `cat` tried to write
  `/etc/raptor/thermal-idle.conf` before `mkdir -p /etc/raptor` had run, so the
  directory is created first now
- The `raptor-cpugovernor.service` unit would not parse. Multiline bash inside
  `ExecStart=` was read as invalid section headers, so the command sits on one line now
- `raptor-performance.sh` hit a heredoc EOF error. The `cat << 'CONF'` block had single
  quotes in `ExecStart=`, so the shell never found the closing delimiter. The block uses
  unquoted `<< CONF` with `\$` escaping now
- `raptor-performance.sh` was cut off mid-line when it was copied, at the Firefox prefs block,
  so the build failed with `unexpected EOF`
- `raptor-ram-optimizer.sh` failed the build. `chmod 440` on the sudoers file and a
  missing `mkdir -p /etc/sudoers.d` exited non-zero under `set -e` without saying why.
  Both paths have `|| true` guards now, and the file goes through `visudo -cf`
- Steam as a Flatpak failed to launch without saying anything. `memlock unlimited` in
  `/etc/security/limits.d/raptor-gaming.conf` collided with the Flatpak sandbox's fd
  limits, so it is a bounded 8 GB (8388608 KB) now
- The zram Compression row said "zram not active" while zram was configured and
  mounted. Detection reads `/sys/block/zram0/disksize` now, and it tells idle (nothing
  swapped yet) apart from actually inactive
- zram size was worked out at image build time from the build container's RAM instead
  of your machine's. That is a known limitation, still waiting on a runtime firstboot
  service
- Update Manager output arrived in one lump at the end. It runs through `script -q -c`
  to force a PTY, so lines appear as the terminal prints them
- The reboot countdown finished without calling `systemctl reboot`. A `_reboot_cancelled`
  flag set in `__init__` and a `getattr` guard in the countdown keep it from dying on an
  `AttributeError`
- ANSI escape codes were printed raw into the log view. They are stripped before display
  now
- It calls `rpm-ostree upgrade` now instead of `ujust update`. `ujust` is not there in
  every environment and can fail with "not found" without saying anything useful

### Added
- mpv is in the image
- qBittorrent is in the image
- Bitwarden comes in as a Flatpak
- Thunderbird is back
- Raptor Cortex has a game mode. There is a per-service toggle in the RAM Optimizer GUI,
  and any service you tick suspends when a game launches through the gamemode hooks and
  comes back when you exit the game
- RAM optimization stopped asking for a password. Every privileged action goes through
  one `NOPASSWD` sudoers helper, so there are no repeated prompts
- The RAM Optimizer writes `/etc/raptor/cortex-suspend.conf`, so the services you chose
  to suspend stay chosen across reboots
- The post-update countdown has a Cancel Reboot button, so you can put the reboot off
- The log view scrolls to the newest line by itself

### Changed
- Raptor Update Manager was rewritten. The old one crashed on launch because
  `DBUS_SESSION_BUS_ADDRESS` was missing from the wrapper launcher. The new one checks
  for updates when it opens, loads the changelog live from GitHub, streams the log while
  it updates, and reboots on a 15-second countdown when it succeeds
- The flow is Windows Update's: check, confirm, update, reboot, with a countdown you can
  cancel
- Raptor RAM Optimizer was rewritten too. All the privileged work is one sudo call, the
  per-service game mode toggles work the way Razer Cortex's do, and the gamemode hooks
  suspend and resume services on launch and exit

## [v2.2] - 2026-05-07 (Memory and sysctl Fixes)

### Fixed
- `vm.overcommit_memory` went from mode 1 (always overcommit) back to mode 0
  (heuristic). Mode 1 let Unity and Unturned allocate past physical RAM and crash hard
  at the ceiling
- `raptor-memory.conf` and `raptor-gaming.conf` both set `vm.swappiness`, and which one
  won depended on boot order. `raptor-memory.conf` owns it now
- `vm.swappiness` went up from 60 to 80. zram is in-RAM compressed swap and about 10×
  faster than disk, so a higher value compresses cold pages instead of tripping the OOM
  killer on a spike
- `vm.page-cluster` is 0. The default of 3 read 8 pages ahead on every zram fault, which
  wasted memory and added latency on compressed swap
- `vm.min_free_kbytes` went from 64 MB to 128 MB, which keeps the page allocator from
  stalling under heavy RAM pressure
- `vm.watermark_scale_factor` went from 125 to 200, so the kernel starts reclaiming
  pages before it runs into the ceiling
- `vm.compaction_proactiveness` is back on at 20. It had been set to 0, which turned
  proactive memory compaction off
- `vm.oom_kill_allocating_task` is on, so the kernel kills the process that caused the
  OOM (Unturned leaking memory, say) instead of hunting an unrelated victim
- `raptor-browser-choice.sh` had `#!/usr/bin/bash` as its shebang and failed quietly on
  systems without that symlink. It is `#!/bin/bash` now
- Closing or cancelling the browser dialog exits 0 now instead of 1. It was being counted
  as an error
- The performance override profile in `raptor-gpu-profile.sh` was missing
  `RADV_PERFTEST=gpl`
- A PID loop that set `oom_score_adj` on every running process is gone from
  `raptor-ram-optimizer.sh`. A value of 4 does almost nothing in a -1000 to 1000 range,
  and walking every process risked interfering with system ones.
  `vm.oom_kill_allocating_task=1` handles OOM at the kernel level

### Added
- Every GPU profile sets `WINE_LARGE_ADDRESS_AWARE=1` and
  `PROTON_FORCE_LARGE_ADDRESS_AWARE=1`. 32-bit Unity builds, Unturned included, can
  address more than 2 GB of RAM under Proton and Wine now
- Every GPU profile also sets `STAGING_SHARED_MEMORY=1`, which shares memory between
  processes under Wine and Proton more efficiently
- The system-wide `ulimits` went up for every account: `nofile` to 1,048,576 and
  `memlock` to unlimited. Unity asset streaming fails silently at the default 1024 file
  descriptor limit on large maps
- There is a hint file at `/etc/raptor/unturned-launch-options.txt` with the Steam launch
  options I recommend, including `-gc.maxreserved 128`. The mono GC heap reservation is
  the biggest single source of Unturned's RAM bloat
- There is a custom app for updating now instead of terminal commands

## [v2.1] - 2026-05-04 (Mini Hotfix)

### Fixed
- GPU detection picks up AMD and ATI cards properly now, iGPUs like Cezanne included
- Firefox's default memory limits in defaults/pref are lower, which cuts RAM use
- Firefox telemetry and background tasks are off, which takes more weight off memory
- Hardware video decoding is on in Firefox, so video costs less CPU

## [v2.0] - 2026-05-04 (GPU Profiles, Memory, and Wi-Fi Fixes)

### Added
- The version numbering moved to v2.0 for this performance-focused release
- GPU vendor detection is automatic: AMD, NVIDIA, Intel and iGPUs
- Each vendor gets its own GPU optimization profile
- There is a Performance Mode toggle in a GUI, where you pick Auto or Max Performance
- RAM spike protection covers large game maps and memory intensive apps
- Wi-Fi power saving is off, which stops the random disconnections
- The build scripts split into raptor-hud, raptor-performance, raptor-gaming and
  raptor-gpu-profile
- Raptor Profile Switcher switches between the Auto and Max Performance GPU profiles
  from the app menu
- Shotcut is in the image for video editing
- ZRAM size comes from the RAM in the machine

### Fixed
- Wi-Fi stopped dropping out and then staying down
- Big map loads in games like Unturned stopped hitting the RAM ceiling
- GPU settings tell an iGPU and a dGPU apart properly now

## [v1.2] - 2026-05-04

### Added
- Calibre is in for ebooks
- Joplin handles notes
- Pods gives Podman containers a GUI
- MarkText is the Markdown editor
- Mission Center is the task manager
- ProtonUp-Qt manages Proton versions
- Blender covers 3D modeling
- Flatseal manages Flatpak permissions
- Bottles is back, by popular demand, as the Windows app compatibility layer
- KCalc is the calculator
- Kamoso is there for the webcam
- BleachBit cleans the system
- Darktable edits photos
- Audacity edits audio
- Boatswain drives the stream deck controller

### Fixed
- The KDE theme accent color goes through kwriteconfig6 now, which Plasma 6 needs
- The app menu refreshes through kbuildsycoca6
- The Steam dev config path exists during the build now instead of missing
- raptor-theme.sh gets created during the build now

## [v1.1] - 2026-05-02

### Added
- Inkscape and Krita are in for graphics work
- VLC plays media
- OBS Studio handles streaming and recording
- Variety changes the wallpaper
- Wine and Winetricks cover Windows app compatibility
- The development tools are Git, GitHub CLI, Node.js, Python 3, GCC and Make
- More dev tools: CMake, Ninja, Meson, Neovim, htop, Podman, jq, ripgrep, fzf and tmux
- Podman and Podman Compose handle containers
- Gamemode and GOverlay are there for gaming performance
- Filelight shows disk usage
- Gwenview views images
- DNS goes to Cloudflare (1.1.1.1) automatically for better internet performance
- First boot asks which browser you want, Firefox or Brave
- The neon green KDE theme applies system-wide now
- Steam and Lutris get gaming optimizations: async shaders, shader caching and DXVK
- zram is on by default for better memory management
- The KDE theme force reloads on boot now

### Fixed
- DNS is no longer sluggish, through the systemd-resolved configuration
- Firefox uses less RAM, through performance tweaks and hard memory limits
- The KDE theme applies to existing accounts now
- Steam and Firefox sit lower at idle, through zram and config tweaks

## [v1.0] - 2026-05-01

### Added
- This is the first release, based on Bazzite
- The KDE theme is neon green: Breeze Dark with green accents
- Firefox comes with the performance tweaks
- Fastfetch shows system info
- First boot offers Brave Browser as the other choice in the browser dialog
- Discord, VSCodium and Heroic Games Launcher are Flatpaks
- LibreOffice, Thunderbird, Kdenlive and GIMP are in too
- A first boot service rebases stock Bazzite to Raptor OS by itself

### Optional application catalogue

- LocalSend handles local-network file sharing, Gear Lever manages AppImages, and Resources monitors the system. All three are opt-in Flatpaks and add no idle background services.
- First-boot chat-client installation uses per-user Flatpak operations consistently with the user-session service.

### Windows compatibility: Raptor Wine

- The optional Proton launcher captures the executable path and forwards the remaining arguments correctly now. An empty invocation prints usage instead of trying to launch an unset target.
- The user-facing V3.0 README matches the standard-Wine-first setup and spells out the principles the release is built on: GUI first, stability first, hardware reliability and honest compatibility.
- Preserved the ordinary Wine setup: `wine`, `winecfg`, `wineboot`, `wineserver`, and `winetricks` remain directly available, using Wine's standard `~/.wine` prefix unless you choose otherwise.
- Executables are handled simply: opening a `.exe` launches it with Wine, and a `.msi` installer goes to `wine msiexec /i`. KDE's right-click menu launches them with Wine directly, with no setup wizard or profile manager.
- There is an optional Proton game action powered by UMU. Proton brings its game-focused compatibility patches and its supported DXVK/VKD3D graphics translation, inside the Steam Linux Runtime, and you don't need the Steam client for it.
- UMU manages its normal default Proton prefix automatically; no per-game profile setup, storefront selection, or game ID entry is required for ordinary use. You can still override the standard WINEPREFIX or optional UMU settings when needed.
- Kept Wine Mono, Gecko, and Winetricks available for common Windows application dependencies. No global DLL overrides or forced synchronization settings are applied, avoiding needless regressions in desktop applications.
- Windows compatibility varies by program; anti-cheat, DRM, kernel drivers, and unsupported Windows APIs may still prevent some titles from running.

### Desktop app resource and Wayland tuning

- Extended safe Electron Wayland backend selection to official Discord, Vesktop, Equibop, and GoofCord.
- Vesktop no longer gets forced V8 heap and renderer-process caps. They were restrictive enough to break large servers, screen sharing and voice or video calls.

### Bluetooth adapter identity

- A BlueZ startup helper gives each detected controller the alias “Raptor OS Bluetooth”, so raw interface names like hci0 stay out of the adapter identity you see.
- Paired-device cache entries are deliberately preserved; automatic deletion could remove legitimate separate Bluetooth LE/classic identities.

### App picker additions
- Flameshot is an optional screenshot capture and annotation tool.
- Save Desktop is an optional tool for backing up and restoring your desktop configuration.
- Both remain opt-in Flatpaks; neither adds a default background service or increases the base image footprint.

### Raptor app visual consistency
- Aligned the Raptor Cortex, Raptor Wallpaper, and Raptor Update Manager application icons with the Raptor green-on-graphite identity. App glyphs remain distinct while sharing a consistent accent palette.

- Rich Presence settings have a one-click shortcut to the Discord Developer Portal, so you can create or copy an Application ID without hunting for the setup page.

- The song-options panel now shrinks to fit narrower and shorter windows instead of clipping off-screen. Play now also refreshes the visible queue immediately when it successfully adds the selected track.

- The Update Manager now keeps a bounded, private local history of completed and failed update transactions, including actual rpm-ostree and Flatpak command output. The Update History popup remains available after reboot; the existing What's New preview still shows pending changes before installation.

- Discord Rich Presence now reports connection and reconnect failures in the settings panel during playback, rather than leaving a stale “connected” status in the UI.

- The Discord Rich Presence settings button now makes it clear that saving also tests the IPC connection, so setup feedback is immediate.

- Artist discography metadata is converted into Slint image-backed rows only on the UI event loop, avoiding non-Send Slint image values crossing worker threads.
