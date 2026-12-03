#!/bin/bash
set -euo pipefail

# Raptor Wallpaper v2.2
# GTK4/Adwaita wallpaper picker with KDE Plasma and Xfce integration.
#
# The gallery shows images from the user's Pictures folder and bundled Raptor
# wallpapers. It supports Fill/Fit/Stretch/Center/Tile modes, a Dolphin
# right-click action for applying an image without opening the app, and a
# small desktop widget (org.raptor.wallpaper) whose own right-click menu
# offers Open / Next / Random. Plasma's empty-desktop menu can't be extended
# — it's built into the folder containment — so the widget is the supported
# way to get wallpaper actions onto the desktop itself.
#
# Applying a square painting, a portrait photo or a 4:3 image no longer
# stretches it. The app builds a lossless, screen-sized PNG locally: the
# original artwork is centred at native resolution on a blurred copy of
# itself. There is no image generation, no watermark and no network request.
# Gallery folders and the settings file are monitored, so new images and
# wallpapers applied from Dolphin/the widget appear without reopening.

mkdir -p /usr/bin \
         /usr/share/applications \
         /usr/share/icons/hicolor/scalable/apps \
         /usr/share/wallpapers/RaptorOS/contents/images \
         /usr/share/plasma/plasmoids/org.raptor.wallpaper/contents/ui \
         /usr/share/kio/servicemenus

# ── Bundled Raptor photographic wallpapers ───────────────────────────────────
# Four real 1920x1080 photographs ship as a real KPackage wallpaper bundle
# (metadata.desktop plus contents/images/), so they show up in Plasma's own
# wallpaper picker as well as in this app's gallery. The source JPEGs live in
# files/wallpapers/ in the repository. BlueBuild exposes the files tree at
# /tmp/files during script modules, and local runs can use the repository
# path relative to this script. The photographs are from Unsplash under its
# free-to-use license:
#   https://images.unsplash.com/photo-1500530855697-b586d89ba3ee
#   https://images.unsplash.com/photo-1507525428034-b723cf961d3e
#   https://images.unsplash.com/photo-1441974231531-c6227db76b6e
#   https://images.unsplash.com/photo-1477959858617-67f85cf4f1df
WALLPAPER_SOURCE=""
for wallpaper_candidate in \
    "${CONFIG_DIRECTORY:-}/wallpapers" \
    "/tmp/files/wallpapers" \
    "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../wallpapers" \
    "/tmp/wallpapers"; do
    if [[ -d "$wallpaper_candidate" ]]; then
        WALLPAPER_SOURCE="$wallpaper_candidate"
        break
    fi
done
if [[ -z "$WALLPAPER_SOURCE" ]]; then
    echo "RAPTOR_WALLPAPER_PAYLOAD_MISSING: photographic wallpaper sources not found" >&2
    exit 1
fi

# Remove the old abstract/radar presets if this script is run over an existing
# tree. The flight-deck preset was the one requested for removal; the other
# SVG presets were replaced by the photographs below.
rm -f /usr/share/wallpapers/RaptorOS/contents/images/raptor-*.svg

WALLPAPER_FILES=(
    raptor-desert-road.jpg
    raptor-coast-sunset.jpg
    raptor-forest-light.jpg
    raptor-city-skyline.jpg
)
for wallpaper_file in "${WALLPAPER_FILES[@]}"; do
    wallpaper_path="$WALLPAPER_SOURCE/$wallpaper_file"
    if [[ ! -s "$wallpaper_path" ]]; then
        echo "RAPTOR_WALLPAPER_PAYLOAD_MISSING: $wallpaper_path" >&2
        exit 1
    fi
    install -m 0644 "$wallpaper_path" \
        "/usr/share/wallpapers/RaptorOS/contents/images/$wallpaper_file"
done

# KPackage metadata: this is what makes Plasma's own wallpaper picker list
# the RaptorOS set. The image plugin reads the files in contents/images/.
cat << 'EOF' > /usr/share/wallpapers/RaptorOS/metadata.desktop
[Desktop Entry]
Name=RaptorOS
Comment=Raptor OS bundled wallpapers
X-KDE-PluginInfo-Author=Raptor OS
X-KDE-PluginInfo-Email=
X-KDE-PluginInfo-Name=RaptorOS
X-KDE-PluginInfo-Version=1.0
X-KDE-PluginInfo-Category=
X-KDE-PluginInfo-License=Unsplash License
X-KDE-PluginInfo-EnabledByDefault=true
EOF

echo "Bundled wallpapers written."

# ── Desktop widget (org.raptor.wallpaper) ─────────────────────────────────────
# Plasma's empty-desktop right-click menu is built into org.kde.plasma.folder
# and has no extension point — patching its QML would be overwritten by the
# next plasma-workspace update. So the wallpaper actions live on this small
# widget instead: its own right-click menu offers Open / Next / Random.
# Add it once from the desktop: right-click empty desktop → Add Widgets →
# Raptor Wallpaper. The widget just runs /usr/bin/raptor-wallpaper with
# --next / --random, so no new daemon or service is involved.
cat << 'EOF' > /usr/share/plasma/plasmoids/org.raptor.wallpaper/metadata.json
{
    "KPlugin": {
        "Authors": [
            {
                "Email": "",
                "Name": "Raptor OS"
            }
        ],
        "Description": "Raptor Wallpaper actions for the desktop — open the picker, or switch to the next or a random wallpaper.",
        "Icon": "raptor-wallpaper",
        "Id": "org.raptor.wallpaper",
        "License": "GPL-2.0+",
        "Name": "Raptor Wallpaper",
        "ServiceTypes": [
            "Plasma/Applet"
        ],
        "Version": "1.0",
        "Website": "https://github.com/Cerberus9-dev/Raptor-OS-Home-Edition"
    }
}
EOF

cat << 'EOF' > /usr/share/plasma/plasmoids/org.raptor.wallpaper/contents/ui/main.qml
// Raptor Wallpaper — desktop widget.
// Right-click the widget for Open / Next wallpaper / Random wallpaper.
// (Plasma's empty-desktop menu itself can't be extended, so this widget is
// the supported way to get wallpaper actions into a right-click menu.)
import QtQuick
import org.kde.plasma.plasmoid
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.plasma5support as Plasma5Support

PlasmoidItem {
    id: root

    toolTipMainText: i18n("Raptor Wallpaper")
    toolTipSubText: i18n("Right-click for wallpaper actions")
    preferredRepresentation: Plasmoid.fullRepresentation

    Plasmoid.contextualActions: [
        PlasmaCore.Action {
            text: i18n("Open Wallpaper Picker")
            icon.name: "raptor-wallpaper"
            onTriggered: runner.exec("/usr/bin/raptor-wallpaper-launch")
        },
        PlasmaCore.Action {
            text: i18n("Next Wallpaper")
            icon.name: "go-next"
            onTriggered: runner.exec("/usr/bin/raptor-wallpaper --next")
        },
        PlasmaCore.Action {
            text: i18n("Random Wallpaper")
            icon.name: "view-refresh"
            onTriggered: runner.exec("/usr/bin/raptor-wallpaper --random")
        }
    ]

    // Runs a command and forgets it. The executable engine reports back
    // through onNewData; disconnecting there keeps it from running twice.
    Plasma5Support.DataSource {
        id: runner
        engine: "executable"
        connectedSources: []
        onNewData: (sourceName, data) => {
            disconnectSource(sourceName)
        }
        function exec(cmd) {
            if (cmd) {
                connectSource(cmd)
            }
        }
    }

    fullRepresentation: Item {
        implicitWidth: 96
        implicitHeight: 96

        PlasmaCore.IconItem {
            anchors.fill: parent
            source: "raptor-wallpaper"
        }
        MouseArea {
            anchors.fill: parent
            onClicked: runner.exec("/usr/bin/raptor-wallpaper-launch")
        }
    }
}
EOF

# ── raptor-wallpaper Python app ────────────────────────────────────────────────
cat << 'PYEOF' > /usr/bin/raptor-wallpaper
#!/usr/bin/env python3
"""Raptor Wallpaper — gallery-style wallpaper picker with KDE Plasma integration."""

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
gi.require_version("GdkPixbuf", "2.0")
import hashlib
import json
import os
import random
import re
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path

from gi.repository import Adw, Gdk, GdkPixbuf, Gio, GLib, Gtk

CONFIG_FILE = Path.home() / ".config" / "raptor-wallpaper.json"
# KPackage bundle layout: metadata.desktop lives at the top, images in contents/images/.
BUNDLED_DIR = Path("/usr/share/wallpapers/RaptorOS/contents/images")
IMAGE_EXTS = (".png", ".jpg", ".jpeg", ".webp", ".bmp", ".svg")
# Converted frames are lossless PNGs. Keeping them in the cache means a
# wallpaper is only rendered once per source revision and screen size.
CONVERTED_DIR = Path(GLib.get_user_cache_dir()) / "raptor-wallpaper" / "converted"
# Desktop/lock-screen configs point at these copies, not at the disposable
# conversion cache: pruning old previews must never delete the wallpaper that
# is currently in use.
APPLIED_DIR = Path(GLib.get_user_data_dir()) / "raptor-wallpaper"

# How a source image is made to fit the screen. "smart" keeps the whole
# artwork at native resolution on a blurred copy of itself, so square/portrait
# art is never stretched, cropped, or watermarked. "fill" is an explicit crop
# for photos that should cover the screen. "original" leaves the file alone.
CONVERT_MODES = [
    ("Smart frame — keep the whole image", "smart"),
    ("Fill screen — crop the edges", "fill"),
    ("Original — no conversion", "original"),
]
CONVERT_MODE_VERSION = 1

# KDE org.kde.image wallpaper plugin FillMode values. These are Qt's
# QQuickImage::FillMode numbers (Stretch=0, PreserveAspectFit=1,
# PreserveAspectCrop=2, Tile=3, TileVertically=4, TileHorizontally=5, Pad=6):
# Plasma stores the same numbers in its FillMode config key.
FILL_MODES = [
    ("Fill",    2),   # PreserveAspectCrop — fills the screen, may crop
    ("Fit",     1),   # PreserveAspectFit — fits within screen, may letterbox
    ("Stretch", 0),   # Stretch — stretches to exactly fill, may distort
    ("Center",  6),   # Pad — no scaling, centred
    ("Tile",    3),   # Tile — repeats at original size
]
FILL_MODE_VERSION = 2

# v2.0 stored the wrong numbers (Fill=0, Fit=2, Stretch=1, Center=3, Tile=4),
# so a saved value means something different from what its name said. Map the
# old numbers to the correct ones once, keyed off fill_mode_version.
_LEGACY_FILL_MODES = {0: 2, 1: 0, 2: 1, 3: 6, 4: 3}


def load_config() -> dict:
    defaults = {
        "image": None,
        "fill_mode": 2,
        "fill_mode_version": FILL_MODE_VERSION,
        "convert_mode": "smart",
        "convert_mode_version": CONVERT_MODE_VERSION,
    }
    if not CONFIG_FILE.exists():
        return defaults
    migrated = False
    try:
        with CONFIG_FILE.open(encoding="utf-8") as stream:
            stored = json.load(stream)
        if not isinstance(stored, dict):
            raise TypeError("wallpaper settings must be a JSON object")
        image = stored.get("image")
        mode = stored.get("fill_mode", 2)
        convert_mode = stored.get("convert_mode", "smart")
        if image is not None and not isinstance(image, str):
            raise ValueError("saved wallpaper path is invalid")
        if convert_mode not in {value for _, value in CONVERT_MODES}:
            convert_mode = "smart"
        if stored.get("fill_mode_version") != FILL_MODE_VERSION:
            # Settings written by v2.0 or earlier used the wrong FillMode
            # numbers — translate them once instead of applying the wrong fit.
            if "fill_mode" in stored and isinstance(mode, int) and mode in _LEGACY_FILL_MODES:
                mode = _LEGACY_FILL_MODES[mode]
            migrated = True
        if not isinstance(mode, int) or mode not in {value for _, value in FILL_MODES}:
            raise ValueError("saved wallpaper fit mode is invalid")
        defaults.update({"image": image, "fill_mode": mode, "convert_mode": convert_mode})
    except (OSError, ValueError, TypeError, json.JSONDecodeError) as exc:
        backup = CONFIG_FILE.with_suffix(".json.corrupt")
        suffix = 1
        while backup.exists():
            backup = CONFIG_FILE.with_suffix(f".json.corrupt.{suffix}")
            suffix += 1
        try:
            CONFIG_FILE.replace(backup)
            print(f"[raptor-wallpaper] invalid settings preserved at {backup}: {exc}", file=sys.stderr)
        except OSError as backup_error:
            print(f"[raptor-wallpaper] could not read settings ({exc}) or preserve them ({backup_error})", file=sys.stderr)
    if migrated:
        save_config(defaults)
    return defaults


def save_config(cfg: dict) -> bool:
    CONFIG_FILE.parent.mkdir(parents=True, exist_ok=True)
    # One writer owns the full schema. Writing only the fields a caller
    # happened to pass made load_config treat the result as an old v2.0 file
    # and migrate it again, which flipped Fill into Fit on every restart.
    try:
        fill_mode = int(cfg.get("fill_mode", 2))
    except (TypeError, ValueError):
        fill_mode = 2
    if fill_mode not in {value for _, value in FILL_MODES}:
        fill_mode = 2
    convert_mode = cfg.get("convert_mode", "smart")
    if convert_mode not in {value for _, value in CONVERT_MODES}:
        convert_mode = "smart"
    image = cfg.get("image")
    if image is not None and not isinstance(image, str):
        image = None
    normalized = {
        "image": image,
        "fill_mode": fill_mode,
        "fill_mode_version": FILL_MODE_VERSION,
        "convert_mode": convert_mode,
        "convert_mode_version": CONVERT_MODE_VERSION,
    }
    temporary = CONFIG_FILE.with_suffix(".json.tmp")
    try:
        with temporary.open("w", encoding="utf-8") as stream:
            json.dump(normalized, stream, indent=2)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        temporary.replace(CONFIG_FILE)
        return True
    except OSError as exc:
        try:
            temporary.unlink(missing_ok=True)
        except OSError:
            pass
        print(f"[raptor-wallpaper] could not save config: {exc}", file=sys.stderr)
        return False


def remember_applied(image_path, fill_mode, convert_mode):
    return save_config({
        "image": os.fspath(image_path),
        "fill_mode": fill_mode,
        "convert_mode": convert_mode,
    })


def screen_size():
    """Return the primary monitor's physical pixel size. GDK geometry is in
    logical pixels, so a 4K panel at 200% must be multiplied by 2 before the
    wallpaper is rendered; otherwise Plasma upscales it and loses detail."""
    try:
        display = Gdk.Display.get_default()
        if display is not None:
            monitors = display.get_monitors()
            if monitors is not None:
                best = None
                for index in range(monitors.get_n_items()):
                    monitor = monitors.get_item(index)
                    geometry = monitor.get_geometry()
                    scale = max(1, int(monitor.get_scale_factor()))
                    width = geometry.width * scale
                    height = geometry.height * scale
                    if width < 640 or height < 480:
                        continue
                    # One image is applied to every desktop, so render for
                    # the largest panel instead of assuming monitor 0 is it.
                    if best is None or width * height > best[0] * best[1]:
                        best = (width, height)
                if best is not None:
                    return best
    except (AttributeError, GLib.Error, RuntimeError, TypeError) as exc:
        print(f"[raptor-wallpaper] could not read the monitor size: {exc}", file=sys.stderr)
    return 1920, 1080


def _load_source_pixbuf(path, target_width, target_height):
    """Decode once, apply EXIF orientation, and render SVGs at a useful size."""
    if path.suffix.lower() == ".svg":
        return GdkPixbuf.Pixbuf.new_from_file_at_scale(
            str(path), max(target_width, 1920), max(target_height, 1080), True
        )
    pixbuf = GdkPixbuf.Pixbuf.new_from_file(str(path))
    try:
        oriented = pixbuf.apply_embedded_orientation()
        if oriented is not None:
            pixbuf = oriented
    except (AttributeError, GLib.Error):
        pass
    return pixbuf


def _cover_pixbuf(pixbuf, width, height):
    """Scale proportionally and crop the centre — never stretch pixels."""
    source_width = max(1, pixbuf.get_width())
    source_height = max(1, pixbuf.get_height())
    scale = max(width / source_width, height / source_height)
    scaled_width = max(width, round(source_width * scale))
    scaled_height = max(height, round(source_height * scale))
    scaled = pixbuf.scale_simple(
        scaled_width, scaled_height, GdkPixbuf.InterpType.HYPER
    )
    if scaled is None:
        raise ValueError("the image could not be scaled")
    return scaled.new_subpixbuf(
        (scaled_width - width) // 2, (scaled_height - height) // 2, width, height
    )


def _soften_pixbuf(pixbuf, width, height):
    """Cheap, deterministic blur: shrink hard, then interpolate back up. It is
    a backdrop, not an upscale of the artwork, and it adds no generated detail."""
    tiny_width = max(1, width // 40)
    tiny_height = max(1, height // 40)
    tiny = pixbuf.scale_simple(
        tiny_width, tiny_height, GdkPixbuf.InterpType.BILINEAR
    )
    if tiny is None:
        return pixbuf
    softened = tiny.scale_simple(width, height, GdkPixbuf.InterpType.BILINEAR)
    return softened or pixbuf


def _smart_frame(pixbuf, width, height):
    """Keep every pixel of the artwork, at native resolution, on a blurred
    copy of itself. This is what turns a square painting into a 16:9 frame
    without cropping the text at its edges or stretching its faces."""
    source_width = max(1, pixbuf.get_width())
    source_height = max(1, pixbuf.get_height())

    background = _soften_pixbuf(_cover_pixbuf(pixbuf, width, height), width, height)
    shade = GdkPixbuf.Pixbuf.new(GdkPixbuf.Colorspace.RGB, True, 8, width, height)
    shade.fill(0x0b0f14a0)
    background.composite(
        shade, 0, 0, width, height, 0, 0, 1, 1,
        GdkPixbuf.InterpType.BILINEAR, 255,
    )

    # Never enlarge the artwork past 100%: a 736 px painting stays 736 px and
    # remains sharp, while the backdrop supplies the rest of the screen.
    scale = min(1.0, width / source_width, height / source_height)
    foreground_width = max(1, round(source_width * scale))
    foreground_height = max(1, round(source_height * scale))
    if scale < 0.999:
        foreground = pixbuf.scale_simple(
            foreground_width, foreground_height, GdkPixbuf.InterpType.HYPER
        )
        if foreground is None:
            raise ValueError("the artwork could not be scaled")
    else:
        foreground = pixbuf

    x = (width - foreground_width) // 2
    y = (height - foreground_height) // 2
    background.composite(
        foreground, x, y, foreground_width, foreground_height,
        x, y, 1, 1, GdkPixbuf.InterpType.HYPER, 255,
    )
    return background


def _persist_applied(image_path, name):
    """Copy a prepared image beside the app's data so cache pruning and source
    deletions cannot break the desktop or lock screen that uses it."""
    source = Path(image_path)
    APPLIED_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    suffix = source.suffix.lower() or ".png"
    destination = APPLIED_DIR / f"{name}{suffix}"
    temporary = destination.with_name(
        f".{destination.name}.{os.getpid()}.{threading.get_ident()}.tmp"
    )
    try:
        shutil.copy2(source, temporary)
        temporary.replace(destination)
    except OSError as exc:
        try:
            temporary.unlink(missing_ok=True)
        except OSError:
            pass
        raise ValueError(f"the wallpaper could not be kept for the session: {exc}") from exc
    return destination


def _prune_converted_cache(keep=16):
    # Never prune a frame that another apply/preview thread has just created
    # but not yet copied to APPLIED_DIR; only old previews are disposable.
    cutoff = time.time() - 60
    rendered = []
    try:
        for item in CONVERTED_DIR.glob("*.png"):
            try:
                if item.stat().st_mtime <= cutoff:
                    rendered.append(item)
            except OSError:
                continue
        rendered.sort(key=lambda item: item.stat().st_mtime, reverse=True)
    except OSError:
        return
    for stale in rendered[keep:]:
        try:
            stale.unlink()
        except OSError:
            pass


def _paths_equal(first, second):
    try:
        return Path(first).expanduser().resolve() == Path(second).expanduser().resolve()
    except (OSError, RuntimeError):
        return os.fspath(first) == os.fspath(second)


def prepare_wallpaper(image_path, mode="smart", target_size=None):
    """Return a lossless PNG sized for the screen, cached per source revision.

    No network call, no generated pixels and no watermark: the output is the
    original artwork plus a blurred, darkened copy of the same artwork. The
    source is never overwritten.
    """
    source = Path(image_path).expanduser()
    if not source.is_file() or source.suffix.lower() not in IMAGE_EXTS:
        raise ValueError("choose an existing supported image")
    if mode not in {value for _, value in CONVERT_MODES}:
        raise ValueError("unknown wallpaper conversion mode")
    if mode == "original":
        return source

    width, height = target_size or screen_size()
    width, height = int(width), int(height)
    if width < 320 or height < 240:
        raise ValueError("the screen size is not usable")

    try:
        stat = source.stat()
    except OSError as exc:
        raise ValueError(f"the image could not be read: {exc}") from exc
    key = (
        f"{source.resolve()}|{stat.st_mtime_ns}|{stat.st_size}|"
        f"{width}x{height}|{mode}|{CONVERT_MODE_VERSION}"
    )
    digest = hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]
    stem = re.sub(r"[^A-Za-z0-9._-]+", "-", source.stem).strip("-.")[:48] or "wallpaper"
    CONVERTED_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    output = CONVERTED_DIR / f"{stem}-{width}x{height}-{mode}-{digest}.png"
    try:
        if output.is_file() and output.stat().st_size > 0:
            return output
    except OSError:
        pass

    pixbuf = _load_source_pixbuf(source, width, height)
    result = _cover_pixbuf(pixbuf, width, height) if mode == "fill" else _smart_frame(pixbuf, width, height)
    temporary = output.with_name(
        f".{output.name}.{os.getpid()}.{threading.get_ident()}.tmp"
    )
    try:
        result.savev(str(temporary), "png", [], [])
        temporary.replace(output)
    except (GLib.Error, OSError) as exc:
        try:
            temporary.unlink(missing_ok=True)
        except OSError:
            pass
        raise ValueError(f"the converted wallpaper could not be saved: {exc}") from exc
    _prune_converted_cache()
    return output


def scan_gallery_images():
    """Bundled Raptor wallpapers first, then anything in ~/Pictures and
    ~/Pictures/Wallpapers, most-recently-modified first within each group."""
    images = []

    folders = (BUNDLED_DIR, Path.home() / "Pictures", Path.home() / "Pictures" / "Wallpapers")
    for index, folder in enumerate(folders):
        if not folder.is_dir():
            continue
        try:
            candidates = [p for p in folder.iterdir() if p.is_file() and p.suffix.lower() in IMAGE_EXTS]
            if index == 0:
                images.extend(sorted(candidates))
            else:
                def modified(path):
                    try:
                        return path.stat().st_mtime
                    except OSError:
                        return 0
                images.extend(sorted(candidates, key=modified, reverse=True))
        except OSError as exc:
            print(f"[raptor-wallpaper] cannot scan {folder}: {exc}", file=sys.stderr)

    seen = set()
    unique = []
    for p in images:
        rp = str(p.resolve())
        if rp not in seen:
            seen.add(rp)
            unique.append(p)
    return unique


def is_xfce_session():
    desktop = (
        os.environ.get("XDG_CURRENT_DESKTOP", "")
        + ":"
        + os.environ.get("DESKTOP_SESSION", "")
    ).lower()
    return "xfce" in desktop


def apply_lockscreen_wallpaper(image_path, fill_mode=2, convert_mode="smart", target_size=None):
    """Set the lock-screen image without changing the desktop wallpaper.

    On Plasma this writes the KDE lock-screen config (kscreenlockerrc) and
    leaves the desktop alone. On Xfce there is no separate lock-screen
    image: xfce4-screensaver shows the desktop wallpaper, so the closest
    meaningful action is to set the desktop wallpaper (which is what the
    lock screen then shows) and say so plainly.
    """
    path = Path(image_path).expanduser()
    if not path.is_file() or path.suffix.lower() not in IMAGE_EXTS:
        return False, "Choose an existing supported image file"
    try:
        path = _persist_applied(
            prepare_wallpaper(path, convert_mode, target_size), "lockscreen"
        )
    except (ValueError, OSError) as exc:
        return False, f"Could not prepare the lock-screen image: {exc}"
    desktop = (
        os.environ.get("XDG_CURRENT_DESKTOP", "")
        + ":"
        + os.environ.get("DESKTOP_SESSION", "")
    ).lower()
    is_kde = "kde" in desktop or "plasma" in desktop

    if is_xfce_session():
        if not shutil.which("xfconf-query"):
            return False, "Xfce's xfconf-query is unavailable, so the wallpaper could not be set"
        ok, _msg = apply_wallpaper(path, fill_mode, "original", target_size)
        if ok:
            return True, "On Xfce the lock screen shows the desktop wallpaper, so the wallpaper was set — lock the screen to see it."
        return False, "Could not set the wallpaper on Xfce"

    if is_kde:
        writer = shutil.which("kwriteconfig6")
        if not writer:
            return False, "KDE configuration utility kwriteconfig6 is unavailable"
        base = [
            writer, "--file", "kscreenlockerrc",
            "--group", "Greeter", "--group", "Wallpaper",
            "--group", "org.kde.image", "--group", "General",
        ]
        try:
            plugin = subprocess.run(
                [writer, "--file", "kscreenlockerrc", "--group", "Greeter",
                 "--key", "WallpaperPlugin", "org.kde.image"],
                check=False, capture_output=True, text=True, timeout=10,
            )
            if plugin.returncode != 0:
                return False, plugin.stderr.strip() or "Could not configure the lock-screen image plugin"
            # KDE's own wallpaper portal stores a file:// URL here, not a bare
            # path; using the URI avoids failures with spaces and non-ASCII names.
            image_uri = path.resolve().as_uri()
            for key in ("Image", "PreviewImage"):
                result = subprocess.run(
                    base + ["--key", key, image_uri],
                    check=False, capture_output=True, text=True, timeout=10,
                )
                if result.returncode != 0:
                    return False, result.stderr.strip() or f"Could not save lock-screen {key}"
            return True, "Lock-screen wallpaper saved. Lock the screen again to see the change."
        except (OSError, subprocess.TimeoutExpired) as exc:
            return False, f"Could not update lock-screen settings: {exc}"

    return False, "Lock-screen wallpapers are supported on KDE Plasma and Xfce"


def apply_wallpaper(image_path, fill_mode, convert_mode="smart", target_size=None):
    """Apply the wallpaper. On Xfce set the desktop backdrop directly with
    xfconf-query; on Plasma use KDE's scripting bridge (sets both Image and
    FillMode together), falling back to plasma-apply-wallpaperimage.

    The source is converted for the actual screen first, so square art and
    portrait photos fill a 16:9 desktop without being stretched or cropped.
    """
    image_path = os.path.abspath(os.fspath(image_path))
    if not os.path.isfile(image_path) or Path(image_path).suffix.lower() not in IMAGE_EXTS:
        return False, "Select an existing supported image file"
    try:
        image_path = os.fspath(_persist_applied(
            prepare_wallpaper(image_path, convert_mode, target_size), "desktop"
        ))
    except (ValueError, OSError) as exc:
        return False, f"Could not prepare the wallpaper: {exc}"
    # The path is embedded in a JavaScript string that Plasma evaluates, and in
    # a URL. Both must be escaped: a filename containing a quote, backslash, '#'
    # or '%' used to break the script (or inject into it) and fail silently.
    import json
    from urllib.parse import quote
    image_url = "file://" + quote(os.path.abspath(image_path))
    try:
        fill = int(fill_mode)
    except (TypeError, ValueError):
        fill = 2
    # Xfce path: xfconf-query sets the backdrop image and style for the
    # primary monitor (screen0/monitor0, workspace0). xfconf image-style
    # values are 0 Auto, 1 Centered, 2 Tiled, 3 Stretched, 4 Scaled,
    # 5 Zoomed; Raptor's fill modes map Fill->Zoomed, Fit->Scaled,
    # Stretch->Stretched, Center->Centered, Tile->Tiled. Only the primary
    # monitor is set — multi-monitor setups can set the rest in Xfce's
    # Desktop settings. xfconf-query is absent on Plasma, so this branch
    # is skipped there and the Plasma path below runs instead.
    xfconf = shutil.which("xfconf-query")
    if xfconf:
        style = {2: 5, 1: 4, 0: 3, 6: 1, 3: 2}.get(fill, 5)
        try:
            image_result = subprocess.run(
                [xfconf, "-c", "xfce4-desktop",
                 "-p", "/backdrop/screen0/monitor0/workspace0/last-image",
                 "-n", "-t", "string", "-s", image_path],
                check=False, capture_output=True, text=True, timeout=5,
            )
            if image_result.returncode == 0:
                subprocess.run(
                    [xfconf, "-c", "xfce4-desktop",
                     "-p", "/backdrop/screen0/monitor0/workspace0/image-style",
                     "-n", "-t", "int", "-s", str(style)],
                    check=False, capture_output=True, text=True, timeout=5,
                )
                return True, "Wallpaper applied"
        except (OSError, subprocess.SubprocessError) as exc:
            print(f"[raptor-wallpaper] xfconf failed: {exc}", file=sys.stderr)
    script = f"""
var allDesktops = desktops();
for (var i = 0; i < allDesktops.length; i++) {{
    var d = allDesktops[i];
    d.wallpaperPlugin = "org.kde.image";
    d.currentConfigGroup = ["Wallpaper", "org.kde.image", "General"];
    d.writeConfig("Image", {json.dumps(image_url)});
    d.writeConfig("FillMode", {fill});
    d.reloadConfig();
}}
"""
    for qdbus_cmd in ("qdbus6", "qdbus"):
        try:
            result = subprocess.run(
                [qdbus_cmd, "org.kde.plasmashell", "/PlasmaShell",
                 "org.kde.PlasmaShell.evaluateScript", script],
                check=False, capture_output=True, text=True, timeout=5,
            )
            if result.returncode == 0:
                return True, "Wallpaper applied"
        except FileNotFoundError:
            continue
        except (OSError, subprocess.SubprocessError) as exc:
            print(f"[raptor-wallpaper] {qdbus_cmd} failed: {exc}", file=sys.stderr)
            continue

    # plasma-apply-wallpaperimage gained --fill-mode in Plasma 6.2; older
    # releases reject the unknown option, so retry plain if it complains.
    for fallback_cmd in (
        ["plasma-apply-wallpaperimage", "--fill-mode", str(fill), image_path],
        ["plasma-apply-wallpaperimage", image_path],
    ):
        try:
            result = subprocess.run(
                fallback_cmd,
                check=False, capture_output=True, text=True, timeout=5,
            )
            if result.returncode == 0:
                if "--fill-mode" in fallback_cmd:
                    return True, "Wallpaper applied"
                return True, "Wallpaper applied (fit mode not changed — set manually if needed)"
        except (OSError, subprocess.SubprocessError) as exc:
            print(f"[raptor-wallpaper] {fallback_cmd[0]} failed: {exc}", file=sys.stderr)
            continue

    return False, "Plasma is not responding — is a session running?"


def load_picture_async(picture, image_path, width, height):
    """Load an image off the main thread, scaled to the size the widget will
    actually show, then hand the pixbuf to the Gtk.Picture. Loading on the
    main thread froze the window while a big photo (or a slow SVG render)
    was decoded; this keeps the gallery scrolling while thumbnails fill in.
    Falls back to Gtk.Picture's own loader if the pixbuf load fails."""
    path = os.fspath(image_path)

    def worker():
        try:
            pixbuf = GdkPixbuf.Pixbuf.new_from_file_at_scale(path, width, height, True)
        except (GLib.Error, OSError, ValueError):
            pixbuf = None
        GLib.idle_add(_set_picture, pixbuf)

    def _set_picture(pixbuf):
        try:
            if pixbuf is not None:
                picture.set_pixbuf(pixbuf)
            else:
                picture.set_filename(path)
        except (GLib.Error, OSError, TypeError) as exc:
            print(f"[raptor-wallpaper] could not show {path}: {exc}", file=sys.stderr)
        return False

    threading.Thread(target=worker, daemon=True).start()


class WallpaperCard(Gtk.Button):
    """A single clickable thumbnail in the gallery grid."""

    def __init__(self, image_path, on_select):
        super().__init__()
        self.image_path = image_path
        self.add_css_class("flat")
        self.add_css_class("card")
        self.set_size_request(240, 150)

        overlay = Gtk.Overlay()
        self.set_child(overlay)

        picture = Gtk.Picture()
        picture.set_content_fit(Gtk.ContentFit.COVER)
        picture.set_halign(Gtk.Align.FILL)
        picture.set_valign(Gtk.Align.FILL)
        load_picture_async(picture, image_path, 480, 300)
        overlay.set_child(picture)

        self.check = Gtk.Image.new_from_icon_name("object-select-symbolic")
        self.check.set_pixel_size(22)
        self.check.set_halign(Gtk.Align.END)
        self.check.set_valign(Gtk.Align.START)
        self.check.set_margin_top(6)
        self.check.set_margin_end(6)
        self.check.add_css_class("selected-check")
        self.check.set_visible(False)
        overlay.add_overlay(self.check)

        self.connect("clicked", lambda *_: on_select(self))

    def set_selected(self, selected):
        self.check.set_visible(selected)
        if selected:
            self.add_css_class("wallpaper-selected")
        else:
            self.remove_css_class("wallpaper-selected")


class RaptorWallpaperWindow(Adw.ApplicationWindow):
    def __init__(self, app):
        super().__init__(application=app)
        self.set_title("Raptor Wallpaper")
        self.set_default_size(760, 620)

        self._cfg = load_config()
        self._selected_path = self._cfg.get("image")
        self._fill_mode = self._cfg.get("fill_mode", 2)
        self._convert_mode = self._cfg.get("convert_mode", "smart")
        self._screen_size = screen_size()
        self._cards = []
        self._search_text = ""
        self._monitors = []
        self._watched_folders = set()
        self._gallery_reload_source = 0
        self._config_reload_source = 0
        self._preview_generation = 0

        self._build_ui()
        self._populate_gallery()
        self._watch_sources()

    def _build_ui(self):
        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.set_content(root)

        hb = Adw.HeaderBar()
        root.append(hb)

        browse_btn = Gtk.Button()
        browse_btn.set_child(Gtk.Image.new_from_icon_name("folder-open-symbolic"))
        browse_btn.set_tooltip_text("Browse for an image…")
        browse_btn.connect("clicked", self._on_browse_clicked)
        hb.pack_start(browse_btn)

        refresh_btn = Gtk.Button()
        refresh_btn.set_child(Gtk.Image.new_from_icon_name("view-refresh-symbolic"))
        refresh_btn.set_tooltip_text("Rescan your Pictures folder now")
        refresh_btn.connect("clicked", lambda *_: self._reload_gallery())
        hb.pack_end(refresh_btn)

        self.toast_overlay = Adw.ToastOverlay()
        self.toast_overlay.set_vexpand(True)
        root.append(self.toast_overlay)

        scroll = Gtk.ScrolledWindow()
        scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        self.toast_overlay.set_child(scroll)

        content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16)
        content.set_margin_top(20)
        content.set_margin_bottom(20)
        content.set_margin_start(20)
        content.set_margin_end(20)
        scroll.set_child(content)

        gallery_label = Gtk.Label(label="Choose a wallpaper", xalign=0)
        gallery_label.add_css_class("title-2")
        content.append(gallery_label)

        self.preview = Gtk.Picture()
        # Show the whole converted frame, not a centre crop: the point of the
        # preview is to prove that edge text and faces survived conversion.
        self.preview.set_content_fit(Gtk.ContentFit.CONTAIN)
        self.preview.set_size_request(-1, 240)
        self.preview.set_halign(Gtk.Align.FILL)
        self.preview.set_valign(Gtk.Align.FILL)
        self.preview.add_css_class("card")
        content.append(self.preview)

        self.selected_label = Gtk.Label(label="No wallpaper selected", xalign=0)
        self.selected_label.add_css_class("heading")
        content.append(self.selected_label)

        subtitle = Gtk.Label(
            label="Click any thumbnail to preview it, then Apply below. "
                  "Includes Raptor OS wallpapers and images from your Pictures folder. "
                  "New images appear here automatically.",
            xalign=0, wrap=True
        )
        subtitle.add_css_class("dim-label")
        content.append(subtitle)

        self.flow_box = Gtk.FlowBox()
        self.flow_box.set_valign(Gtk.Align.START)
        self.flow_box.set_max_children_per_line(4)
        self.flow_box.set_min_children_per_line(2)
        self.flow_box.set_selection_mode(Gtk.SelectionMode.NONE)
        self.flow_box.set_filter_func(self._filter_wallpaper_card)
        self.flow_box.set_row_spacing(12)
        self.flow_box.set_column_spacing(12)
        content.append(self.flow_box)

        # Gtk.FlowBox has no set_placeholder (only Gtk.ListBox does) — the old
        # call raised AttributeError and the window never opened. The empty
        # state is a plain StatusPage below the grid, shown only when the
        # search filters everything out.
        self.empty_state = Adw.StatusPage()
        self.empty_state.set_icon_name("image-missing-symbolic")
        self.empty_state.set_title("No matching wallpapers")
        self.empty_state.set_description("Try a different search or browse for an image.")
        self.empty_state.set_visible(False)
        content.append(self.empty_state)

        self.gallery_search = Gtk.SearchEntry()
        self.gallery_search.set_placeholder_text("Search wallpapers…")
        self.gallery_search.connect("search-changed", self._on_gallery_search_changed)
        content.insert_child_after(self.gallery_search, subtitle)

        options_group = Adw.PreferencesGroup(title="Display Options")
        content.append(options_group)

        self.fill_row = Adw.ComboRow()
        self.fill_row.set_title("Fit mode")
        self.fill_row.set_subtitle("How the image fills your screen")
        fill_model = Gtk.StringList.new([name for name, _ in FILL_MODES])
        self.fill_row.set_model(fill_model)
        current_index = next(
            (i for i, (_, v) in enumerate(FILL_MODES) if v == self._fill_mode), 0
        )
        self.fill_row.set_selected(current_index)
        self.fill_row.connect("notify::selected", self._on_fill_mode_changed)
        options_group.add(self.fill_row)

        self.convert_row = Adw.ComboRow()
        self.convert_row.set_title("If the image isn't 16:9")
        self.convert_row.set_subtitle(
            "Smart frame keeps every pixel at its original size on a blurred "
            "copy of the same image — no stretching, cropping, or generated detail."
        )
        convert_model = Gtk.StringList.new([name for name, _ in CONVERT_MODES])
        self.convert_row.set_model(convert_model)
        convert_index = next(
            (i for i, (_, value) in enumerate(CONVERT_MODES) if value == self._convert_mode),
            0,
        )
        self.convert_row.set_selected(convert_index)
        self.convert_row.connect("notify::selected", self._on_convert_mode_changed)
        options_group.add(self.convert_row)

        conversion_note = Gtk.Label(
            label="Conversions are made on this computer, saved losslessly as PNG, "
                  "and never uploaded. Your original file is left untouched.",
            xalign=0, wrap=True,
        )
        conversion_note.add_css_class("dim-label")
        content.append(conversion_note)

        btn_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        btn_box.set_halign(Gtk.Align.CENTER)
        btn_box.set_margin_top(4)
        content.append(btn_box)

        self.apply_btn = Gtk.Button(label="Apply Desktop Wallpaper")
        self.apply_btn.add_css_class("suggested-action")
        self.apply_btn.add_css_class("pill")
        self.apply_btn.connect("clicked", self._on_apply_clicked)
        btn_box.append(self.apply_btn)

        self.lock_btn = Gtk.Button(label="Apply to Lock Screen")
        self.lock_btn.add_css_class("pill")
        if shutil.which("kwriteconfig6"):
            self.lock_btn.set_tooltip_text("Use the selected image for the KDE lock screen without changing the desktop wallpaper")
        else:
            self.lock_btn.set_tooltip_text("On Xfce the lock screen shows the desktop wallpaper, so this sets the desktop wallpaper too")
        self.lock_btn.connect("clicked", self._on_lock_clicked)
        btn_box.append(self.lock_btn)

        self.spinner = Gtk.Spinner()
        btn_box.append(self.spinner)

        css = Gtk.CssProvider()
        css.load_from_string("""
            .wallpaper-selected {
                outline: 3px solid #33FF33;
                outline-offset: -3px;
                border-radius: 8px;
            }
            .selected-check {
                color: #33FF33;
                background-color: rgba(10, 14, 18, 0.75);
                border-radius: 999px;
                padding: 2px;
            }
        """)
        display = Gdk.Display.get_default()
        if display is not None:
            Gtk.StyleContext.add_provider_for_display(
                display, css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
            )

    def _on_gallery_search_changed(self, entry):
        self._search_text = entry.get_text().strip().casefold()
        self.flow_box.invalidate_filter()
        # Filtering runs after this returns, so check visibility on idle.
        GLib.idle_add(self._update_empty_state)

    def _filter_wallpaper_card(self, child):
        card = child.get_child()
        if not card:
            return False
        if not self._search_text:
            return True
        return self._search_text in card.image_path.name.casefold()

    def _update_empty_state(self):
        visible = 0
        child = self.flow_box.get_first_child()
        while child is not None:
            if child.get_visible():
                visible += 1
            child = child.get_next_sibling()
        self.empty_state.set_visible(visible == 0)
        return False

    def _populate_gallery(self):
        # Clear first: the same cards must not accumulate when a file monitor
        # event or the refresh button rescans the folders.
        for card in self._cards:
            self.flow_box.remove(card)
        self._cards.clear()
        for image_path in scan_gallery_images():
            self._add_card(image_path)
        if self._selected_path and Path(self._selected_path).is_file():
            if not any(_paths_equal(card.image_path, self._selected_path) for card in self._cards):
                # A wallpaper applied from Dolphin or the widget may live outside
                # Pictures. Keep it in the grid so it still has a selected card.
                self._add_card(Path(self._selected_path), select_after=True)
        else:
            self._selected_path = None
            self.preview.set_pixbuf(None)
            self.selected_label.set_text("No wallpaper selected")
        self.flow_box.invalidate_filter()
        self._update_empty_state()

    def _watch_folder(self, folder):
        try:
            key = str(folder.resolve())
        except (OSError, RuntimeError):
            key = str(folder)
        if key in self._watched_folders or not folder.is_dir():
            return
        try:
            monitor = Gio.File.new_for_path(str(folder)).monitor_directory(
                Gio.FileMonitorFlags.NONE, None
            )
            if monitor is not None:
                monitor.connect("changed", self._on_gallery_changed)
                self._monitors.append(monitor)
                self._watched_folders.add(key)
        except GLib.Error as exc:
            print(f"[raptor-wallpaper] cannot watch {folder}: {exc}", file=sys.stderr)

    def _watch_sources(self):
        """Watch the gallery folders and the settings file. New images and
        wallpapers applied from elsewhere show up without restarting the app."""
        folders = {
            BUNDLED_DIR,
            Path.home() / "Pictures",
            Path.home() / "Pictures" / "Wallpapers",
        }
        for folder in folders:
            self._watch_folder(folder)
        # If ~/Pictures is created after the app opened, watch the home folder
        # for that one name so the new gallery folder starts updating too.
        try:
            home_monitor = Gio.File.new_for_path(str(Path.home())).monitor_directory(
                Gio.FileMonitorFlags.NONE, None
            )
            if home_monitor is not None:
                home_monitor.connect("changed", self._on_home_changed)
                self._monitors.append(home_monitor)
        except GLib.Error as exc:
            print(f"[raptor-wallpaper] cannot watch the home folder: {exc}", file=sys.stderr)
        # Watch the config folder, not the file inode: save_config writes a
        # temporary file and renames it into place, which detaches a file
        # monitor from the new file on some GIO backends.
        try:
            CONFIG_FILE.parent.mkdir(parents=True, exist_ok=True)
            monitor = Gio.File.new_for_path(str(CONFIG_FILE.parent)).monitor_directory(
                Gio.FileMonitorFlags.NONE, None
            )
            if monitor is not None:
                monitor.connect("changed", self._on_config_changed)
                self._monitors.append(monitor)
        except (GLib.Error, OSError) as exc:
            print(f"[raptor-wallpaper] cannot watch settings: {exc}", file=sys.stderr)

    def _on_home_changed(self, _monitor, file, other_file, _event_type):
        names = {
            item.get_basename()
            for item in (file, other_file)
            if item is not None
        }
        if names.isdisjoint({"Pictures", "Wallpapers"}):
            return
        self._watch_folder(Path.home() / "Pictures")
        self._watch_folder(Path.home() / "Pictures" / "Wallpapers")
        if self._gallery_reload_source:
            return
        self._gallery_reload_source = GLib.timeout_add(300, self._reload_gallery)

    def _on_gallery_changed(self, _monitor, _file, _other_file, _event_type):
        # A new Wallpapers subfolder may have appeared inside Pictures; add its
        # monitor before the debounced rescan so later additions stay live.
        self._watch_folder(Path.home() / "Pictures" / "Wallpapers")
        # A save can produce several events (create, change, close-write). One
        # short debounce keeps a bulk copy from rebuilding the grid repeatedly.
        if self._gallery_reload_source:
            return
        self._gallery_reload_source = GLib.timeout_add(300, self._reload_gallery)

    def _reload_gallery(self):
        self._gallery_reload_source = 0
        self._populate_gallery()
        return False

    def _on_config_changed(self, _monitor, file, other_file, _event_type):
        # Atomic saves report the temp file as `file` and the real config as
        # `other_file` on RENAMED, so checking only the first name missed the
        # event that matters. Both names are accepted here.
        names = {
            item.get_basename()
            for item in (file, other_file)
            if item is not None
        }
        expected = {CONFIG_FILE.name, CONFIG_FILE.name + ".tmp"}
        if names.isdisjoint(expected):
            return
        if self._config_reload_source:
            return
        self._config_reload_source = GLib.timeout_add(250, self._reload_config)

    def _reload_config(self):
        self._config_reload_source = 0
        cfg = load_config()
        self._cfg = cfg
        self._fill_mode = cfg.get("fill_mode", 2)
        self._convert_mode = cfg.get("convert_mode", "smart")
        for index, (_name, value) in enumerate(FILL_MODES):
            if value == self._fill_mode:
                self.fill_row.set_selected(index)
                break
        for index, (_name, value) in enumerate(CONVERT_MODES):
            if value == self._convert_mode:
                self.convert_row.set_selected(index)
                break
        selected = cfg.get("image")
        if selected and Path(selected).is_file():
            changed = not _paths_equal(selected, self._selected_path or "")
            self._selected_path = selected
            card = next(
                (c for c in self._cards if _paths_equal(c.image_path, selected)), None
            )
            if card is None:
                card = self._add_card(Path(selected), select_after=True)
            elif changed:
                self._select_card(card)
        else:
            # The selected file was removed or the config was cleared. Do not
            # keep showing a preview of a wallpaper that no longer exists.
            self._selected_path = None
            self.preview.set_pixbuf(None)
            self.selected_label.set_text("No wallpaper selected")
        return False

    def _add_card(self, image_path, select_after=False):
        card = WallpaperCard(image_path, self._on_card_selected)
        self.flow_box.append(card)
        self._cards.append(card)
        if select_after or (self._selected_path and _paths_equal(image_path, self._selected_path)):
            self._select_card(card)
        return card

    def _on_card_selected(self, card):
        self._select_card(card)

    def _select_card(self, card):
        for c in self._cards:
            c.set_selected(c is card)
        self._selected_path = str(card.image_path)
        self.selected_label.set_text(card.image_path.name)
        self._update_preview(card.image_path)

    def _update_preview(self, image_path):
        """Render the converted frame for the preview, not the raw square image.
        The generation check discards a slow render whose selection is stale."""
        self._preview_generation += 1
        generation = self._preview_generation
        mode = self._convert_mode
        source = os.fspath(image_path)
        # Keep the preview in the same aspect ratio as the screen that will
        # receive the final wallpaper (ultrawide panels are not 16:9).
        screen_width, screen_height = self._screen_size
        preview_width = 1280
        preview_height = max(1, round(preview_width * screen_height / screen_width))

        def worker():
            try:
                prepared = (
                    source if mode == "original"
                    else str(prepare_wallpaper(source, mode, (preview_width, preview_height)))
                )
            except (ValueError, OSError) as exc:
                print(f"[raptor-wallpaper] preview failed: {exc}", file=sys.stderr)
                prepared = source
            GLib.idle_add(self._set_preview, generation, prepared)

        threading.Thread(target=worker, daemon=True).start()

    def _set_preview(self, generation, path):
        if generation != self._preview_generation:
            return False
        load_picture_async(self.preview, path, 1400, 900)
        return False

    def _on_convert_mode_changed(self, row, _param):
        index = row.get_selected()
        if 0 <= index < len(CONVERT_MODES):
            self._convert_mode = CONVERT_MODES[index][1]
            if self._selected_path and Path(self._selected_path).is_file():
                self._update_preview(self._selected_path)

    def _on_browse_clicked(self, _btn):
        dialog = Gtk.FileChooserDialog(
            title="Select an Image",
            transient_for=self,
            action=Gtk.FileChooserAction.OPEN,
        )
        dialog.add_buttons(
            "Cancel", Gtk.ResponseType.CANCEL,
            "Select", Gtk.ResponseType.OK,
        )
        image_filter = Gtk.FileFilter()
        image_filter.set_name("Images")
        for pattern in ("*.png", "*.jpg", "*.jpeg", "*.webp", "*.bmp", "*.svg"):
            image_filter.add_pattern(pattern)
        dialog.add_filter(image_filter)

        pictures = Path.home() / "Pictures"
        if pictures.is_dir():
            dialog.set_current_folder(Gio.File.new_for_path(str(pictures)))

        dialog.connect("response", self._on_file_chosen)
        dialog.present()

    def _on_file_chosen(self, dialog, response):
        if response == Gtk.ResponseType.OK:
            file = dialog.get_file()
            raw_path = file.get_path() if file else None
            if not raw_path:
                self._toast("That image location cannot be opened")
            else:
                path = Path(raw_path)
                if not path.is_file() or path.suffix.lower() not in IMAGE_EXTS:
                    self._toast("Choose a supported image file")
                else:
                    existing = next((card for card in self._cards if card.image_path.resolve() == path.resolve()), None)
                    if existing:
                        self._select_card(existing)
                    else:
                        card = WallpaperCard(path, self._on_card_selected)
                        self.flow_box.prepend(card)
                        self._cards.insert(0, card)
                        self._select_card(card)
        GLib.idle_add(self._update_empty_state)
        dialog.close()

    def _on_fill_mode_changed(self, row, _param):
        idx = row.get_selected()
        if 0 <= idx < len(FILL_MODES):
            self._fill_mode = FILL_MODES[idx][1]

    def _on_apply_clicked(self, _btn):
        if not self._selected_path or not Path(self._selected_path).exists():
            self._toast("Select a wallpaper first")
            return

        selected_path = self._selected_path
        fill_mode = self._fill_mode
        convert_mode = self._convert_mode
        screen = self._screen_size
        self.apply_btn.set_sensitive(False)
        self.lock_btn.set_sensitive(False)
        self.spinner.start()

        def worker():
            ok, msg = apply_wallpaper(selected_path, fill_mode, convert_mode, screen)
            if ok and not remember_applied(selected_path, fill_mode, convert_mode):
                msg += " (settings could not be saved)"
            GLib.idle_add(self._on_apply_done, ok, msg)

        threading.Thread(target=worker, daemon=True).start()

    def _on_apply_done(self, ok, msg):
        self.spinner.stop()
        self.apply_btn.set_sensitive(True)
        self.lock_btn.set_sensitive(True)
        self._toast(msg)

    def _on_lock_clicked(self, _btn):
        if not self._selected_path or not Path(self._selected_path).is_file():
            self._toast("Select an existing wallpaper first")
            return
        selected_path = self._selected_path
        self.apply_btn.set_sensitive(False)
        self.lock_btn.set_sensitive(False)
        self.spinner.start()
        fill_mode = self._fill_mode
        convert_mode = self._convert_mode
        screen = self._screen_size

        def worker():
            ok, msg = apply_lockscreen_wallpaper(
                selected_path, fill_mode, convert_mode, screen
            )
            if ok and is_xfce_session() and not remember_applied(
                selected_path, fill_mode, convert_mode
            ):
                msg += " (settings could not be saved)"
            GLib.idle_add(self._on_lock_done, ok, msg)

        threading.Thread(target=worker, daemon=True).start()

    def _on_lock_done(self, ok, msg):
        self.spinner.stop()
        self.apply_btn.set_sensitive(True)
        self.lock_btn.set_sensitive(True)
        self._toast(msg)

    def _toast(self, msg):
        # Non-blocking and self-dismissing: applying a wallpaper must not leave
        # a dialog the user has to close. Errors are toasts too; the full log
        # is still written by raptor-wallpaper-launch for real startup failures.
        toast = Adw.Toast.new(msg)
        toast.set_timeout(3)
        self.toast_overlay.add_toast(toast)


class RaptorWallpaperApp(Adw.Application):
    def __init__(self):
        super().__init__(application_id="io.github.cerberus9dev.raptorwallpaper")
        self.connect("activate", self.on_activate)

    def on_activate(self, app):
        win = RaptorWallpaperWindow(app)
        win.present()


def _parse_fill_mode_arg(argv, default):
    """--fill-mode N anywhere on the command line, or the default."""
    if "--fill-mode" in argv:
        try:
            value = int(argv[argv.index("--fill-mode") + 1])
        except (ValueError, IndexError):
            return default
        if value in {v for _, v in FILL_MODES}:
            return value
    return default


def main():
    # --apply <path> [--fill-mode N] : headless mode for the Dolphin
    # right-click context menu. Applies the given image immediately with the
    # last-used fit mode (or the one passed) and exits — no window opens.
    # This is what makes "right-click an image → set as wallpaper" work the
    # way it does in Windows Explorer.
    if len(sys.argv) >= 3 and sys.argv[1] == "--apply":
        image_path = os.path.abspath(sys.argv[2])
        cfg = load_config()
        fill_mode = _parse_fill_mode_arg(sys.argv, cfg.get("fill_mode", 2))
        convert_mode = cfg.get("convert_mode", "smart")
        ok, msg = apply_wallpaper(
            image_path, fill_mode, convert_mode, screen_size()
        )
        if ok and not remember_applied(image_path, fill_mode, convert_mode):
            msg += " (settings could not be saved)"
        print(msg)
        sys.exit(0 if ok else 1)

    # --next / --random : headless mode for the desktop widget's right-click
    # menu. Steps to the next wallpaper in gallery order, or picks a random
    # one, using the saved fit mode. Gallery order is bundled Raptor
    # wallpapers first, then ~/Pictures and ~/Pictures/Wallpapers newest first.
    if len(sys.argv) >= 2 and sys.argv[1] in ("--next", "--random"):
        cfg = load_config()
        images = [str(p) for p in scan_gallery_images()]
        if not images:
            print("No wallpapers found")
            sys.exit(1)
        current = cfg.get("image")
        if sys.argv[1] == "--random":
            pool = [p for p in images if p != current] or images
            choice = random.choice(pool)
        else:
            try:
                index = images.index(current)
            except ValueError:
                index = -1
            choice = images[(index + 1) % len(images)]
        fill_mode = cfg.get("fill_mode", 2)
        convert_mode = cfg.get("convert_mode", "smart")
        ok, msg = apply_wallpaper(
            choice, fill_mode, convert_mode, screen_size()
        )
        if ok and not remember_applied(choice, fill_mode, convert_mode):
            msg += " (settings could not be saved)"
        print(msg)
        sys.exit(0 if ok else 1)

    app = RaptorWallpaperApp()
    app.run(sys.argv)


if __name__ == "__main__":
    main()
PYEOF
chmod +x /usr/bin/raptor-wallpaper

# Keep the old binary name as a symlink in case anything references it
ln -sf /usr/bin/raptor-wallpaper /usr/bin/raptor-wallpaper-manager

# ── .desktop launcher ─────────────────────────────────────────────────────────
cat << 'EOF' > /usr/bin/raptor-wallpaper-launch
#!/usr/bin/env bash
set -u
# Keep GTK off the portal file chooser, like the other Raptor launchers —
# the portal dialog hangs under Plasma for these apps.
export ADW_DISABLE_PORTAL=1
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/raptor"
mkdir -p "$state_dir" || exit 1
chmod 700 "$state_dir" 2>/dev/null || true
umask 077
log="$state_dir/wallpaper-$(date +%Y%m%d-%H%M%S)-$$.log"
: > "$log" || exit 1
/usr/bin/python3 /usr/bin/raptor-wallpaper "$@" >>"$log" 2>&1
status=$?
if (( status != 0 )); then
    summary="$(tail -n 5 "$log" | tr '\n' ' ' | cut -c1-220)"
    command -v notify-send >/dev/null 2>&1 && notify-send --app-name="Raptor OS" --urgency=critical "Raptor Wallpaper could not start" "${summary:-Exit code $status. Full log: $log}"
    if command -v zenity >/dev/null 2>&1; then
        zenity --error --no-markup --width=620 --title="Raptor Wallpaper could not start" \
            --text="Raptor Wallpaper stopped with an error (exit code $status):\\n\\n${summary:-See the log for details.}\\n\\nFull log: $log" 2>/dev/null
    fi
fi
exit "$status"
EOF
chmod 0755 /usr/bin/raptor-wallpaper-launch

cat << 'EOF' > /usr/share/applications/raptor-wallpaper.desktop
[Desktop Entry]
Version=1.1
Type=Application
Name=Raptor Wallpaper
GenericName=Wallpaper Picker
Comment=Browse and apply wallpapers — Raptor OS originals or your own images, converted for your screen
Exec=/usr/bin/raptor-wallpaper-launch
TryExec=/usr/bin/raptor-wallpaper-launch
Icon=raptor-wallpaper
Terminal=false
StartupWMClass=io.github.cerberus9dev.raptorwallpaper
Categories=X-RaptorOS;System;Settings;
Keywords=wallpaper;desktop;background;image;personalize;
StartupNotify=true
X-KDE-SubstituteUID=false
EOF

# ── Application icon ───────────────────────────────────────────────────────────
# Same visual language as raptor-cortex.svg — purple radial badge, dashed ring,
# cardinal ticks — with a mountains-and-sun picture glyph in the centre so the
# apps read as a matched family in the menu.
cat << 'SVGEOF' > /usr/share/icons/hicolor/scalable/apps/raptor-wallpaper.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <defs>
    <radialGradient id="bg" cx="50%" cy="50%" r="50%">
      <stop offset="0%" stop-color="#58b8e8"/>
      <stop offset="100%" stop-color="#0b1118"/>
    </radialGradient>
  </defs>
  <circle cx="32" cy="32" r="30" fill="url(#bg)"/>
  <circle cx="32" cy="32" r="24" fill="none" stroke="#8bd4f1" stroke-width="1.5"
          stroke-dasharray="12 4" stroke-linecap="round"/>
  <line x1="32" y1="10" x2="32" y2="18" stroke="#d4e2ed" stroke-width="2" stroke-linecap="round"/>
  <line x1="32" y1="46" x2="32" y2="54" stroke="#d4e2ed" stroke-width="2" stroke-linecap="round"/>
  <line x1="10" y1="32" x2="18" y2="32" stroke="#d4e2ed" stroke-width="2" stroke-linecap="round"/>
  <line x1="46" y1="32" x2="54" y2="32" stroke="#d4e2ed" stroke-width="2" stroke-linecap="round"/>
  <line x1="16.7" y1="16.7" x2="22.4" y2="22.4" stroke="#d4e2ed" stroke-width="1.5" stroke-linecap="round"/>
  <line x1="41.6" y1="41.6" x2="47.3" y2="47.3" stroke="#d4e2ed" stroke-width="1.5" stroke-linecap="round"/>
  <line x1="47.3" y1="16.7" x2="41.6" y2="22.4" stroke="#d4e2ed" stroke-width="1.5" stroke-linecap="round"/>
  <line x1="22.4" y1="41.6" x2="16.7" y2="47.3" stroke="#d4e2ed" stroke-width="1.5" stroke-linecap="round"/>
  <rect x="21" y="22" width="22" height="20" rx="2" fill="white" opacity="0.95"/>
  <rect x="23.5" y="24.5" width="17" height="15" fill="url(#bg)"/>
  <circle cx="35.5" cy="28.5" r="2.2" fill="#d4e2ed"/>
  <path d="M 23.5 39.5 L 29 32 L 33 36 L 37 30 L 40.5 39.5 Z" fill="#d4e2ed"/>
</svg>
SVGEOF

gtk-update-icon-cache /usr/share/icons/hicolor 2>/dev/null || true

# ── Dolphin right-click "Set as Raptor Wallpaper" ──────────────────────────────
# Right-click any image file in Dolphin → Set as Raptor Wallpaper → applies
# immediately with the last-used fit mode, no window opens. Mirrors the
# behaviour Windows Explorer has had for years and KDE has never shipped
# out of the box.
cat << 'EOF' > /usr/share/kio/servicemenus/raptor-set-wallpaper.desktop
[Desktop Entry]
Type=Service
X-KDE-ServiceTypes=KonqPopupMenu/Plugin
MimeType=image/png;image/jpeg;image/webp;image/bmp;image/svg+xml;
Actions=setRaptorWallpaper;
X-KDE-Priority=TopLevel

[Desktop Action setRaptorWallpaper]
Name=Set as Raptor Wallpaper
Icon=raptor-wallpaper
Exec=/usr/bin/raptor-wallpaper-launch --apply %f
EOF

# ── Self-check ────────────────────────────────────────────────────────────────
# A malformed heredoc here can install a truncated binary or a missing .desktop
# entry, and the app then never appears in the launcher with an empty build log.
# Verify each artifact landed and is non-empty; fail the build if not.
RAPTOR_EXPECTED_PAYLOAD="
/usr/bin/raptor-wallpaper
/usr/bin/raptor-wallpaper-launch
/usr/share/applications/raptor-wallpaper.desktop
/usr/share/icons/hicolor/scalable/apps/raptor-wallpaper.svg
/usr/share/kio/servicemenus/raptor-set-wallpaper.desktop
/usr/share/wallpapers/RaptorOS/metadata.desktop
/usr/share/plasma/plasmoids/org.raptor.wallpaper/metadata.json
/usr/share/plasma/plasmoids/org.raptor.wallpaper/contents/ui/main.qml
"
raptor_missing=""
for raptor_f in $RAPTOR_EXPECTED_PAYLOAD; do
    [ -s "$raptor_f" ] || raptor_missing="$raptor_missing $raptor_f"
done
# The wallpaper bundle is only useful with the four photographs in it.
for raptor_wallpaper in \
    raptor-desert-road.jpg \
    raptor-coast-sunset.jpg \
    raptor-forest-light.jpg \
    raptor-city-skyline.jpg; do
    [ -s "/usr/share/wallpapers/RaptorOS/contents/images/$raptor_wallpaper" ] \
        || raptor_missing="$raptor_missing /usr/share/wallpapers/RaptorOS/contents/images/$raptor_wallpaper"
done
# The removed abstract SVG presets must not come back; the bundle is photos only.
if compgen -G "/usr/share/wallpapers/RaptorOS/contents/images/raptor-*.svg" >/dev/null; then
    raptor_missing="$raptor_missing old SVG wallpaper preset(s) in /usr/share/wallpapers/RaptorOS/contents/images"
fi
if [ -n "$raptor_missing" ]; then
    echo "RAPTOR_WALLPAPER_PAYLOAD_MISSING:$raptor_missing" >&2
    exit 1
fi
echo "RAPTOR_WALLPAPER_READY payload=$(echo $RAPTOR_EXPECTED_PAYLOAD | wc -w | tr -d ' ') files verified"
echo "Raptor Wallpaper installed successfully."
