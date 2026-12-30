#!/bin/bash
set -euo pipefail

# Raptor Wallpaper v2.2
# GTK4/Adwaita wallpaper picker with KDE Plasma and Xfce integration.
#
# The gallery shows images from the user's Pictures folder and bundled Raptor
# wallpapers. It supports Fill/Fit/Stretch/Center/Tile modes, a Dolphin
# right-click action for applying an image without opening the app, and a
# small desktop widget (org.raptor.wallpaper) whose own right-click menu
# offers Open / Next / Random. Plasma's desktop right-click wallpaper action
# (renamed Raptor Wallpaper) and Xfce's "Desktop Settings" action both open
# this app; the widget adds Next/Random without opening the window.
#
# Clicking the large preview, or the Desktop / Lock screen card under it.
# opens an in-app crop editor: drag to reposition, scroll or use the slider to
# zoom, switch to "Whole artwork" when the image should not be cropped, then
# Apply. The crop is saved per image, so the same framing comes back next time,
# and Reset returns to the centred default. The original file is never modified.
#
# "Whole artwork" scales every edge of the art up to the screen and carries the
# rest of the frame with a smooth extension of the artwork's own edge colours,
# so a square or portrait picture fills a 16:9 panel without black letterbox
# bars, without stretching faces, without losing the edges of the art and
# without a coarse blocky backdrop. Everything is rendered locally as a
# lossless, screen-sized PNG: there is no image generation, no watermark and
# no network request.
# Gallery folders and the settings file are monitored, so new images and
# wallpapers applied from Dolphin/the widget appear without reopening.

mkdir -p /usr/bin \
         /usr/share/applications \
         /usr/share/icons/hicolor/scalable/apps \
         /usr/share/wallpapers/RaptorOS/contents/images \
         /usr/share/plasma/plasmoids/org.raptor.wallpaper/contents/ui \
         /usr/share/kio/servicemenus

# ── Bundled Raptor photographic wallpapers ───────────────────────────────────
# Ten real 1920x1080 photographs ship as a real KPackage wallpaper bundle
# (metadata.desktop plus contents/images/), so they show up in Plasma's own
# wallpaper picker as well as in this app's desktop and lock-screen galleries.
# The source JPEGs live in files/wallpapers/ in the repository. BlueBuild
# exposes the files tree at /tmp/files during script modules, and local runs
# can use the repository path relative to this script. The photographs are
# from Unsplash under its free-to-use license:
#   https://images.unsplash.com/photo-1500530855697-b586d89ba3ee
#   https://images.unsplash.com/photo-1507525428034-b723cf961d3e
#   https://images.unsplash.com/photo-1441974231531-c6227db76b6e
#   https://images.unsplash.com/photo-1477959858617-67f85cf4f1df
#   https://images.unsplash.com/photo-1506905925346-21bda4d32df4
#   https://images.unsplash.com/photo-1501785888041-af3ef285b470
#   https://images.unsplash.com/photo-1472214103451-9374bd1c798e
#   https://images.unsplash.com/photo-1447752875215-b2761acb3c5d
#   https://images.unsplash.com/photo-1470071459604-3b5ec3a7fe05
#   https://images.unsplash.com/photo-1433086966358-54859d0ed716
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
    raptor-mountain-lake.jpg
    raptor-valley-sunrise.jpg
    raptor-meadow-trees.jpg
    raptor-forest-road.jpg
    raptor-misty-woods.jpg
    raptor-waterfall.jpg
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
# The desktop's own "Desktop and Wallpaper" action is patched at build time
# to open the picker. This small widget adds Next / Random without opening
# the window; its own right-click menu offers Open / Next / Random.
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
        "Description": "Raptor Wallpaper actions for the desktop, open the picker, or switch to the next or a random wallpaper.",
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
// Raptor Wallpaper, desktop widget.
// Right-click the widget for Open / Next wallpaper / Random wallpaper.
// The desktop's own Desktop and Wallpaper action opens the picker too;
// this widget is for Next/Random without opening the window.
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
"""Raptor Wallpaper, gallery-style wallpaper picker with KDE Plasma integration."""

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
gi.require_version("GdkPixbuf", "2.0")
import hashlib
import json
import math
import os
import random
import re
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path
from urllib.parse import unquote

from gi.repository import Adw, Gdk, GdkPixbuf, Gio, GLib, Gtk, Pango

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

# How a source image is made to fit the screen. "smart" is the default: the
# whole artwork is scaled up to the screen and what is left is filled with a
# smooth extension of the artwork's own edge colours, so every edge stays
# visible, the screen is full, the backdrop is not blocky, and nothing is
# generated. "crop" uses the saved (or centred) crop at full sharpness, and
# the editor lets the user decide exactly what stays visible. "fill" is a
# plain centred crop. "original" leaves the file alone.
CONVERT_MODES = [
    ("Crop & position, fill the screen", "crop"),
    ("Whole artwork, edge-extended to fit", "smart"),
    ("Fill screen, centre crop", "fill"),
    ("Original, no conversion", "original"),
]
CONVERT_MODE_VERSION = 10
# The mode a fresh install and a new image start on: the whole artwork, no crop.
DEFAULT_CONVERT_MODE = "smart"
# Default fit mode for prepared frames: PreserveAspectFit shows the whole
# prepared image without an extra Plasma crop.
DEFAULT_FILL_MODE = 1
# Where Apply sends the wallpaper: the desktop, the lock screen, or both.
TARGET_MODES = [
    ("Desktop", "desktop"),
    ("Lock screen", "lock"),
    ("Desktop and lock screen", "both"),
]
DEFAULT_TARGET = "both"
LOCK_WALLPAPER_SECTION = "[Greeter][Wallpaper][org.kde.image][General]"
# Zoom is relative to the minimum crop that already covers the screen, so 1.0
# is the widest possible crop and larger values tighten it.
CROP_MIN_ZOOM = 1.0
CROP_MAX_ZOOM = 5.0
DEFAULT_CROP = {"zoom": 1.0, "cx": 0.5, "cy": 0.5}

# KDE org.kde.image wallpaper plugin FillMode values. These are Qt's
# QQuickImage::FillMode numbers (Stretch=0, PreserveAspectFit=1,
# PreserveAspectCrop=2, Tile=3, TileVertically=4, TileHorizontally=5, Pad=6):
# Plasma stores the same numbers in its FillMode config key.
FILL_MODES = [
    ("Fill",    2),   # PreserveAspectCrop, fills the screen, may crop
    ("Fit",     1),   # PreserveAspectFit, fits within screen, may letterbox
    ("Stretch", 0),   # Stretch, stretches to exactly fill, may distort
    ("Center",  6),   # Pad, no scaling, centred
    ("Tile",    3),   # Tile, repeats at original size
]
FILL_MODE_VERSION = 2

# v2.0 stored the wrong numbers (Fill=0, Fit=2, Stretch=1, Center=3, Tile=4),
# so a saved value means something different from what its name said. Map the
# old numbers to the correct ones once, keyed off fill_mode_version.
_LEGACY_FILL_MODES = {0: 2, 1: 0, 2: 1, 3: 6, 4: 3}


def effective_fill_mode(convert_mode: str, fill_mode: int) -> int:
    """The Plasma/Xfce fill mode that matches a conversion mode.

    "original" returns the source untouched at its natural size, so the user's
    chosen Fit/Fill/Stretch/Center/Tile value is passed straight through.
    Every converted frame is prepared at the screen size, so it is shown with
    Fit (1): Fill (2) would crop the prepared frame again on a panel whose
    real size differs slightly, which is how square artwork lost its edges.
    A Tile frame is rendered tiled into the PNG so Plasma must show it
    unscaled (Pad).
    """
    try:
        fill = int(fill_mode)
    except (TypeError, ValueError):
        fill = DEFAULT_FILL_MODE
    if fill not in {value for _, value in FILL_MODES}:
        fill = DEFAULT_FILL_MODE
    if convert_mode == "original":
        return fill
    if fill == 3:
        # The prepared PNG already contains the tiled pattern.
        return 6
    return 1


def _sanitize_crop(value):
    """Validate one saved crop. Returns None for anything unusable."""
    if not isinstance(value, dict):
        return None
    try:
        zoom = float(value.get("zoom", CROP_MIN_ZOOM))
        cx = float(value.get("cx", 0.5))
        cy = float(value.get("cy", 0.5))
    except (TypeError, ValueError):
        return None
    if not all(math.isfinite(number) for number in (zoom, cx, cy)):
        return None
    return {
        "zoom": min(max(zoom, CROP_MIN_ZOOM), CROP_MAX_ZOOM),
        "cx": min(max(cx, 0.0), 1.0),
        "cy": min(max(cy, 0.0), 1.0),
    }


def _sanitize_crops(value):
    """Validate the whole per-image crop map without dropping good entries."""
    if not isinstance(value, dict):
        return {}
    crops = {}
    for key, crop in value.items():
        if not isinstance(key, str) or not key:
            continue
        clean = _sanitize_crop(crop)
        if clean is not None:
            crops[key] = clean
    return crops


def _clamp_crop(crop, source_width, source_height, screen_size):
    """Keep the visible window inside the image after a drag or zoom."""
    clean = _sanitize_crop(crop) or dict(DEFAULT_CROP)
    source_width = max(1, source_width)
    source_height = max(1, source_height)
    base = max(screen_size[0] / source_width, screen_size[1] / source_height)
    visible_width = min(source_width, screen_size[0] / (base * clean["zoom"]))
    visible_height = min(source_height, screen_size[1] / (base * clean["zoom"]))
    half_width = visible_width / (2 * source_width)
    half_height = visible_height / (2 * source_height)
    if half_width < 0.5:
        clean["cx"] = min(max(clean["cx"], half_width), 1 - half_width)
    else:
        clean["cx"] = 0.5
    if half_height < 0.5:
        clean["cy"] = min(max(clean["cy"], half_height), 1 - half_height)
    else:
        clean["cy"] = 0.5
    return clean


def load_config() -> dict:
    defaults = {
        "image": None,
        "fill_mode": DEFAULT_FILL_MODE,
        "fill_mode_version": FILL_MODE_VERSION,
        "convert_mode": DEFAULT_CONVERT_MODE,
        "convert_mode_version": CONVERT_MODE_VERSION,
        "apply_target": DEFAULT_TARGET,
        "lock_image": None,
        "lock_fill_mode": DEFAULT_FILL_MODE,
        "lock_convert_mode": DEFAULT_CONVERT_MODE,
        "crops": {},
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
        mode = stored.get("fill_mode", DEFAULT_FILL_MODE)
        convert_mode = stored.get("convert_mode", DEFAULT_CONVERT_MODE)
        if image is not None and not isinstance(image, str):
            raise ValueError("saved wallpaper path is invalid")
        if convert_mode not in {value for _, value in CONVERT_MODES}:
            convert_mode = DEFAULT_CONVERT_MODE
        crops = _sanitize_crops(stored.get("crops"))
        if stored.get("fill_mode_version") != FILL_MODE_VERSION:
            # Settings written by v2.0 or earlier used the wrong FillMode
            # numbers, translate them once instead of applying the wrong fit.
            if "fill_mode" in stored and isinstance(mode, int) and mode in _LEGACY_FILL_MODES:
                mode = _LEGACY_FILL_MODES[mode]
            migrated = True
        if not isinstance(mode, int) or mode not in {value for _, value in FILL_MODES}:
            raise ValueError("saved wallpaper fit mode is invalid")
        lock_image = stored.get("lock_image")
        if lock_image is not None and not isinstance(lock_image, str):
            lock_image = None
        try:
            lock_fill = int(stored.get("lock_fill_mode", mode))
        except (TypeError, ValueError):
            lock_fill = mode
        if not isinstance(lock_fill, int) or lock_fill not in {value for _, value in FILL_MODES}:
            lock_fill = mode
        lock_convert = stored.get("lock_convert_mode", convert_mode)
        if lock_convert not in {value for _, value in CONVERT_MODES}:
            lock_convert = convert_mode
        stored_version = stored.get("convert_mode_version", 0)
        if not isinstance(stored_version, int):
            stored_version = 0
        apply_target = stored.get("apply_target", DEFAULT_TARGET)
        if apply_target not in {value for _, value in TARGET_MODES}:
            apply_target = DEFAULT_TARGET
        defaults.update({
            "image": image,
            "fill_mode": mode,
            "convert_mode": convert_mode,
            "convert_mode_version": stored_version,
            "apply_target": apply_target,
            "lock_image": lock_image,
            "lock_fill_mode": lock_fill,
            "lock_convert_mode": lock_convert,
            "crops": crops,
        })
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
        fill_mode = int(cfg.get("fill_mode", DEFAULT_FILL_MODE))
    except (TypeError, ValueError):
        fill_mode = DEFAULT_FILL_MODE
    if fill_mode not in {value for _, value in FILL_MODES}:
        fill_mode = DEFAULT_FILL_MODE
    convert_mode = cfg.get("convert_mode", DEFAULT_CONVERT_MODE)
    if convert_mode not in {value for _, value in CONVERT_MODES}:
        convert_mode = DEFAULT_CONVERT_MODE
    # An old value says which renderer made the applied PNG. Keep it until
    # _migrate_saved_conversion has actually rebuilt that PNG; otherwise the
    # FillMode migration below would mark the new renderer done without it.
    convert_version = cfg.get("convert_mode_version", CONVERT_MODE_VERSION)
    if not isinstance(convert_version, int):
        convert_version = CONVERT_MODE_VERSION
    lock_image = cfg.get("lock_image")
    if lock_image is not None and not isinstance(lock_image, str):
        lock_image = None
    try:
        lock_fill = int(cfg.get("lock_fill_mode", fill_mode))
    except (TypeError, ValueError):
        lock_fill = fill_mode
    if lock_fill not in {value for _, value in FILL_MODES}:
        lock_fill = fill_mode
    lock_convert = cfg.get("lock_convert_mode", convert_mode)
    if lock_convert not in {value for _, value in CONVERT_MODES}:
        lock_convert = convert_mode
    image = cfg.get("image")
    if image is not None and not isinstance(image, str):
        image = None
    apply_target = cfg.get("apply_target", DEFAULT_TARGET)
    if apply_target not in {value for _, value in TARGET_MODES}:
        apply_target = DEFAULT_TARGET
    normalized = {
        "image": image,
        "fill_mode": fill_mode,
        "fill_mode_version": FILL_MODE_VERSION,
        "convert_mode": convert_mode,
        "convert_mode_version": convert_version,
        "apply_target": apply_target,
        "lock_image": lock_image,
        "lock_fill_mode": lock_fill,
        "lock_convert_mode": lock_convert,
        "crops": _sanitize_crops(cfg.get("crops")),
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


def _crop_key(image_path, target="desktop"):
    """The crops-map key for one source image on one target."""
    suffix = "lock" if target == "lock" else "desktop"
    return f"{os.path.abspath(os.fspath(image_path))}|{suffix}"


def _own_legacy_crop(crops, image_path):
    """Give a crop saved before per-target framing to both targets.

    Older versions kept one crop per source, so the desktop and the lock
    screen could only share it. Writing either target copies that framing to
    both first; otherwise clearing one would fall back to the legacy entry
    and the old crop would come straight back.
    """
    try:
        legacy = os.path.abspath(os.fspath(image_path))
    except (TypeError, ValueError):
        return
    if legacy not in crops:
        return
    for target in ("desktop", "lock"):
        key = _crop_key(image_path, target)
        if key not in crops:
            crops[key] = dict(crops[legacy])
    crops.pop(legacy, None)


def load_crop(image_path, target="desktop", cfg=None):
    """The saved crop for one source image and target, or None."""
    cfg = cfg or load_config()
    try:
        key = _crop_key(image_path, target)
        legacy = os.path.abspath(os.fspath(image_path))
    except (TypeError, ValueError):
        return None
    crops = cfg.get("crops") or {}
    return _sanitize_crop(crops.get(key)) or _sanitize_crop(crops.get(legacy))


def save_crop(image_path, crop, target="desktop"):
    """Store one target's framing without touching the image or settings."""
    clean = _sanitize_crop(crop)
    if clean is None:
        return False
    try:
        _crop_key(image_path, target)
    except (TypeError, ValueError):
        return False
    current = load_config()
    crops = _sanitize_crops(current.get("crops"))
    _own_legacy_crop(crops, image_path)
    crops[_crop_key(image_path, target)] = clean
    current["crops"] = crops
    return save_config(current)


def clear_crop(image_path, target="desktop"):
    """Forget one target's crop so the centred default applies again."""
    try:
        _crop_key(image_path, target)
    except (TypeError, ValueError):
        return False
    current = load_config()
    crops = _sanitize_crops(current.get("crops"))
    _own_legacy_crop(crops, image_path)
    key = _crop_key(image_path, target)
    if key not in crops:
        return True
    crops.pop(key, None)
    current["crops"] = crops
    return save_config(current)


def remember_applied(image_path, fill_mode, convert_mode, target="desktop"):
    current = load_config()
    # Keep the per-image crops that load_config just read; only the renderer
    # version and the applied image are updated here.
    current["convert_mode_version"] = CONVERT_MODE_VERSION
    if target == "lock":
        current.update({
            "lock_image": os.fspath(image_path),
            "lock_fill_mode": fill_mode,
            "lock_convert_mode": convert_mode,
        })
        if is_xfce_session():
            # Xfce has no separate lock-screen image: applying the lock screen
            # changes the desktop too, so its saved source must move with it.
            current.update({
                "image": os.fspath(image_path),
                "fill_mode": fill_mode,
                "convert_mode": convert_mode,
            })
    else:
        current.update({
            "image": os.fspath(image_path),
            "fill_mode": fill_mode,
            "convert_mode": convert_mode,
        })
    return save_config(current)


def _largest_size(candidates):
    usable = [
        (int(width), int(height)) for width, height in candidates
        if int(width) >= 640 and int(height) >= 480
    ]
    if not usable:
        return None
    return max(usable, key=lambda item: item[0] * item[1])


def _kscreen_doctor_size():
    """Live physical pixel geometry from kscreen-doctor (Plasma 6).

    This is the authoritative source: it reports each enabled output's real
    mode size (for example 2560x1600) even with 125%, 150% or 175% fractional
    scaling, where GDK only offers a rounded logical geometry.
    """
    binary = shutil.which("kscreen-doctor")
    if not binary:
        return None
    try:
        result = subprocess.run(
            [binary, "-o"], check=False, capture_output=True, text=True, timeout=4,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode != 0:
        return None
    candidates = []
    for block in re.split(r"(?m)^(?=Output:\s)", result.stdout or ""):
        if not block.startswith("Output:"):
            continue
        if re.search(r"(?m)^\s*disabled\b", block):
            continue
        match = re.search(r"Geometry:\s*-?\d+,-?\d+\s+(\d+)x(\d+)", block)
        if match:
            candidates.append((match.group(1), match.group(2)))
    return _largest_size(candidates)


def _kwin_output_config_size():
    """Physical pixel size from KWin's saved output configuration."""
    path = _kde_config_home() / "kwinoutputconfig.json"
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError, TypeError):
        return None
    outputs = data.get("outputs") if isinstance(data, dict) else data
    if not isinstance(outputs, list):
        return None
    candidates = []
    for output in outputs:
        if not isinstance(output, dict):
            continue
        if output.get("enabled") is False or output.get("disabled") is True:
            continue
        mode = output.get("mode")
        width = height = None
        if isinstance(mode, dict):
            width = mode.get("width")
            height = mode.get("height")
        if width is None or height is None:
            # Older KWin writes sizes directly on the output entry.
            width = output.get("width") or output.get("pixelWidth")
            height = output.get("height") or output.get("pixelHeight")
        try:
            width = int(width)
            height = int(height)
        except (TypeError, ValueError):
            continue
        rotation = output.get("rotation")
        try:
            if int(rotation) in (90, 270):
                width, height = height, width
        except (TypeError, ValueError):
            pass
        candidates.append((width, height))
    return _largest_size(candidates)


def _xrandr_size():
    """Current physical mode of connected outputs from xrandr (X11)."""
    binary = shutil.which("xrandr")
    if not binary:
        return None
    try:
        result = subprocess.run(
            [binary, "--current"], check=False, capture_output=True, text=True, timeout=4,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode != 0:
        return None
    candidates = []
    for line in (result.stdout or "").splitlines():
        if " connected" not in line:
            continue
        match = re.search(r"\b(\d+)x(\d+)\+-?\d+\+-?\d+", line)
        if match:
            candidates.append((match.group(1), match.group(2)))
    return _largest_size(candidates)


def _gdk_screen_size():
    """Largest monitor size as GDK reports it, scaled to physical pixels."""
    try:
        display = Gdk.Display.get_default()
        if display is None:
            return None
        monitors = display.get_monitors()
        if monitors is None:
            return None
        candidates = []
        for index in range(monitors.get_n_items()):
            monitor = monitors.get_item(index)
            geometry = monitor.get_geometry()
            scale = 1.0
            get_scale = getattr(monitor, "get_scale", None)
            if callable(get_scale):
                try:
                    value = float(get_scale())
                    if value > 0:
                        scale = value
                except (TypeError, ValueError, GLib.Error):
                    pass
            if scale <= 1.0:
                try:
                    value = float(monitor.get_scale_factor())
                    if value > 0:
                        scale = value
                except (TypeError, ValueError, GLib.Error):
                    pass
            width = round(geometry.width * scale)
            height = round(geometry.height * scale)
            candidates.append((width, height))
        return _largest_size(candidates)
    except (AttributeError, GLib.Error, RuntimeError, TypeError) as exc:
        print(f"[raptor-wallpaper] could not read the GDK monitor size: {exc}", file=sys.stderr)
        return None


def screen_size():
    """Return the desktop's physical pixel size.

    One prepared frame is used on every desktop, so the largest active panel
    wins. Logical GDK geometry multiplied by a rounded integer scale loses
    detail on 125%/150%/175% panels and produces pixelated upscaling; ask
    Plasma's own output tools and xrandr for the real mode size first, then
    use GDK as a last resort.
    """
    for probe in (
        _kscreen_doctor_size,
        _kwin_output_config_size,
        _xrandr_size,
        _gdk_screen_size,
    ):
        try:
            size = probe()
        except (OSError, ValueError, TypeError, AttributeError, RuntimeError, GLib.Error, subprocess.SubprocessError) as exc:
            print(f"[raptor-wallpaper] {probe.__name__} failed: {exc}", file=sys.stderr)
            size = None
        if size:
            return size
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
    """Scale proportionally and crop the centre, never stretch pixels."""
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


def _scale_pixbuf_high_quality(pixbuf, target_width, target_height):
    """Scale with high-quality sampling, halving down and doubling up.

    A single 8x jump is sampled from an already-small image and looks soft on
    a 1080p or 4K panel; a single large downscale can alias fine detail. Do
    both in bounded steps before the final HYPER pass. This never invents
    detail that is not in the file.
    """
    target_width = max(1, int(target_width))
    target_height = max(1, int(target_height))
    width = max(1, pixbuf.get_width())
    height = max(1, pixbuf.get_height())
    if width == target_width and height == target_height:
        return pixbuf
    current = pixbuf
    steps = 0
    # Downscale in halves first: sampling a 6000px photo straight to 1080p
    # aliases high-frequency detail, while halving keeps the average of each
    # source block. The final HYPER pass lands on the exact target size.
    while (width > target_width * 2 and height > target_height * 2
           and steps < 6):
        width = max(target_width, width // 2)
        height = max(target_height, height // 2)
        scaled = current.scale_simple(
            width, height, GdkPixbuf.InterpType.HYPER
        )
        if scaled is None:
            break
        current = scaled
        steps += 1
    width = max(1, current.get_width())
    height = max(1, current.get_height())
    steps = 0
    # Enlarge in doubles: a single 8x jump from a small image is soft.
    while (width * 2 < target_width and height * 2 < target_height
           and steps < 4):
        width *= 2
        height *= 2
        scaled = current.scale_simple(
            width, height, GdkPixbuf.InterpType.HYPER
        )
        if scaled is None:
            break
        current = scaled
        steps += 1
    result = current.scale_simple(
        target_width, target_height, GdkPixbuf.InterpType.HYPER
    )
    return result or current


def _crop_source_rect(source_width, source_height, width, height, crop):
    """The source rectangle that fills a width x height frame at this crop.

    Returns (x, y, rect_width, rect_height, clamped_crop). The rectangle is
    worked out in the source image and scaled once, so a 4x zoom on a huge
    photo never builds a giant intermediate bitmap. Working from the source
    rectangle is also what keeps the crop sharp: the visible pixels are the
    original pixels, not a crop of a downscaled screen-sized render.
    """
    source_width = max(1, source_width)
    source_height = max(1, source_height)
    clean = _sanitize_crop(crop) or dict(DEFAULT_CROP)
    base = max(width / source_width, height / source_height)
    visible_width = min(source_width, width / (base * clean["zoom"]))
    visible_height = min(source_height, height / (base * clean["zoom"]))
    half_width = visible_width / (2 * source_width)
    half_height = visible_height / (2 * source_height)
    cx = clean["cx"]
    cy = clean["cy"]
    if half_width < 0.5:
        cx = min(max(cx, half_width), 1 - half_width)
    else:
        cx = 0.5
    if half_height < 0.5:
        cy = min(max(cy, half_height), 1 - half_height)
    else:
        cy = 0.5
    rect_width = max(1, min(round(visible_width), source_width))
    rect_height = max(1, min(round(visible_height), source_height))
    x = min(max(round(cx * source_width - rect_width / 2), 0),
            max(0, source_width - rect_width))
    y = min(max(round(cy * source_height - rect_height / 2), 0),
            max(0, source_height - rect_height))
    return x, y, rect_width, rect_height, {
        "zoom": clean["zoom"], "cx": cx, "cy": cy
    }


def _crop_frame(pixbuf, width, height, crop):
    """Render the saved crop as a sharp, exactly screen-sized frame."""
    x, y, rect_width, rect_height, _clamped = _crop_source_rect(
        pixbuf.get_width(), pixbuf.get_height(), width, height, crop
    )
    view = pixbuf.new_subpixbuf(x, y, rect_width, rect_height)
    return _scale_pixbuf_high_quality(view, width, height)


def _edge_column_pixbuf(pixbuf, side):
    """One-pixel-wide column of averaged edge colours for the left or right.

    Scaling a 1px column across the side gap makes a smooth vertical blend
    that continues the artwork's own edge. Averaging a narrow strip removes
    single-pixel noise, and the result has no huge low-resolution blocks.
    """
    width = pixbuf.get_width()
    height = pixbuf.get_height()
    if width < 1 or height < 1:
        return None
    sample = min(max(1, width // 64), 16, width)
    start = 0 if side == "left" else width - sample
    channels = pixbuf.get_n_channels()
    stride = pixbuf.get_rowstride()
    pixels = pixbuf.get_pixels()
    out = bytearray(height * 3)
    for y in range(height):
        base = y * stride
        red = green = blue = 0
        for x in range(start, start + sample):
            index = base + x * channels
            if channels >= 3:
                red += pixels[index]
                green += pixels[index + 1]
                blue += pixels[index + 2]
            else:
                value = pixels[index]
                red += value
                green += value
                blue += value
        target = y * 3
        out[target] = red // sample
        out[target + 1] = green // sample
        out[target + 2] = blue // sample
    return GdkPixbuf.Pixbuf.new_from_bytes(
        GLib.Bytes.new(bytes(out)), GdkPixbuf.Colorspace.RGB, False, 8,
        1, height, 3,
    )


def _edge_row_pixbuf(pixbuf, side):
    """One-pixel-tall row of averaged edge colours for the top or bottom."""
    width = pixbuf.get_width()
    height = pixbuf.get_height()
    if width < 1 or height < 1:
        return None
    sample = min(max(1, height // 64), 16, height)
    start = 0 if side == "top" else height - sample
    channels = pixbuf.get_n_channels()
    stride = pixbuf.get_rowstride()
    pixels = pixbuf.get_pixels()
    out = bytearray(width * 3)
    for x in range(width):
        red = green = blue = 0
        for y in range(start, start + sample):
            index = y * stride + x * channels
            if channels >= 3:
                red += pixels[index]
                green += pixels[index + 1]
                blue += pixels[index + 2]
            else:
                value = pixels[index]
                red += value
                green += value
                blue += value
        target = x * 3
        out[target] = red // sample
        out[target + 1] = green // sample
        out[target + 2] = blue // sample
    return GdkPixbuf.Pixbuf.new_from_bytes(
        GLib.Bytes.new(bytes(out)), GdkPixbuf.Colorspace.RGB, False, 8,
        width, 1, width * 3,
    )


def _edge_extension_canvas(pixbuf, width, height, x, y, fg_width, fg_height):
    """Screen-sized canvas whose empty edges extend the artwork's own edges.

    The artwork keeps its full pixels. Only the side or top/bottom gap is
    filled, by stretching a smooth averaged edge gradient into the gap. This
    avoids both a coarse pixelated blur and cropping the artwork, and it works
    for the flat or gradient borders of illustrations as well as photos.
    """
    canvas = GdkPixbuf.Pixbuf.new(
        GdkPixbuf.Colorspace.RGB, False, 8, width, height
    )
    canvas.fill(0x000000ff)
    left_gap = max(0, x)
    right_gap = max(0, width - x - fg_width)
    top_gap = max(0, y)
    bottom_gap = max(0, height - y - fg_height)
    if left_gap > 0:
        column = _edge_column_pixbuf(pixbuf, "left")
        if column is not None:
            scaled = column.scale_simple(
                left_gap, height, GdkPixbuf.InterpType.BILINEAR
            )
            if scaled is not None:
                scaled.copy_area(0, 0, left_gap, height, canvas, 0, 0)
    if right_gap > 0:
        column = _edge_column_pixbuf(pixbuf, "right")
        if column is not None:
            scaled = column.scale_simple(
                right_gap, height, GdkPixbuf.InterpType.BILINEAR
            )
            if scaled is not None:
                scaled.copy_area(
                    0, 0, right_gap, height, canvas, x + fg_width, 0
                )
    if top_gap > 0 and fg_width > 0:
        row = _edge_row_pixbuf(pixbuf, "top")
        if row is not None:
            scaled = row.scale_simple(
                fg_width, top_gap, GdkPixbuf.InterpType.BILINEAR
            )
            if scaled is not None:
                scaled.copy_area(0, 0, fg_width, top_gap, canvas, x, 0)
    if bottom_gap > 0 and fg_width > 0:
        row = _edge_row_pixbuf(pixbuf, "bottom")
        if row is not None:
            scaled = row.scale_simple(
                fg_width, bottom_gap, GdkPixbuf.InterpType.BILINEAR
            )
            if scaled is not None:
                scaled.copy_area(
                    0, 0, fg_width, bottom_gap, canvas, x, y + fg_height
                )
    return canvas


def _smart_layout(source_width, source_height, width, height):
    """Where the whole artwork goes inside a screen-sized frame.

    The largest fit is used, and it may enlarge: a 1600x900 painting on a
    1920x1080 screen fills it exactly. A different aspect ratio fills one
    edge, and the rest is carried by a smooth extension of the artwork's edges. A
    pixel or two short is rounding, not shape, so it is filled: otherwise a
    one-pixel seam of backdrop shows along an edge the art already reaches.
    """
    scale = min(width / max(1, source_width), height / max(1, source_height))
    foreground_width = max(1, min(width, round(source_width * scale)))
    foreground_height = max(1, min(height, round(source_height * scale)))
    if width - foreground_width <= 2:
        foreground_width = width
    if height - foreground_height <= 2:
        foreground_height = height
    return (
        foreground_width,
        foreground_height,
        (width - foreground_width) // 2,
        (height - foreground_height) // 2,
    )


def _smart_frame(pixbuf, width, height):
    """Keep every pixel of the artwork, scaled to the screen, and fill the
    rest of the desktop with a smooth extension of the artwork's own edges.
    A 16:9 painting fills the screen exactly; a square or portrait one keeps
    its whole shape and the frame is completed without cropping the art,
    stretching faces, inventing pixels or drawing a blocky backdrop."""
    source_width = max(1, pixbuf.get_width())
    source_height = max(1, pixbuf.get_height())

    # Scale the whole artwork to the largest size that still fits. This is
    # deliberately allowed to enlarge: a 1600x900 painting on a 1920x1080
    # screen becomes 1920x1080 and fills it exactly, instead of staying at
    # 1600x900 in a dark frame. For a different aspect ratio one edge fills
    # the screen and the edge-extension background carries the rest.
    foreground_width, foreground_height, x, y = _smart_layout(
        source_width, source_height, width, height
    )
    if foreground_width != source_width or foreground_height != source_height:
        foreground = _scale_pixbuf_high_quality(
            pixbuf, foreground_width, foreground_height
        )
    else:
        foreground = pixbuf

    # The foreground always lands inside the frame; clamp the copy region so a
    # rounding error in the layout can never write past the screen-sized
    # backdrop (GdkPixbuf would leave the extra pixels untouched).
    x = min(max(0, x), max(0, width - 1))
    y = min(max(0, y), max(0, height - 1))
    foreground_width = min(foreground_width, width - x)
    foreground_height = min(foreground_height, height - y)
    background = _edge_extension_canvas(
        pixbuf, width, height, x, y, foreground_width, foreground_height
    )
    if foreground_width > 0 and foreground_height > 0:
        region = background.new_subpixbuf(
            x, y, foreground_width, foreground_height
        )
        foreground.composite(
            region, 0, 0, foreground_width, foreground_height,
            0, 0, 1, 1, GdkPixbuf.InterpType.HYPER, 255,
        )
    return background


def _stretch_frame(pixbuf, width, height):
    """Stretch the whole artwork to exactly fill the screen."""
    return _scale_pixbuf_high_quality(pixbuf, width, height)


def _center_frame(pixbuf, width, height):
    """Show the artwork at its native pixels, centred on a smooth extension
    of the artwork's own edges.

    Art larger than the screen is scaled down to fit; smaller art is never
    enlarged, so 1:1 pixel art stays razor sharp.
    """
    source_width = max(1, pixbuf.get_width())
    source_height = max(1, pixbuf.get_height())
    scale = min(1.0, width / source_width, height / source_height)
    target_width = max(1, min(width, round(source_width * scale)))
    target_height = max(1, min(height, round(source_height * scale)))
    if target_width != source_width or target_height != source_height:
        foreground = _scale_pixbuf_high_quality(pixbuf, target_width, target_height)
    else:
        foreground = pixbuf
    x = (width - target_width) // 2
    y = (height - target_height) // 2
    background = _edge_extension_canvas(
        pixbuf, width, height, x, y, target_width, target_height
    )
    region = background.new_subpixbuf(x, y, target_width, target_height)
    foreground.composite(
        region, 0, 0, target_width, target_height,
        0, 0, 1, 1, GdkPixbuf.InterpType.HYPER, 255,
    )
    return background


def _tile_frame(pixbuf, width, height):
    """Repeat the artwork at pixel-sharp native size across the screen."""
    source_width = max(1, pixbuf.get_width())
    source_height = max(1, pixbuf.get_height())
    tile_source = pixbuf
    # Very small images would need thousands of composites; enlarge them in
    # quality steps so the tile repeats only a sensible number of times.
    if source_width < 64 or source_height < 64:
        factor = max(2, math.ceil(128 / max(1, min(source_width, source_height))))
        factor = min(factor, 16)
        tile_source = _scale_pixbuf_high_quality(
            pixbuf, source_width * factor, source_height * factor
        )
        source_width = max(1, tile_source.get_width())
        source_height = max(1, tile_source.get_height())
    canvas = GdkPixbuf.Pixbuf.new(
        GdkPixbuf.Colorspace.RGB, True, 8, width, height
    )
    canvas.fill(0x0b1016ff)
    y = 0
    while y < height:
        x = 0
        tile_height = min(source_height, height - y)
        while x < width:
            tile_width = min(source_width, width - x)
            piece = tile_source.new_subpixbuf(0, 0, tile_width, tile_height)
            region = canvas.new_subpixbuf(x, y, tile_width, tile_height)
            piece.composite(
                region, 0, 0, tile_width, tile_height,
                0, 0, 1, 1, GdkPixbuf.InterpType.NEAREST, 255,
            )
            x += source_width
        y += source_height
    return canvas


def _fit_frame(pixbuf, width, height, fill_mode):
    """Render the whole artwork using a chosen Plasma fit mode."""
    try:
        fill = int(fill_mode)
    except (TypeError, ValueError):
        fill = DEFAULT_FILL_MODE
    if fill not in {value for _, value in FILL_MODES}:
        fill = DEFAULT_FILL_MODE
    if fill == 0:
        return _stretch_frame(pixbuf, width, height)
    if fill == 6:
        return _center_frame(pixbuf, width, height)
    if fill == 3:
        return _tile_frame(pixbuf, width, height)
    if fill == 2:
        return _cover_pixbuf(pixbuf, width, height)
    return _smart_frame(pixbuf, width, height)


def _render_frame(pixbuf, width, height, mode, crop, fill_mode):
    if mode == "crop":
        return _crop_frame(pixbuf, width, height, crop)
    if mode == "smart":
        # Whole artwork always renders the whole artwork, over a smooth edge
        # extension of itself. It must never fall through to Fill (centre crop) just because
        # the saved Fill row still says Fill.
        return _smart_frame(pixbuf, width, height)
    if mode == "fill":
        try:
            fill = int(fill_mode)
        except (TypeError, ValueError):
            fill = 1
        if fill == 3:
            return _tile_frame(pixbuf, width, height)
        if fill == 0:
            return _stretch_frame(pixbuf, width, height)
        return _cover_pixbuf(pixbuf, width, height)
    return _fit_frame(pixbuf, width, height, fill_mode)


def _kde_config_home():
    return Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")


def _file_uri_path(value):
    """Turn a KDE/xfconf value into a path, handling file:// and %20."""
    value = value.strip()
    if value.startswith("file://"):
        value = unquote(value[7:])
    elif value.startswith("file:"):
        value = unquote(value[5:])
    return value


def _plasma_live_images():
    """Every Image= path Plasma currently stores for a desktop wallpaper.

    Only desktop containments count: a panel or applet's own Image= property
    is not a desktop, and an old activity's leftover containment cannot be
    told apart from a live one, so it is included but must still agree. The
    legacy appletsrc is read only when the current file has no wallpaper
    image at all, so a stale copy of the old filename cannot keep an old crop
    alive after the live desktop has moved on.
    """
    for name in (
        "plasma-org.kde.plasma.desktop-appletsrc",
        "plasma-org.kde.plasma-appletsrc",
    ):
        try:
            text = (_kde_config_home() / name).read_text(
                encoding="utf-8", errors="replace"
            )
        except OSError:
            continue
        sections = {}
        current = None
        for line in text.splitlines():
            stripped = line.strip()
            if stripped.startswith("[") and stripped.endswith("]"):
                current = stripped
                sections.setdefault(current, [])
                continue
            if current is not None:
                sections[current].append(stripped)
        desktop_ids = set()
        for section, lines in sections.items():
            match = re.fullmatch(r"\[Containments\]\[(\d+)\]", section, re.IGNORECASE)
            if match and "plugin=org.kde.desktopcontainment" in lines:
                desktop_ids.add(match.group(1))
        images = []
        for section, lines in sections.items():
            match = re.fullmatch(
                r"\[Containments\]\[(\d+)\]\[Wallpaper\]\[org\.kde\.image\]\[General\]",
                section, re.IGNORECASE,
            )
            if not match:
                continue
            if desktop_ids and match.group(1) not in desktop_ids:
                continue
            for line in lines:
                if not line.startswith("Image="):
                    continue
                value = _file_uri_path(line[len("Image="):])
                if value:
                    images.append(Path(value))
        if images:
            return images
    return []


def _xfce_live_images():
    xfconf = shutil.which("xfconf-query")
    if not xfconf:
        return []
    images = []
    for image_property in _xfce_last_image_properties(xfconf):
        try:
            result = subprocess.run(
                [xfconf, "-c", "xfce4-desktop", "-p", image_property],
                check=False, capture_output=True, text=True, timeout=5,
            )
        except (OSError, subprocess.SubprocessError):
            continue
        if result.returncode == 0:
            value = _file_uri_path(result.stdout)
            if value:
                images.append(Path(value))
    return images


def _desktop_live_images():
    if is_xfce_session():
        return _xfce_live_images()
    return _plasma_live_images()


def _desktop_points_at_applied():
    """Whether every live desktop wallpaper is Raptor's own converted file.

    A user who changed one desktop, activity or monitor from Plasma or Xfce's
    own settings should not have an old Raptor image pushed back over it by
    the migration below, so one unrelated live image is enough to say no.
    """
    if not any(APPLIED_DIR.glob("desktop.*")):
        return False
    images = _desktop_live_images()
    if not images:
        return False
    applied = APPLIED_DIR.resolve()
    for live in images:
        try:
            live = live.expanduser().resolve()
        except (OSError, RuntimeError):
            return False
        if live.parent != applied or not live.name.startswith("desktop."):
            return False
    return True


def _desktop_points_at_raptor(source):
    """Whether every live desktop image is Raptor's own output.

    That is either the prepared file (the normal case) or the untouched
    source that Raptor saved before this build converted it. A mix of the two
    is still Raptor's own, it is what a partial apply leaves behind, so the
    migration repairs it. Any other live image means the user set that
    wallpaper somewhere else, and it is left alone.
    """
    try:
        source_path = Path(source).expanduser().resolve()
    except (TypeError, ValueError, OSError, RuntimeError):
        return False
    images = _desktop_live_images()
    if not images:
        return False
    applied = APPLIED_DIR.resolve()
    saw_source = False
    for live in images:
        try:
            live = live.expanduser().resolve()
        except (OSError, RuntimeError):
            return False
        if live.parent == applied and live.name.startswith("desktop."):
            continue
        if _paths_equal(live, source_path):
            saw_source = True
            continue
        return False
    return saw_source


def _lockscreen_live_images():
    """The Image= from the active lock-screen wallpaper section only.

    Scanning every Image= line in kscreenlockerrc also picked up other
    plugins' keys and broke the "is this Raptor's image?" checks.
    """
    value = _kconfig_read(
        _kde_config_home() / "kscreenlockerrc",
        LOCK_WALLPAPER_SECTION,
        "Image",
    )
    if not value:
        return []
    path = _file_uri_path(value)
    return [Path(path)] if path else []


def _lockscreen_points_at_applied():
    """Whether every saved lock-screen image is Raptor's own converted file."""
    if not any(APPLIED_DIR.glob("lockscreen.*")):
        return False
    images = _lockscreen_live_images()
    if not images:
        return False
    applied = APPLIED_DIR.resolve()
    for live in images:
        try:
            live = live.expanduser().resolve()
        except (OSError, RuntimeError):
            return False
        if live.parent != applied or not live.name.startswith("lockscreen."):
            return False
    return True


def _lockscreen_points_at_source(source):
    try:
        source_path = Path(source).expanduser().resolve()
    except (TypeError, ValueError, OSError, RuntimeError):
        return False
    images = _lockscreen_live_images()
    return bool(images) and all(_paths_equal(live, source_path) for live in images)


def _plasma_points_at(image_path, source_path=None, attempts=30):
    """Wait for Plasma's saved Image= to become the prepared file.

    A qdbus script can exit 0 without changing anything when it finds no
    desktops. Checking the saved config turns that silent no-op into a
    fallback instead of a success message. A saved source file still being
    live means at least one desktop kept the old crop, so that is a failure
    even if another desktop already points at the prepared image.
    """
    expected = Path(image_path).expanduser()
    source = Path(source_path).expanduser() if source_path is not None else None
    applied_dir = APPLIED_DIR.resolve()
    for attempt in range(max(1, attempts)):
        images = _plasma_live_images()
        if any(_paths_equal(live, expected) for live in images):
            if source is not None and any(_paths_equal(live, source) for live in images):
                if attempt + 1 < attempts:
                    time.sleep(0.1)
                continue
            old_applied = False
            for live in images:
                try:
                    resolved = live.expanduser().resolve()
                except (OSError, RuntimeError):
                    old_applied = True
                    break
                if resolved.parent == applied_dir and not _paths_equal(resolved, expected):
                    old_applied = True
                    break
            if not old_applied:
                return True
        if attempt + 1 < attempts:
            time.sleep(0.1)
    return False


def _persist_applied(image_path, name):
    """Copy a prepared image beside the app's data so cache pruning and source
    deletions cannot break the desktop or lock screen that uses it.

    The saved name includes a hash of the image bytes. Plasma caches a
    wallpaper texture by its file URL, so reusing a fixed desktop.png name
    made Whole artwork keep showing the old cached crop even after the PNG
    changed. A new name for new pixels forces Plasma to load the new frame.
    """
    source = Path(image_path)
    APPLIED_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    suffix = source.suffix.lower() or ".png"
    digest = hashlib.sha256()
    try:
        with open(source, "rb") as handle:
            for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                digest.update(chunk)
        token = digest.hexdigest()[:16]
        destination = APPLIED_DIR / f"{name}.{token}{suffix}"
        if destination.is_file() and destination.stat().st_size > 0:
            return destination
        temporary = destination.with_name(
            f".{destination.name}.{os.getpid()}.{threading.get_ident()}.tmp"
        )
        shutil.copy2(source, temporary)
        temporary.replace(destination)
    except OSError as exc:
        try:
            temporary.unlink(missing_ok=True)
        except (OSError, UnboundLocalError):
            pass
        raise ValueError(f"the wallpaper could not be kept for the session: {exc}") from exc
    return destination


def _prune_applied(name, keep_path, keep_count=3):
    """Remove old applied frames of one target after a successful apply.

    The live frame is kept, plus a couple of recent ones so a quick re-apply
    of the previous image still finds its file. Old hash-named frames from
    earlier renders would otherwise pile up in the data folder.
    """
    try:
        keep = Path(keep_path).resolve()
        candidates = [
            item for item in APPLIED_DIR.glob(f"{name}.*")
            if item.is_file() and not item.name.startswith(".")
        ]
    except OSError:
        return
    candidates.sort(
        key=lambda item: (item.resolve() == keep, _safe_mtime(item)), reverse=True
    )
    for stale in candidates[keep_count:]:
        if stale.resolve() == keep:
            continue
        try:
            stale.unlink()
        except OSError:
            pass


def _safe_mtime(path):
    try:
        return path.stat().st_mtime
    except OSError:
        return 0.0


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


def prepare_wallpaper(image_path, mode=DEFAULT_CONVERT_MODE, target_size=None,
                      crop=None, target="desktop", fill_mode=None):
    """Return a lossless PNG sized for the screen, cached per source revision.

    No network call, no generated pixels and no watermark: the output is the
    artwork cropped and scaled locally, or the whole artwork placed with the
    chosen fit mode (Fit with a soft backdrop, Stretch, Center or Tile). The
    cache key includes the fit mode so switching Fit mode always re-renders.
    The source is never overwritten.
    """
    source = Path(image_path).expanduser()
    if not source.is_file() or source.suffix.lower() not in IMAGE_EXTS:
        raise ValueError("choose an existing supported image")
    if mode not in {value for _, value in CONVERT_MODES}:
        raise ValueError("unknown wallpaper conversion mode")
    try:
        fill = int(fill_mode) if fill_mode is not None else DEFAULT_FILL_MODE
    except (TypeError, ValueError):
        fill = DEFAULT_FILL_MODE
    if fill not in {value for _, value in FILL_MODES}:
        fill = DEFAULT_FILL_MODE
    if mode == "smart":
        # Whole artwork is already a complete frame; its own fit mode is Fit.
        fill = 1
    if mode == "original":
        return source

    width, height = target_size or screen_size()
    width, height = int(width), int(height)
    if width < 320 or height < 240:
        raise ValueError("the screen size is not usable")

    effective_crop = None
    if mode == "crop":
        effective_crop = _sanitize_crop(crop) or load_crop(source, target)
        if effective_crop is None:
            effective_crop = dict(DEFAULT_CROP)

    try:
        stat = source.stat()
    except OSError as exc:
        raise ValueError(f"the image could not be read: {exc}") from exc
    crop_key = ""
    if effective_crop is not None:
        crop_key = (
            f"|{effective_crop['zoom']:.4f},{effective_crop['cx']:.6f},"
            f"{effective_crop['cy']:.6f}"
        )
    key = (
        f"{source.resolve()}|{stat.st_mtime_ns}|{stat.st_size}|"
        f"{width}x{height}|{mode}|fill-{fill}|{CONVERT_MODE_VERSION}{crop_key}"
    )
    digest = hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]
    stem = re.sub(r"[^A-Za-z0-9._-]+", "-", source.stem).strip("-.")[:48] or "wallpaper"
    CONVERTED_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    output = CONVERTED_DIR / (
        f"{stem}-{width}x{height}-{mode}-f{fill}-{digest}.png"
    )
    try:
        if output.is_file() and output.stat().st_size > 0:
            return output
    except OSError:
        pass

    pixbuf = _load_source_pixbuf(source, width, height)
    result = _render_frame(pixbuf, width, height, mode, effective_crop, fill)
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


def _xfce_last_image_properties(xfconf):
    """The backdrop properties Xfce is actually using.

    Xfce names each monitor's backdrop after the connector (monitor0,
    monitorHDMI-1, monitorDP-1, ). The old fixed monitor0 path only worked
    on the simplest single-monitor setup; on a laptop with an external screen
    the visible desktop could keep its old wallpaper while the command still
    returned success. Enumerate the live properties and update every one.
    """
    fallback = "/backdrop/screen0/monitor0/workspace0/last-image"
    try:
        result = subprocess.run(
            [xfconf, "-c", "xfce4-desktop", "-l"],
            check=False, capture_output=True, text=True, timeout=5,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        print(f"[raptor-wallpaper] xfconf list failed: {exc}", file=sys.stderr)
        return [fallback]
    if result.returncode != 0:
        print("[raptor-wallpaper] xfconf could not list the desktop properties",
              file=sys.stderr)
        return []
    properties = [
        line.strip() for line in result.stdout.splitlines()
        if line.strip().startswith("/backdrop/")
        and line.strip().endswith("/last-image")
    ]
    return properties or [fallback]


def _set_xfce_backdrop(xfconf, image_path, style):
    """Set the image and fit on every Xfce backdrop property.

    Returns True only when every monitor and workspace accepted both the
    image and its fit mode. Reporting success after one of them changed would
    leave the reported crop on another screen while the app says applied.
    Each command tries to create the property first and then retries without
    -n, because xfconf-query rejects -n for a property that already exists.
    """
    properties = [
        prop for prop in _xfce_last_image_properties(xfconf)
        if prop.endswith("/last-image")
    ]
    if not properties:
        return False
    for image_property in properties:
        image_command = [
            xfconf, "-c", "xfce4-desktop", "-p", image_property,
            "-t", "string", "-s", image_path,
        ]
        result = None
        for create in (True, False):
            command = list(image_command)
            if create:
                command.insert(5, "-n")
            try:
                result = subprocess.run(
                    command, check=False, capture_output=True, text=True,
                    timeout=5,
                )
            except (OSError, subprocess.SubprocessError) as exc:
                print(f"[raptor-wallpaper] xfconf image failed: {exc}",
                      file=sys.stderr)
                result = None
                break
            if result.returncode == 0:
                break
        if result is None or result.returncode != 0:
            return False
        style_property = image_property[:-len("/last-image")] + "/image-style"
        style_command = [
            xfconf, "-c", "xfce4-desktop", "-p", style_property,
            "-t", "int", "-s", str(style),
        ]
        style_ok = False
        for create in (True, False):
            command = list(style_command)
            if create:
                command.insert(5, "-n")
            try:
                style_result = subprocess.run(
                    command, check=False, capture_output=True, text=True,
                    timeout=5,
                )
            except (OSError, subprocess.SubprocessError) as exc:
                print(f"[raptor-wallpaper] xfconf style failed: {exc}",
                      file=sys.stderr)
                break
            if style_result.returncode == 0:
                style_ok = True
                break
        if not style_ok:
            return False
    return True


def _kconfig_edit(path, updates):
    """Set key=value pairs in KConfig INI files without losing other keys.

    Each update is (section_header, key, value). This is the fallback for
    systems where kwriteconfig6 and kwriteconfig5 are both missing, so the
    lock screen and the Plasma desktop can still be configured directly.
    """
    path = Path(path)
    try:
        original = path.read_text(encoding="utf-8", errors="replace")
        lines = original.splitlines()
    except OSError:
        lines = []
    for section, key, value in updates:
        start = next(
            (i for i, line in enumerate(lines) if line.strip() == section), None
        )
        if start is None:
            if lines and lines[-1].strip():
                lines.append("")
            lines.append(section)
            lines.append(f"{key}={value}")
            continue
        end = len(lines)
        for i in range(start + 1, len(lines)):
            stripped = lines[i].strip()
            if stripped.startswith("[") and stripped.endswith("]"):
                end = i
                break
        replaced = False
        for i in range(start + 1, end):
            stripped = lines[i].strip()
            if stripped.startswith(f"{key}="):
                lines[i] = f"{key}={value}"
                replaced = True
                break
        if not replaced:
            insert_at = end
            while insert_at > start + 1 and not lines[insert_at - 1].strip():
                insert_at -= 1
            lines.insert(insert_at, f"{key}={value}")
    text = "\n".join(lines).rstrip("\n") + "\n"
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary = path.with_name(
            f".{path.name}.{os.getpid()}.{threading.get_ident()}.tmp"
        )
        temporary.write_text(text, encoding="utf-8")
        try:
            os.chmod(temporary, path.stat().st_mode & 0o777)
        except OSError:
            pass
        temporary.replace(path)
        return True
    except OSError as exc:
        print(f"[raptor-wallpaper] could not write {path.name}: {exc}", file=sys.stderr)
        return False


def _kconfig_read(path, section, key):
    """Read one key from a section of a KConfig INI file, or empty string."""
    try:
        lines = Path(path).read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return ""
    current = None
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            current = stripped
            continue
        if current == section and stripped.startswith(f"{key}="):
            return stripped[len(key) + 1:].strip()
    return ""


def _plasma_desktop_containment_ids(text):
    sections = {}
    order = []
    current = None
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            current = stripped
            sections.setdefault(current, [])
            order.append(current)
            continue
        if current is not None:
            sections[current].append(stripped)
    desktop_ids = []
    for section in order:
        match = re.fullmatch(r"\[Containments\]\[(\d+)\]", section, re.IGNORECASE)
        if not match:
            continue
        lines = sections.get(section, [])
        is_desktop = (
            "plugin=org.kde.desktopcontainment" in lines
            or "plugin=org.kde.plasma.folder" in lines
        )
        if is_desktop and match.group(1) not in desktop_ids:
            desktop_ids.append(match.group(1))
    if desktop_ids:
        return desktop_ids
    # Older or unusual layouts without a plugin= line: fall back to every
    # containment that stores an image wallpaper group.
    for section in order:
        match = re.fullmatch(
            r"\[Containments\]\[(\d+)\]\[Wallpaper\]\[org\.kde\.image\]\[General\]",
            section, re.IGNORECASE,
        )
        if match and match.group(1) not in desktop_ids:
            desktop_ids.append(match.group(1))
    return desktop_ids


def _qdbus_script_commands(script):
    commands = []
    for name in ("qdbus6", "qdbus"):
        binary = shutil.which(name)
        if binary:
            commands.append([
                binary, "org.kde.plasmashell", "/PlasmaShell",
                "org.kde.PlasmaShell.evaluateScript", script,
            ])
    busctl = shutil.which("busctl")
    if busctl:
        commands.append([
            busctl, "--user", "call", "org.kde.plasmashell", "/PlasmaShell",
            "org.kde.PlasmaShell.evaluateScript", "s", script,
        ])
    return commands


def _run_plasma_script(script, timeout=6):
    """Run a Plasma scripting command through qdbus6, qdbus or busctl.

    Returns (ran, desktop_count). A zero desktop count means Plasma answered
    but no desktop containment ran the script, which the caller must not treat
    as success.
    """
    for command in _qdbus_script_commands(script):
        try:
            result = subprocess.run(
                command, check=False, capture_output=True, text=True, timeout=timeout,
            )
        except (OSError, subprocess.SubprocessError) as exc:
            print(f"[raptor-wallpaper] {command[0]} failed: {exc}", file=sys.stderr)
            continue
        if result.returncode != 0:
            continue
        output = (result.stdout or "").strip()
        desktop_count = None
        numbers = re.findall(r"-?\d+", output)
        if numbers:
            try:
                desktop_count = int(numbers[-1])
            except ValueError:
                desktop_count = None
        elif not output:
            desktop_count = None
        if desktop_count == 0:
            continue
        return True, desktop_count
    return False, None


def _plasma_write_direct(image_url, fill):
    """Write the Plasma desktop wallpaper config directly as a fallback."""
    path = _kde_config_home() / "plasma-org.kde.plasma.desktop-appletsrc"
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return False
    ids = _plasma_desktop_containment_ids(text)
    if not ids:
        return False
    updates = []
    for containment in ids:
        updates.append((f"[Containments][{containment}]", "wallpaperplugin", "org.kde.image"))
        section = f"[Containments][{containment}][Wallpaper][org.kde.image][General]"
        updates.append((section, "Image", image_url))
        updates.append((section, "FillMode", str(fill)))
    return _kconfig_edit(path, updates)


def _reload_lockscreen():
    """Ask the running Plasma locker to reload its saved wallpaper.

    The lock screen is spawned fresh on each lock and reads kscreenlockerrc,
    so writing the file already applies the next lock. When a greeter process
    is already alive, ask the screen-locker D-Bus names/paths to reload. This
    runs in a background thread with short timeouts so a hung locker can
    never delay the app window or the wallpaper apply result.
    """
    commands = []
    for name in ("qdbus6", "qdbus"):
        binary = shutil.which(name)
        if not binary:
            continue
        for service, path in (
            ("org.kde.screensaver", "/ScreenSaver"),
            ("org.kde.screensaver", "/org/freedesktop/ScreenSaver"),
            ("org.freedesktop.ScreenSaver", "/ScreenSaver"),
            ("org.freedesktop.ScreenSaver", "/org/freedesktop/ScreenSaver"),
        ):
            commands.append([binary, service, path, "configure"])
            commands.append([
                binary, service, path, "org.kde.screensaver.configure"
            ])
    busctl = shutil.which("busctl")
    if busctl:
        commands.append([
            busctl, "--user", "call", "org.kde.screensaver", "/ScreenSaver",
            "org.kde.screensaver", "configure",
        ])
        commands.append([
            busctl, "--user", "call", "org.kde.screensaver",
            "/ScreenSaver", "org.freedesktop.ScreenSaver", "configure",
        ])
    gdbus = shutil.which("gdbus")
    if gdbus:
        for service, path in (
            ("org.kde.screensaver", "/ScreenSaver"),
            ("org.freedesktop.ScreenSaver", "/ScreenSaver"),
            ("org.freedesktop.ScreenSaver", "/org/freedesktop/ScreenSaver"),
        ):
            commands.append([
                gdbus, "call", "--session", "--dest", service,
                "--object-path", path, "--method",
                "org.kde.screensaver.configure",
            ])
    def run_reloads():
        for command in commands:
            try:
                subprocess.run(
                    command, check=False, capture_output=True, text=True,
                    timeout=2.5, stdin=subprocess.DEVNULL,
                )
            except (OSError, subprocess.SubprocessError):
                continue

    threading.Thread(
        target=run_reloads, name="raptor-lock-reload", daemon=True
    ).start()


def apply_lockscreen_wallpaper(image_path, fill_mode=DEFAULT_FILL_MODE,
                               convert_mode="crop", target_size=None, crop=None):
    """Set the lock-screen image without changing the desktop wallpaper.

    On Plasma this writes the KDE lock-screen config (kscreenlockerrc) with
    the image file URI, PreviewImage, FillMode and WallpaperPlugin keys, then
    verifies the saved values and asks the locker to reload. The chosen fit
    mode is honoured both when preparing the image and in the lock-screen
    FillMode key.
    """
    path = Path(image_path).expanduser()
    if not path.is_file() or path.suffix.lower() not in IMAGE_EXTS:
        return False, "Choose an existing supported image file"
    try:
        lock_fill = int(fill_mode)
    except (TypeError, ValueError):
        lock_fill = DEFAULT_FILL_MODE
    if lock_fill not in {value for _, value in FILL_MODES}:
        lock_fill = DEFAULT_FILL_MODE
    if convert_mode == "smart":
        lock_fill = 1
    try:
        path = _persist_applied(
            prepare_wallpaper(
                path, convert_mode, target_size, crop, "lock", fill_mode=lock_fill
            ),
            "lockscreen",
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
        ok, _msg = apply_wallpaper(path, lock_fill, "original", target_size)
        if ok:
            _prune_applied("lockscreen", path)
            return True, "On Xfce the lock screen shows the desktop wallpaper, so the wallpaper was set, lock the screen to see it."
        return False, "Could not set the wallpaper on Xfce"

    if not is_kde and not (_kde_config_home() / "kscreenlockerrc").is_file():
        return False, "Lock-screen wallpapers are supported on KDE Plasma and Xfce"

    image_uri = path.resolve().as_uri()
    lock_section = LOCK_WALLPAPER_SECTION
    config_path = _kde_config_home() / "kscreenlockerrc"
    updates = [
        ("[Greeter]", "WallpaperPlugin", "org.kde.image"),
        (lock_section, "Image", image_uri),
        (lock_section, "PreviewImage", image_uri),
        (lock_section, "FillMode", str(lock_fill)),
    ]
    # Let kwriteconfig6/kwriteconfig5 write first when available (KConfig's own
    # formatting and change notifications), then apply the same keys directly
    # so the active section is correct even if the CLI is missing or cannot
    # represent the nested group. The direct write is idempotent and preserves
    # every unrelated key and plugin section.
    for writer_name in ("kwriteconfig6", "kwriteconfig5"):
        writer = shutil.which(writer_name)
        if not writer:
            continue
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
                continue
            ok = True
            for key, value in (
                ("Image", image_uri),
                ("PreviewImage", image_uri),
                ("FillMode", str(lock_fill)),
            ):
                result = subprocess.run(
                    base + ["--key", key, value],
                    check=False, capture_output=True, text=True, timeout=10,
                )
                if result.returncode != 0:
                    ok = False
                    break
            if ok:
                break
        except (OSError, subprocess.TimeoutExpired) as exc:
            print(f"[raptor-wallpaper] {writer_name} failed: {exc}", file=sys.stderr)
    written = _kconfig_edit(config_path, updates)
    if not written:
        return False, "Could not save the lock-screen settings (kscreenlockerrc is not writable)"
    saved_plugin = _kconfig_read(config_path, "[Greeter]", "WallpaperPlugin")
    saved_image = _kconfig_read(config_path, lock_section, "Image")
    saved_preview = _kconfig_read(config_path, lock_section, "PreviewImage")
    saved_fill = _kconfig_read(config_path, lock_section, "FillMode")
    expected_path = os.fspath(path.resolve())
    if saved_plugin and saved_plugin != "org.kde.image":
        return False, "The lock-screen wallpaper plugin could not be saved"
    if (_file_uri_path(saved_image) != expected_path
            and _file_uri_path(saved_image) != os.fspath(path)):
        return False, "The lock-screen settings were written but could not be verified"
    if saved_preview and _file_uri_path(saved_preview) != expected_path:
        return False, "The lock-screen preview could not be saved"
    if saved_fill and saved_fill != str(lock_fill):
        return False, "The lock-screen fit mode could not be saved"
    _reload_lockscreen()
    _prune_applied("lockscreen", path)
    return True, "Lock-screen wallpaper saved. Lock the screen to see it."


def apply_wallpaper(image_path, fill_mode, convert_mode=DEFAULT_CONVERT_MODE,
                    target_size=None, crop=None, target="desktop"):
    """Apply the wallpaper. On Xfce set the desktop backdrop directly with
    xfconf-query; on Plasma use KDE's scripting bridge (sets both Image and
    FillMode together), falling back to plasma-apply-wallpaperimage and to a
    direct Plasma config edit with a scripted reload.

    The source is converted for the actual screen first using the chosen fit
    mode, so square art and portrait photos fill a 16:9 desktop sharply. The
    prepared frame is always rendered at the panel's real pixel size.
    """
    image_path = os.path.abspath(os.fspath(image_path))
    source_image = image_path
    if not os.path.isfile(image_path) or Path(image_path).suffix.lower() not in IMAGE_EXTS:
        return False, "Select an existing supported image file"
    try:
        fill = int(fill_mode)
    except (TypeError, ValueError):
        fill = DEFAULT_FILL_MODE
    if fill not in {value for _, value in FILL_MODES}:
        fill = DEFAULT_FILL_MODE
    try:
        image_path = os.fspath(_persist_applied(
            prepare_wallpaper(
                image_path, convert_mode, target_size, crop, target, fill_mode=fill
            ),
            "desktop"
        ))
    except (ValueError, OSError) as exc:
        return False, f"Could not prepare the wallpaper: {exc}"
    # The path is embedded in a JavaScript string that Plasma evaluates, and in
    # a URL. Both must be escaped: a filename containing a quote, backslash, '#'
    # or '%' used to break the script (or inject into it) and fail silently.
    import json
    from urllib.parse import quote
    image_url = "file://" + quote(os.path.abspath(image_path))
    # Keep the applied fill consistent with the prepared frame: the untouched
    # original keeps the chosen Fit/Fill/Stretch/Center/Tile value, while a
    # screen-sized frame (including a rendered tile) displays unscaled.
    plasma_fill = effective_fill_mode(convert_mode, fill)
    # Xfce path: update every live backdrop property, one per monitor and
    # workspace, so an external screen does not keep the old image. xfconf
    # image-style values are 0 Auto, 1 Centered, 2 Tiled, 3 Stretched,
    # 4 Scaled, 5 Zoomed; Raptor's fill modes map Fill->Zoomed, Fit->Scaled,
    # Stretch->Stretched, Center->Centered, Tile->Tiled. This branch is
    # gated on an Xfce session: a Plasma install that happens to have
    # xfconf installed must still use the Plasma path below.
    xfconf = shutil.which("xfconf-query")
    if is_xfce_session():
        if not xfconf:
            return False, "Xfce's xfconf-query is unavailable, so the wallpaper could not be set"
        style = {2: 5, 1: 4, 0: 3, 6: 1, 3: 2}.get(plasma_fill, 4)
        if _set_xfce_backdrop(xfconf, image_path, style):
            _prune_applied("desktop", image_path)
            return True, "Wallpaper applied"
        return False, "Xfce's desktop settings could not be updated"
    script = f"""
var allDesktops = desktops();
for (var i = 0; i < allDesktops.length; i++) {{
    var d = allDesktops[i];
    d.wallpaperPlugin = "org.kde.image";
    d.currentConfigGroup = ["Wallpaper", "org.kde.image", "General"];
    d.writeConfig("Image", {json.dumps(image_url)});
    d.writeConfig("FillMode", {plasma_fill});
    d.reloadConfig();
}}
allDesktops.length;
"""
    reload_script = f"""
var allDesktops = desktops();
for (var i = 0; i < allDesktops.length; i++) {{
    var d = allDesktops[i];
    d.wallpaperPlugin = "org.kde.image";
    d.currentConfigGroup = ["Wallpaper", "org.kde.image", "General"];
    d.writeConfig("Image", {json.dumps(image_url)});
    d.writeConfig("FillMode", {plasma_fill});
    d.reloadConfig();
}}
allDesktops.length;
"""
    ran, _count = _run_plasma_script(script)
    if ran and _plasma_points_at(image_path, source_image, attempts=12):
        _prune_applied("desktop", image_path)
        return True, "Wallpaper applied"

    # plasma-apply-wallpaperimage gained --fill-mode in Plasma 6.2; older
    # releases reject the unknown option, so retry plain if it complains.
    binary = shutil.which("plasma-apply-wallpaperimage")
    if binary:
        for fallback_argv in (
            [binary, "--fill-mode", str(plasma_fill), image_path],
            [binary, image_path],
        ):
            try:
                result = subprocess.run(
                    fallback_argv,
                    check=False, capture_output=True, text=True, timeout=8,
                )
            except (OSError, subprocess.SubprocessError) as exc:
                print(f"[raptor-wallpaper] plasma-apply-wallpaperimage failed: {exc}", file=sys.stderr)
                continue
            if result.returncode != 0:
                continue
            if _plasma_points_at(image_path, source_image, attempts=12):
                _prune_applied("desktop", image_path)
                return True, "Wallpaper applied"
            if not _plasma_live_images():
                # No Plasma config to read (a very different layout); the
                # command succeeded, so keep the success path.
                _prune_applied("desktop", image_path)
                if "--fill-mode" in fallback_argv:
                    return True, "Wallpaper applied"
                return True, "Wallpaper applied (fit mode not changed, set manually if needed)"

    # Direct config fallback: write Image and FillMode into the desktop
    # containment groups, then ask the running shell to reload them. This also
    # works where qdbus/qdbus6 are absent but busctl is available.
    if _plasma_write_direct(image_url, plasma_fill):
        _run_plasma_script(reload_script)
        if _plasma_points_at(image_path, source_image, attempts=20):
            _prune_applied("desktop", image_path)
            return True, "Wallpaper applied"

    if _plasma_live_images():
        return False, "Plasma did not switch to the prepared wallpaper, try Desktop and Wallpaper again"
    return False, "Plasma is not responding, is a session running?"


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
            # new_from_file_at_scale decodes the pixels but does not apply the
            # camera's EXIF orientation. Thumbnails and the top preview could
            # therefore appear sideways while the crop editor (which uses
            # _load_source_pixbuf) showed the correct rotation.
            try:
                oriented = pixbuf.apply_embedded_orientation()
                if oriented is not None:
                    pixbuf = oriented
            except (AttributeError, GLib.Error):
                pass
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
        # CONTAIN, not COVER: a portrait or square artwork must show its whole
        # shape in the grid, the same as the preview and the converted frame.
        picture.set_content_fit(Gtk.ContentFit.CONTAIN)
        picture.set_halign(Gtk.Align.FILL)
        picture.set_valign(Gtk.Align.FILL)
        picture.add_css_class("wallpaper-thumb")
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


class WallpaperCropWindow(Adw.Window):
    """Drag-and-zoom crop editor for one wallpaper.

    The preview is rendered at the real screen aspect ratio with the same
    functions that produce the applied PNG, so the frame is what the desktop
    will show. Zoom is relative to the smallest crop that already covers the
    screen; panning is clamped so the frame can never leave the image. It
    opens in "Whole artwork" when that is the mode already saved, so hitting
    Apply does not silently turn a scale-to-fit wallpaper into a crop.
    """

    PREVIEW_WIDTH = 900

    def __init__(self, parent, image_path, crop, screen_size, on_apply,
                 on_restore=None, whole=False, target="desktop", fill_mode=1):
        super().__init__()
        self.set_transient_for(parent)
        self.set_modal(True)
        self.set_title("Crop and position")
        self.set_default_size(960, 720)
        self._path = Path(image_path)
        self._screen_size = (max(320, int(screen_size[0])),
                            max(240, int(screen_size[1])))
        self._on_apply = on_apply
        self._on_restore = on_restore
        self._target = "lock" if target == "lock" else "desktop"
        try:
            self._fill_mode = int(fill_mode)
        except (TypeError, ValueError):
            self._fill_mode = 1
        if self._fill_mode not in {value for _, value in FILL_MODES}:
            self._fill_mode = 1
        self._crop = _sanitize_crop(crop) or dict(DEFAULT_CROP)
        self._whole = bool(whole)
        self._pixbuf = None
        self._drag_origin = None
        self._render_source = 0
        self._syncing = False
        self._preview_height = max(
            1,
            round(self.PREVIEW_WIDTH * self._screen_size[1]
                  / self._screen_size[0]),
        )
        self._preview_w = self.PREVIEW_WIDTH
        self._preview_h = self._preview_height
        self._build_ui()
        threading.Thread(target=self._load_source, daemon=True).start()

    def _build_ui(self):
        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.set_content(root)

        header = Adw.HeaderBar()
        root.append(header)
        cancel = Gtk.Button(label="Cancel")
        cancel.set_tooltip_text("Close without changing the wallpaper")
        cancel.connect("clicked", lambda *_: self.close())
        header.pack_start(cancel)
        apply_button = Gtk.Button(label="Apply")
        apply_button.add_css_class("suggested-action")
        apply_button.set_tooltip_text(
            "Save this framing and apply it to the "
            + ("lock screen" if self._target == "lock" else "desktop")
        )
        apply_button.set_sensitive(False)
        apply_button.connect("clicked", self._on_apply_clicked)
        header.pack_end(apply_button)
        self.apply_button = apply_button

        body = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        body.set_margin_top(14)
        body.set_margin_bottom(16)
        body.set_margin_start(18)
        body.set_margin_end(18)
        root.append(body)

        self.picture = Gtk.Picture()
        self.picture.set_content_fit(Gtk.ContentFit.CONTAIN)
        self.picture.set_size_request(-1, 360)
        self.picture.set_halign(Gtk.Align.FILL)
        self.picture.set_valign(Gtk.Align.FILL)
        self.picture.add_css_class("card")
        try:
            self.picture.set_cursor(Gdk.Cursor.new_from_name("grab"))
        except (TypeError, GLib.Error, RuntimeError):
            pass
        drag = Gtk.GestureDrag()
        drag.set_button(1)
        drag.connect("drag-begin", self._on_drag_begin)
        drag.connect("drag-update", self._on_drag_update)
        drag.connect("drag-end", self._on_drag_end)
        self.picture.add_controller(drag)
        scroll = Gtk.EventControllerScroll.new(
            Gtk.EventControllerScrollFlags.VERTICAL
        )
        scroll.connect("scroll", self._on_scroll)
        self.picture.add_controller(scroll)
        body.append(self.picture)

        self.status = Gtk.Label(label="Loading the image", xalign=0, wrap=True)
        self.status.add_css_class("dim-label")
        body.append(self.status)

        target_name = "lock screen" if self._target == "lock" else "desktop"
        hint = Gtk.Label(
            label="Drag the artwork to move it. Scroll or use the slider to zoom. "
                  "\"Whole artwork\" scales every edge up to fit and fills the "
                  "rest with a smooth extension of the artwork's edges. The frame matches "
                  f"your screen, so this is the framing the {target_name} will get.",
            xalign=0, wrap=True,
        )
        hint.add_css_class("dim-label")
        body.append(hint)

        options = Adw.PreferencesGroup()
        body.append(options)
        self.whole_row = Adw.ActionRow(
            title="Whole artwork",
            subtitle="Fit every edge on screen instead of filling it with a crop",
        )
        self.whole_switch = Gtk.Switch()
        self.whole_switch.set_valign(Gtk.Align.CENTER)
        self.whole_switch.set_active(self._whole)
        self.whole_switch.connect("notify::active", self._on_whole_changed)
        self.whole_row.add_suffix(self.whole_switch)
        self.whole_row.set_activatable_widget(self.whole_switch)
        options.add(self.whole_row)

        zoom_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        zoom_box.append(Gtk.Label(label="Zoom"))
        self.zoom = Gtk.Scale.new_with_range(
            Gtk.Orientation.HORIZONTAL, CROP_MIN_ZOOM, CROP_MAX_ZOOM, 0.01
        )
        self.zoom.set_value(self._crop["zoom"])
        self.zoom.set_draw_value(False)
        self.zoom.set_hexpand(True)
        self.zoom.connect("value-changed", self._on_zoom_changed)
        zoom_box.append(self.zoom)
        self.zoom_value = Gtk.Label(label=f"{self._crop['zoom']:.2f}×")
        zoom_box.append(self.zoom_value)
        body.append(zoom_box)
        self._sync_whole_labels()

        actions = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        reset = Gtk.Button(label="Reset framing")
        reset.set_tooltip_text(
            "Return to the centred crop that fills the screen; the saved crop "
            "is forgotten when you apply"
        )
        reset.connect("clicked", self._on_reset)
        actions.append(reset)
        if self._on_restore is not None:
            restore = Gtk.Button(label="Use original")
            restore.set_tooltip_text(
                "Apply the untouched original file; no Raptor crop or "
                "generated backdrop"
            )
            restore.connect("clicked", self._on_restore_clicked)
            actions.append(restore)
        body.append(actions)

        keys = Gtk.EventControllerKey()
        keys.connect("key-pressed", self._on_key_pressed)
        self.add_controller(keys)

    def _load_source(self):
        try:
            pixbuf = _load_source_pixbuf(self._path, *self._screen_size)
            width = max(1, pixbuf.get_width())
            height = max(1, pixbuf.get_height())
            longest = max(width, height)
            if longest > 2400:
                factor = 2400 / longest
                pixbuf = _scale_pixbuf_high_quality(
                    pixbuf, max(1, round(width * factor)),
                    max(1, round(height * factor)),
                )
        except (GLib.Error, OSError, ValueError) as exc:
            GLib.idle_add(self._load_failed, str(exc))
            return
        GLib.idle_add(self._source_ready, pixbuf)

    def _load_failed(self, message):
        self.status.set_text(f"This image could not be opened: {message}")
        return False

    def _source_ready(self, pixbuf):
        self._pixbuf = pixbuf
        self.apply_button.set_sensitive(True)
        self.status.set_text(
            "Move and zoom until the part you want is inside the frame."
        )
        self._schedule_render()
        return False

    def _schedule_render(self):
        if self._render_source:
            return
        self._render_source = GLib.timeout_add(20, self._render_preview)

    def _render_preview(self):
        self._render_source = 0
        if self._pixbuf is None:
            return False
        try:
            if self._whole:
                frame = _fit_frame(
                    self._pixbuf, self.PREVIEW_WIDTH, self._preview_height,
                    self._fill_mode,
                )
            else:
                frame = _crop_frame(
                    self._pixbuf, self.PREVIEW_WIDTH, self._preview_height,
                    self._crop,
                )
            self.picture.set_pixbuf(frame)
        except (GLib.Error, ValueError) as exc:
            self.status.set_text(f"This image could not be rendered: {exc}")
        self.zoom_value.set_text(f"{self._crop['zoom']:.2f}×")
        return False

    def _on_drag_begin(self, _gesture, _start_x, _start_y):
        if self._pixbuf is None or self._whole:
            return
        self._drag_origin = (self._crop["cx"], self._crop["cy"])
        try:
            self.picture.set_cursor(Gdk.Cursor.new_from_name("grabbing"))
        except (TypeError, GLib.Error, RuntimeError):
            pass

    def _on_drag_update(self, gesture, _offset_x, _offset_y):
        if (
            self._pixbuf is None
            or self._whole
            or self._drag_origin is None
        ):
            return
        success, dx, dy = gesture.get_offset()
        if not success:
            return
        widget_width = self.picture.get_width()
        widget_height = self.picture.get_height()
        if widget_width <= 0 or widget_height <= 0:
            return
        display_scale = min(
            widget_width / self.PREVIEW_WIDTH,
            widget_height / self._preview_height,
        )
        if display_scale <= 0:
            return
        source_width = max(1, self._pixbuf.get_width())
        source_height = max(1, self._pixbuf.get_height())
        _x, _y, rect_width, rect_height, _clamped = _crop_source_rect(
            source_width, source_height,
            self._screen_size[0], self._screen_size[1], self._crop,
        )
        start_cx, start_cy = self._drag_origin
        self._crop["cx"] = (
            start_cx
            - (dx / display_scale) * (rect_width / source_width)
            / self.PREVIEW_WIDTH
        )
        self._crop["cy"] = (
            start_cy
            - (dy / display_scale) * (rect_height / source_height)
            / self._preview_height
        )
        self._crop = _clamp_crop(
            self._crop, source_width, source_height, self._screen_size
        )
        self._schedule_render()

    def _on_drag_end(self, _gesture, _offset_x, _offset_y):
        self._drag_origin = None
        try:
            self.picture.set_cursor(Gdk.Cursor.new_from_name("grab"))
        except (TypeError, GLib.Error, RuntimeError):
            pass

    def _on_scroll(self, _controller, _dx, dy):
        if self._whole or self._pixbuf is None:
            return True
        self._set_zoom(self._crop["zoom"] * (1.12 ** (-dy)))
        return True

    def _set_zoom(self, value):
        try:
            zoom = float(value)
        except (TypeError, ValueError):
            return
        zoom = min(max(zoom, CROP_MIN_ZOOM), CROP_MAX_ZOOM)
        self._crop["zoom"] = zoom
        self._syncing = True
        self.zoom.set_value(zoom)
        self._syncing = False
        self.zoom_value.set_text(f"{zoom:.2f}×")
        if self._pixbuf is not None:
            self._crop = _clamp_crop(
                self._crop, self._pixbuf.get_width(),
                self._pixbuf.get_height(), self._screen_size,
            )
        self._schedule_render()

    def _on_zoom_changed(self, scale):
        if self._syncing:
            return
        self._set_zoom(scale.get_value())

    def _on_whole_changed(self, switch, _param):
        self._whole = bool(switch.get_active())
        self._sync_whole_labels()
        self._schedule_render()

    def _sync_whole_labels(self):
        """Keep the switch's description and the zoom slider in step."""
        self.zoom.set_sensitive(not self._whole)
        self.whole_row.set_subtitle(
            "Every edge is shown, scaled up to fit, with the rest of the "
            "screen carried by a smooth extension of the artwork's edges"
            if self._whole else
            "Fill the screen with the part of the artwork you choose; the "
            "rest is cropped away"
        )

    def _on_reset(self, _button):
        self._crop = dict(DEFAULT_CROP)
        self._whole = False
        self.whole_switch.set_active(False)
        self.zoom.set_sensitive(True)
        self._syncing = True
        self.zoom.set_value(CROP_MIN_ZOOM)
        self._syncing = False
        self.zoom_value.set_text(f"{CROP_MIN_ZOOM:.2f}×")
        self._schedule_render()

    def _on_restore_clicked(self, _button):
        """Close the editor and let the window apply the untouched source."""
        self.close()
        if self._on_restore is not None:
            self._on_restore()

    def _on_key_pressed(self, _controller, keyval, _keycode, _state):
        if keyval == Gdk.KEY_Escape:
            self.close()
            return True
        return False

    def _on_apply_clicked(self, _button):
        if self._whole:
            self._on_apply(None)
        else:
            self._crop = _clamp_crop(
                self._crop,
                self._pixbuf.get_width() if self._pixbuf else 1,
                self._pixbuf.get_height() if self._pixbuf else 1,
                self._screen_size,
            )
            self._on_apply(dict(self._crop))
        self.close()


class RaptorWallpaperWindow(Adw.ApplicationWindow):
    def __init__(self, app):
        super().__init__(application=app)
        self.set_title("Raptor Wallpaper")
        self.set_default_size(760, 620)

        self._cfg = load_config()
        self._selected_path = self._cfg.get("image")
        self._fill_mode = self._cfg.get("fill_mode", DEFAULT_FILL_MODE)
        self._convert_mode = self._cfg.get("convert_mode", DEFAULT_CONVERT_MODE)
        self._lock_fill_mode = self._cfg.get("lock_fill_mode", self._fill_mode)
        self._lock_convert_mode = self._cfg.get("lock_convert_mode", self._convert_mode)
        self._apply_target = self._cfg.get("apply_target", DEFAULT_TARGET)
        if self._apply_target not in {value for _, value in TARGET_MODES}:
            self._apply_target = DEFAULT_TARGET
        self._syncing_target = False
        self._screen_size = screen_size()
        self._cards = []
        self._search_text = ""
        self._monitors = []
        self._watched_folders = set()
        self._gallery_reload_source = 0
        self._config_reload_source = 0
        self._preview_generation = 0
        self._crop_window = None
        # Which target the crop editor will apply to: the desktop or the lock
        # screen (tapping either card under the preview sets it), and which
        # target the big preview currently shows.
        self._crop_target = "desktop"
        self._preview_target = "desktop"

        self._build_ui()
        self._populate_gallery()
        self._watch_sources()
        self._migrate_saved_conversion()

    def _migrate_saved_conversion(self):
        """Rebuild the desktop once when Smart frame's rendering changes.

        The old app left a screen-sized PNG in the data directory, and Plasma
        and Xfce keep pointing at it; a new cache key alone would leave that
        old letterboxed file in place. Re-applying the saved source is the only
        way the fix reaches a wallpaper that is already on screen.
        """
        version = self._cfg.get("convert_mode_version")
        if isinstance(version, int) and version >= CONVERT_MODE_VERSION:
            return
        desktop_image = self._cfg.get("image")
        lock_image = self._cfg.get("lock_image")
        desktop = bool(
            desktop_image and Path(desktop_image).is_file()
            and (_desktop_points_at_applied()
                 or _desktop_points_at_raptor(desktop_image))
        )
        lock_live = _lockscreen_live_images()
        lock = bool(
            lock_image and Path(lock_image).is_file()
            and (not lock_live
                 or _lockscreen_points_at_applied()
                 or _lockscreen_points_at_source(lock_image))
        )
        # Version 8 repair: an existing desktop wallpaper that previously had
        # no lock-screen image gets the same whole-artwork source on the lock
        # screen too, instead of leaving the stock lock wallpaper in place.
        if desktop and not lock and not lock_image:
            lock_image = desktop_image
            self._lock_convert_mode = self._convert_mode
            self._lock_fill_mode = (1 if self._convert_mode == "smart"
                                    else self._fill_mode)
            lock = True
        if not desktop and not lock:
            return
        # Raptor: an install from before Whole artwork was the default was
        # centre-cropping non-wide art. On this upgrade only, a target with no
        # positioned crop saved switches to Whole artwork; a crop the user
        # actually set is kept.
        switched = False
        if desktop and self._convert_mode == "crop" and not load_crop(
            desktop_image, "desktop"
        ):
            self._convert_mode = "smart"
            self._fill_mode = 1
            switched = True
        if lock and self._lock_convert_mode == "crop" and not load_crop(
            lock_image, "lock"
        ):
            self._lock_convert_mode = "smart"
            self._lock_fill_mode = 1
            switched = True
        # Whole artwork always uses Fit (1) so a prepared frame cannot be
        # cropped a second time by Plasma's Fill (2) setting.
        if desktop and self._convert_mode == "smart":
            self._fill_mode = 1
        if lock and self._lock_convert_mode == "smart":
            self._lock_fill_mode = 1
        if switched:
            self._set_convert_mode(self._convert_mode)
        desktop_ok = True
        lock_ok = True
        if desktop:
            desktop_ok, _msg = apply_wallpaper(
                desktop_image, self._fill_mode, self._convert_mode, self._screen_size
            )
        if lock:
            lock_ok, _msg = apply_lockscreen_wallpaper(
                lock_image, self._lock_fill_mode, self._lock_convert_mode, self._screen_size
            )
        if not desktop_ok or not lock_ok:
            return
        # Each target keeps its own source: desktop A and lock screen B must
        # not turn into each other on the next version bump.
        self._cfg["convert_mode_version"] = CONVERT_MODE_VERSION
        if desktop:
            self._cfg.update({
                "image": desktop_image,
                "fill_mode": self._fill_mode,
                "convert_mode": self._convert_mode,
            })
        if lock:
            self._cfg.update({
                "lock_image": lock_image,
                "lock_fill_mode": self._lock_fill_mode,
                "lock_convert_mode": self._lock_convert_mode,
            })
        save_config(self._cfg)

    def _build_ui(self):
        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.set_content(root)

        hb = Adw.HeaderBar()
        root.append(hb)

        browse_btn = Gtk.Button()
        browse_btn.set_child(Gtk.Image.new_from_icon_name("folder-open-symbolic"))
        browse_btn.set_tooltip_text("Browse for an image")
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
        # preview is to show exactly what the desktop will receive.
        self.preview.set_content_fit(Gtk.ContentFit.CONTAIN)
        self.preview.set_size_request(-1, 240)
        self.preview.set_halign(Gtk.Align.FILL)
        self.preview.set_valign(Gtk.Align.FILL)
        self.preview.set_tooltip_text(
            "Click to crop and position this wallpaper"
        )
        try:
            self.preview.set_cursor(Gdk.Cursor.new_from_name("pointer"))
        except (TypeError, GLib.Error, RuntimeError):
            pass
        preview_click = Gtk.GestureClick()
        preview_click.set_button(1)
        preview_click.connect("pressed", self._on_preview_clicked)
        self.preview.add_controller(preview_click)
        self.preview_area = Gtk.Overlay()
        self.preview_area.set_child(self.preview)
        crop_pill = Gtk.Button(label="Crop & position")
        crop_pill.add_css_class("pill")
        crop_pill.set_halign(Gtk.Align.END)
        crop_pill.set_valign(Gtk.Align.END)
        crop_pill.set_margin_bottom(10)
        crop_pill.set_margin_end(10)
        crop_pill.set_tooltip_text(
            "Open the crop and zoom editor for this wallpaper"
        )
        crop_pill.connect("clicked", self._on_preview_clicked)
        self.preview_area.add_overlay(crop_pill)
        content.append(self.preview_area)

        preview_hint = Gtk.Label(
            label="Click the preview to crop and position. Your original file "
                  "is never changed.",
            xalign=0, wrap=True,
        )
        preview_hint.add_css_class("dim-label")
        content.append(preview_hint)

        # The two wallpapers actually in use, each tappable: this is how the
        # lock screen's own framing is reached when it is a different image
        # from the desktop's (the preview above shows the gallery selection).
        self.current_box = Gtk.Box(
            orientation=Gtk.Orientation.VERTICAL, spacing=6
        )
        current_label = Gtk.Label(label="Wallpapers in use", xalign=0)
        current_label.add_css_class("heading")
        self.current_box.append(current_label)
        self.current_cards = Gtk.Box(
            orientation=Gtk.Orientation.HORIZONTAL, spacing=12
        )
        self.current_cards.set_homogeneous(True)
        self.desktop_current, self.desktop_current_detail = self._make_current_card(
            "Desktop"
        )
        self.desktop_current.connect(
            "clicked", lambda *_: self._edit_current("desktop")
        )
        self.current_cards.append(self.desktop_current)
        self.lock_current, self.lock_current_detail = self._make_current_card(
            "Lock screen"
        )
        self.lock_current.connect(
            "clicked", lambda *_: self._edit_current("lock")
        )
        self.current_cards.append(self.lock_current)
        self.current_box.append(self.current_cards)
        self.current_hint = Gtk.Label(
            label="Tap either one to crop and position that wallpaper.",
            xalign=0, wrap=True,
        )
        self.current_hint.add_css_class("dim-label")
        self.current_box.append(self.current_hint)
        content.append(self.current_box)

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

        # Gtk.FlowBox has no set_placeholder (only Gtk.ListBox does), the old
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
        self.gallery_search.set_placeholder_text("Search wallpapers")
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
            "Crop fills the screen with the framing you choose and stays sharp. "
            "Whole artwork scales every edge up to fit and completes the frame "
            "with a smooth extension of the artwork's edges. Nothing is stretched or "
            "generated."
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

        self.target_row = Adw.ComboRow()
        self.target_row.set_title("Apply to")
        self.target_row.set_subtitle(
            "Choose the desktop, the lock screen, or both. Fit and conversion "
            "options below apply to the selected target."
        )
        target_model = Gtk.StringList.new([name for name, _ in TARGET_MODES])
        self.target_row.set_model(target_model)
        target_index = next(
            (i for i, (_, value) in enumerate(TARGET_MODES)
             if value == self._apply_target), 0
        )
        self.target_row.set_selected(target_index)
        self.target_row.connect("notify::selected", self._on_target_changed)
        options_group.add(self.target_row)
        # Fit mode always works: Whole artwork re-renders with Fit, Stretch,
        # Center or Tile, and Original passes the fit straight to Plasma.
        self._sync_fill_row()

        conversion_note = Gtk.Label(
            label="Conversions are made on this computer, saved losslessly as PNG, "
                  "and never uploaded. The soft fill is a resample of the same "
                  "image, not generated content. Your original file is left "
                  "untouched.",
            xalign=0, wrap=True,
        )
        conversion_note.add_css_class("dim-label")
        content.append(conversion_note)

        btn_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        btn_box.set_halign(Gtk.Align.CENTER)
        btn_box.set_margin_top(4)
        content.append(btn_box)

        self.apply_btn = Gtk.Button(label="Apply Wallpaper")
        self.apply_btn.add_css_class("suggested-action")
        self.apply_btn.add_css_class("pill")
        self.apply_btn.connect("clicked", self._on_apply_clicked)
        btn_box.append(self.apply_btn)

        self.lock_btn = Gtk.Button(label="Apply to Lock Screen")
        self.lock_btn.add_css_class("pill")
        if shutil.which("kwriteconfig6") or shutil.which("kwriteconfig5") or shutil.which("busctl"):
            self.lock_btn.set_tooltip_text("Use the selected image for the KDE lock screen without changing the desktop wallpaper")
        else:
            self.lock_btn.set_tooltip_text("On Xfce the lock screen shows the desktop wallpaper, so this sets the desktop wallpaper too")
        self.lock_btn.connect("clicked", self._on_lock_clicked)
        btn_box.append(self.lock_btn)
        self._sync_target_controls()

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
            .wallpaper-thumb {
                background-color: rgba(10, 14, 18, 0.85);
                border-radius: 8px;
            }
        """)
        display = Gdk.Display.get_default()
        if display is not None:
            Gtk.StyleContext.add_provider_for_display(
                display, css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
            )
        self._refresh_current()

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
        self._fill_mode = cfg.get("fill_mode", DEFAULT_FILL_MODE)
        self._convert_mode = cfg.get("convert_mode", DEFAULT_CONVERT_MODE)
        self._lock_fill_mode = cfg.get("lock_fill_mode", self._fill_mode)
        self._lock_convert_mode = cfg.get("lock_convert_mode", self._convert_mode)
        self._apply_target = cfg.get("apply_target", DEFAULT_TARGET)
        if self._apply_target not in {value for _, value in TARGET_MODES}:
            self._apply_target = DEFAULT_TARGET
        for index, (_name, value) in enumerate(TARGET_MODES):
            if value == self._apply_target:
                self._syncing_target = True
                try:
                    if self.target_row.get_selected() != index:
                        self.target_row.set_selected(index)
                finally:
                    self._syncing_target = False
                break
        self._sync_target_controls()
        self._refresh_current()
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

    def _make_current_card(self, title):
        """One compact card for a wallpaper that is in use right now."""
        button = Gtk.Button()
        button.add_css_class("flat")
        button.add_css_class("card")
        button.set_hexpand(True)
        box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        box.set_margin_top(8)
        box.set_margin_bottom(8)
        box.set_margin_start(10)
        box.set_margin_end(10)
        icon = Gtk.Image.new_from_icon_name(
            "preferences-desktop-wallpaper-symbolic"
        )
        icon.set_pixel_size(28)
        icon.set_valign(Gtk.Align.CENTER)
        box.append(icon)
        text = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
        text.set_valign(Gtk.Align.CENTER)
        text.set_hexpand(True)
        heading = Gtk.Label(label=title, xalign=0)
        heading.add_css_class("heading")
        detail = Gtk.Label(label="Not set", xalign=0)
        detail.add_css_class("dim-label")
        detail.set_ellipsize(Pango.EllipsizeMode.END)
        detail.set_max_width_chars(28)
        text.append(heading)
        text.append(detail)
        box.append(text)
        button.set_child(box)
        return button, detail

    def _refresh_current(self):
        """Show what the desktop and the lock screen use, and whether either
        is an image that can be cropped."""
        desktop = self._cfg.get("image")
        lock = self._cfg.get("lock_image")
        desktop_ok = bool(desktop and Path(desktop).is_file())
        lock_ok = bool(lock and Path(lock).is_file())
        self.desktop_current.set_sensitive(desktop_ok)
        self.lock_current.set_sensitive(lock_ok)
        self.desktop_current_detail.set_text(
            Path(desktop).name if desktop_ok else "Not set"
        )
        if not lock_ok:
            self.lock_current_detail.set_text("Not set")
        elif desktop_ok and _paths_equal(lock, desktop):
            self.lock_current_detail.set_text("Same image as desktop")
        else:
            self.lock_current_detail.set_text(Path(lock).name)
        self.current_box.set_visible(desktop_ok or lock_ok)

    def _select_path(self, path):
        """Select an image that may not be in the gallery grid any more."""
        try:
            selected = Path(path).expanduser()
        except (TypeError, ValueError):
            return None
        card = next(
            (c for c in self._cards if _paths_equal(c.image_path, selected)),
            None,
        )
        if card is None:
            card = self._add_card(selected, select_after=True)
        else:
            self._select_card(card)
        return card

    def _edit_current(self, target):
        """Crop the wallpaper that is actually on the desktop or lock screen."""
        path = self._cfg.get("lock_image" if target == "lock" else "image")
        if not path or not Path(path).is_file():
            self._toast("Apply a wallpaper first, then tap it here to crop it")
            return
        self._select_path(path)
        self._open_crop(path, target)

    def _on_preview_clicked(self, *_args):
        """Open the crop editor for the image currently shown in the preview,
        on the target whose framing that preview shows."""
        target = self._preview_target
        if self._apply_target == "lock":
            target = "lock"
        self._open_crop(self._selected_path, target)

    def _target_modes(self, target=None):
        target = self._apply_target if target is None else target
        if target == "lock":
            return self._lock_fill_mode, self._lock_convert_mode
        return self._fill_mode, self._convert_mode

    def _set_target_modes(self, fill_mode, convert_mode):
        if self._apply_target == "lock":
            self._lock_fill_mode = fill_mode
            self._lock_convert_mode = convert_mode
        elif self._apply_target == "both":
            self._fill_mode = fill_mode
            self._convert_mode = convert_mode
            self._lock_fill_mode = fill_mode
            self._lock_convert_mode = convert_mode
        else:
            self._fill_mode = fill_mode
            self._convert_mode = convert_mode

    def _preview_target_for(self):
        return "lock" if self._apply_target == "lock" else "desktop"

    def _load_target_controls(self):
        """Show the selected target's fill and conversion modes in the rows."""
        fill, convert = self._target_modes()
        self._syncing_target = True
        try:
            for index, (_name, value) in enumerate(FILL_MODES):
                if value == fill:
                    if self.fill_row.get_selected() != index:
                        self.fill_row.set_selected(index)
                    break
            for index, (_name, value) in enumerate(CONVERT_MODES):
                if value == convert:
                    if self.convert_row.get_selected() != index:
                        self.convert_row.set_selected(index)
                    break
        finally:
            self._syncing_target = False
        self._sync_fill_row()

    def _sync_target_controls(self):
        labels = {
            "desktop": "Apply to Desktop",
            "lock": "Apply to Lock Screen",
            "both": "Apply to Desktop and Lock Screen",
        }
        try:
            self.apply_btn.set_label(labels.get(self._apply_target, "Apply Wallpaper"))
        except AttributeError:
            pass
        self._load_target_controls()
        if self._selected_path and Path(self._selected_path).is_file():
            self._update_preview(self._selected_path, self._preview_target_for())

    def _on_target_changed(self, row, _param):
        if self._syncing_target:
            return
        index = row.get_selected()
        if not 0 <= index < len(TARGET_MODES):
            return
        self._apply_target = TARGET_MODES[index][1]
        self._cfg["apply_target"] = self._apply_target
        cfg = load_config()
        cfg["apply_target"] = self._apply_target
        save_config(cfg)
        self._sync_target_controls()

    def _open_crop(self, path, target="desktop"):
        if not path or not Path(path).is_file():
            self._toast("Choose a wallpaper first")
            return
        if self._crop_window is not None:
            self._crop_window.present()
            return
        self._crop_target = target
        saved_crop = load_crop(path, target)
        # load_crop returns a plain dict or None. The old Rust-style
        # saved_crop.clone().unwrap_or(...) and saved_crop.is_none() calls
        # raised AttributeError, so the crop editor never opened at all.
        crop = dict(saved_crop) if saved_crop is not None else dict(DEFAULT_CROP)
        # Open on the framing that target already uses: cropping the lock
        # screen must not inherit the desktop's mode, and vice versa.
        saved_mode = (
            self._lock_convert_mode if target == "lock" else self._convert_mode
        )
        # No explicit crop saved for this image yet: open on Whole artwork so
        # the user sees the full picture immediately. An explicit saved crop
        # keeps its framing; a previously chosen Whole artwork mode stays on.
        whole = saved_crop is None or saved_mode == "smart"
        fill_mode = self._lock_fill_mode if target == "lock" else self._fill_mode
        self._crop_window = WallpaperCropWindow(
            self, path, crop, self._screen_size,
            self._on_crop_applied, self._on_restore_original,
            whole=whole, target=target, fill_mode=fill_mode,
        )
        self._crop_window.connect("close-request", self._on_crop_window_closed)
        self._crop_window.present()

    def _set_convert_mode(self, mode):
        """Select a conversion in the row (which refreshes the preview)."""
        for index, (_name, value) in enumerate(CONVERT_MODES):
            if value == mode:
                if self.convert_row.get_selected() != index:
                    self._syncing_target = True
                    try:
                        self.convert_row.set_selected(index)
                    finally:
                        self._syncing_target = False
                break
        self._convert_mode = mode
        if self._apply_target == "both":
            self._lock_convert_mode = mode
        self._sync_fill_row()

    def _sync_fill_row(self):
        """Fit mode applies to Original; Whole artwork always fits every edge."""
        _fill, mode = self._target_modes()
        target_name = {
            "desktop": "desktop",
            "lock": "lock screen",
            "both": "desktop and lock screen",
        }.get(self._apply_target, "desktop")
        self.fill_row.set_sensitive(mode != "smart")
        if mode == "original":
            subtitle = (
                "How Plasma places the untouched original on the "
                f"{target_name}: Fit, Fill, Stretch, Center or Tile"
            )
        elif mode == "smart":
            subtitle = (
                f"Whole artwork on the {target_name} always shows every edge: "
                "the image is edge-extended to fit, never cropped. "
                "Choose Original or Cropped to use other Fit modes."
            )
        else:
            subtitle = (
                "Cropped frames are already screen-sized; Fit mode applies to "
                f"Original on the {target_name}"
            )
        self.fill_row.set_subtitle(subtitle)

    def _on_crop_window_closed(self, *_args):
        self._crop_window = None
        return False

    def _on_crop_applied(self, crop):
        """Save the chosen framing for the target the editor was opened for
        and apply it there. The other target keeps its own framing even when
        both use the same source image."""
        if not self._selected_path:
            return
        target = self._crop_target
        if crop is None:
            # Whole artwork ignores a saved framing; keeping it means switching
            # back to Crop & position restores the crop the user positioned.
            mode = "smart"
        else:
            mode = "crop"
            if not save_crop(self._selected_path, crop, target):
                self._toast("The crop could not be saved")
                return
        if target == "lock":
            self._lock_convert_mode = mode
            # Apply the lock screen with the mode the crop editor was used
            # in, not whatever the desktop's row happened to say.
            self._on_lock_clicked(None, mode)
            self._update_preview(self._selected_path, "lock")
        else:
            self._set_convert_mode(mode)
            self._on_apply_clicked(None)
            self._update_preview(self._selected_path, "desktop")

    def _on_restore_original(self):
        """Apply the source exactly as uploaded to the target that was
        tapped: no crop and no conversion, and only that target changes."""
        if not self._selected_path:
            return
        target = self._crop_target
        if not clear_crop(self._selected_path, target):
            self._toast("The saved crop could not be cleared")
            return
        if target == "lock":
            self._lock_convert_mode = "original"
            self._on_lock_clicked(None, "original")
            self._update_preview(self._selected_path, "lock")
        else:
            self._set_convert_mode("original")
            self._on_apply_clicked(None)
            self._update_preview(self._selected_path, "desktop")

    def _select_card(self, card):
        if self._crop_window is not None:
            self._crop_window.close()
        for c in self._cards:
            c.set_selected(c is card)
        self._selected_path = str(card.image_path)
        self.selected_label.set_text(card.image_path.name)
        self._update_preview(card.image_path, self._preview_target_for())

    def _update_preview(self, image_path, target="desktop"):
        """Render the converted frame for the preview, not the raw square image.
        The generation check discards a slow render whose selection is stale."""
        self._preview_generation += 1
        generation = self._preview_generation
        self._preview_target = self._preview_target_for() if target is None else (
            "lock" if target == "lock" else "desktop"
        )
        if self._preview_target == "lock":
            mode = self._lock_convert_mode
            fill = self._lock_fill_mode
        else:
            mode = self._convert_mode
            fill = self._fill_mode
        source = os.fspath(image_path)
        # Keep the preview in the same aspect ratio as the screen that will
        # receive the final wallpaper (ultrawide panels are not 16:9).
        screen_width, screen_height = self._screen_size
        preview_width = 1920
        preview_height = max(1, round(preview_width * screen_height / screen_width))
        self._preview_w, self._preview_h = preview_width, preview_height

        def worker():
            try:
                prepared = (
                    source if mode == "original"
                    else str(prepare_wallpaper(
                        source, mode, (preview_width, preview_height),
                        None, self._preview_target, fill_mode=fill,
                    ))
                )
            except (ValueError, OSError) as exc:
                print(f"[raptor-wallpaper] preview failed: {exc}", file=sys.stderr)
                prepared = source
            GLib.idle_add(self._set_preview, generation, prepared)

        threading.Thread(target=worker, daemon=True).start()

    def _set_preview(self, generation, path):
        if generation != self._preview_generation:
            return False
        # Load at the prepared image's own dimensions so the preview is never
        # rescaled into a mismatched (e.g. 1400x900) box and shown distorted,
        # cropped or soft. 1920 wide at the screen's aspect keeps it sharp.
        load_picture_async(self.preview, path, self._preview_w, self._preview_h)
        return False

    def _on_convert_mode_changed(self, row, _param):
        if self._syncing_target:
            return
        index = row.get_selected()
        if 0 <= index < len(CONVERT_MODES):
            mode = CONVERT_MODES[index][1]
            fill = self._target_modes()[0]
            self._set_target_modes(fill, mode)
            self._sync_fill_row()
            if self._selected_path and Path(self._selected_path).is_file():
                self._update_preview(
                    self._selected_path, self._preview_target_for()
                )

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
        if self._syncing_target:
            return
        idx = row.get_selected()
        if 0 <= idx < len(FILL_MODES):
            fill = FILL_MODES[idx][1]
            convert = self._target_modes()[1]
            self._set_target_modes(fill, convert)
            self._sync_fill_row()
            if self._selected_path and Path(self._selected_path).is_file():
                self._update_preview(
                    self._selected_path, self._preview_target_for()
                )

    def _on_apply_clicked(self, _btn):
        if not self._selected_path or not Path(self._selected_path).exists():
            self._toast("Select a wallpaper first")
            return
        if self._apply_target == "lock":
            self._on_lock_clicked(None)
            return

        selected_path = self._selected_path
        target = self._apply_target
        desktop_fill, desktop_convert = self._fill_mode, self._convert_mode
        lock_fill, lock_convert = self._lock_fill_mode, self._lock_convert_mode
        screen = self._screen_size
        self.apply_btn.set_sensitive(False)
        self.lock_btn.set_sensitive(False)
        self.spinner.start()

        def worker():
            messages = []
            all_ok = True
            if target in ("desktop", "both"):
                ok, msg = apply_wallpaper(
                    selected_path, desktop_fill, desktop_convert, screen
                )
                if ok and not remember_applied(
                    selected_path, desktop_fill, desktop_convert, target="desktop"
                ):
                    msg += " (settings could not be saved)"
                all_ok = all_ok and ok
                messages.append(msg)
            if target in ("lock", "both"):
                ok, msg = apply_lockscreen_wallpaper(
                    selected_path, lock_fill, lock_convert, screen
                )
                if ok and not remember_applied(
                    selected_path, lock_fill, lock_convert, target="lock"
                ):
                    msg += " (settings could not be saved)"
                all_ok = all_ok and ok
                messages.append(msg)
            summary = "; ".join(dict.fromkeys(m for m in messages if m))
            GLib.idle_add(self._on_apply_done, all_ok, summary)

        threading.Thread(target=worker, daemon=True).start()

    def _on_apply_done(self, ok, msg):
        self.spinner.stop()
        self.apply_btn.set_sensitive(True)
        self.lock_btn.set_sensitive(True)
        if ok:
            self._cfg = load_config()
            self._refresh_current()
        self._toast(msg)

    def _on_lock_clicked(self, _btn, convert_mode=None):
        if not self._selected_path or not Path(self._selected_path).is_file():
            self._toast("Select an existing wallpaper first")
            return
        selected_path = self._selected_path
        self.apply_btn.set_sensitive(False)
        self.lock_btn.set_sensitive(False)
        self.spinner.start()
        # The lock screen keeps its own fill and conversion modes. The rows
        # edit these modes when "Apply to" is set to Lock screen or Both.
        fill_mode = self._lock_fill_mode
        if convert_mode is None:
            convert_mode = self._lock_convert_mode
        screen = self._screen_size

        def worker():
            ok, msg = apply_lockscreen_wallpaper(
                selected_path, fill_mode, convert_mode, screen
            )
            # Keep the source even for a lock-screen-only apply: the next
            # launch needs it to rebuild that image, and it is the selection
            # the window should show.
            if ok and not remember_applied(
                selected_path, fill_mode, convert_mode, target="lock"
            ):
                msg += " (settings could not be saved)"
            GLib.idle_add(self._on_lock_done, ok, msg)

        threading.Thread(target=worker, daemon=True).start()

    def _on_lock_done(self, ok, msg):
        self.spinner.stop()
        self.apply_btn.set_sensitive(True)
        self.lock_btn.set_sensitive(True)
        if ok:
            self._cfg = load_config()
            self._refresh_current()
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
    # last-used fit mode (or the one passed) and exits, no window opens.
    # This is what makes "right-click an image → set as wallpaper" work the
    # way it does in Windows Explorer.
    if len(sys.argv) >= 3 and sys.argv[1] == "--apply":
        image_path = os.path.abspath(sys.argv[2])
        cfg = load_config()
        fill_mode = _parse_fill_mode_arg(sys.argv, cfg.get("fill_mode", DEFAULT_FILL_MODE))
        convert_mode = cfg.get("convert_mode", DEFAULT_CONVERT_MODE)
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
        fill_mode = cfg.get("fill_mode", DEFAULT_FILL_MODE)
        convert_mode = cfg.get("convert_mode", DEFAULT_CONVERT_MODE)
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
# Keep GTK off the portal file chooser, like the other Raptor launchers.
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
    if command -v notify-send >/dev/null 2>&1 && [[ "${RAPTOR_WALLPAPER_BLOCK_ON_ERROR:-0}" != "1" ]]; then
        notify-send --app-name="Raptor OS" --urgency=critical "Raptor Wallpaper could not start" "${summary:-Exit code $status. Full log: $log}"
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
Comment=Browse and apply wallpapers, Raptor OS originals or your own images, converted for your screen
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
# Same visual language as raptor-cortex.svg, purple radial badge, dashed ring,
# cardinal ticks, with a mountains-and-sun picture glyph in the centre so the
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

# ── Desktop right-click opens Raptor Wallpaper ────────────────────────────────
# Plasma's desktop menu uses the containment's internal "configure"
# action for "Desktop and Wallpaper". The installed QML is patched to run the
# Raptor picker instead; nothing else in the containment is touched, and a
# missing or changed file leaves the stock action alone.
raptor_plasma_menu=""
while IFS= read -r raptor_qml; do
    [ -n "$raptor_qml" ] || continue
    if grep -Fq 'raptorOpenWallpaper' "$raptor_qml"; then
        raptor_plasma_menu="$raptor_qml"
        continue
    fi
    grep -Fq 'configureRequested(Plasmoid)' "$raptor_qml" || continue
    if python3 - "$raptor_qml" <<'PYEOF'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
pattern = r"onTriggered:\s*Plasmoid\.containment\.configureRequested\(Plasmoid\)"
if not re.search(pattern, text):
    sys.exit(1)
# Insert the executable runner import after the complete plasmoid import
# line. Matching the bare module name would split "import ...plasmoid 2.0"
# and leave a dangling "2.0" on the new line, which is invalid QML.
import_line = "import org.kde.plasma.plasma5support as Plasma5Support"
if import_line not in text:
    match = re.search(
        r"^import\s+org\.kde\.plasma\.plasmoid(?:\s+[0-9.]+)?\s*$",
        text, re.MULTILINE,
    )
    if not match:
        sys.exit(1)
    text = text[:match.end()] + "\n" + import_line + text[match.end():]
runner = """
    // Raptor: the desktop's wallpaper action opens the Raptor picker, which
    // prepares the whole artwork for this screen first.
    Plasma5Support.DataSource {
        id: raptorWallpaperRunner
        engine: "executable"
        connectedSources: []
        onNewData: (sourceName, data) => {
            disconnectSource(sourceName)
        }
        function exec(command) {
            if (command) {
                connectSource(command)
            }
        }
    }

    function raptorOpenWallpaper() {
        raptorWallpaperRunner.exec("/usr/bin/raptor-wallpaper-launch")
    }
"""
if "id: root\n" not in text or "raptorOpenWallpaper" in text:
    sys.exit(1)
text = text.replace("id: root\n", "id: root\n" + runner, 1)
text = re.sub(pattern, "onTriggered: root.raptorOpenWallpaper()", text, count=1)
# Rename the stock action so the right-click menu shows Raptor Wallpaper.
text = re.sub(
    r'(id:\s*configAction\b[^}]*?\btext:\s*)(?:i18n|i18nc)\([^\n]*\)',
    r'\1i18n("Raptor Wallpaper")', text, count=1, flags=re.S,
)
text = re.sub(
    r'(id:\s*configAction\b[^}]*?\bicon\.name:\s*)"[^"]*"',
    r'\1"raptor-wallpaper"', text, count=1, flags=re.S,
)
temporary = path.with_name(path.name + ".raptor-tmp")
temporary.write_text(text, encoding="utf-8")
temporary.replace(path)
PYEOF
    then
        raptor_plasma_menu="$raptor_qml"
    fi
done < <(find /usr/share/plasma/plasmoids /usr/share/plasma/containments -path '*/contents/ui/main.qml' -type f 2>/dev/null)
if [ -n "$raptor_plasma_menu" ]; then
    echo "Raptor Wallpaper: desktop right-click Wallpaper action opens the Raptor picker"
else
    echo "Raptor Wallpaper: Plasma desktop action not found; leaving the stock action" >&2
fi

# Xfce's desktop menu runs xfdesktop-settings, found through PATH (with a
# compiled-in fallback). Keep the real binary and put a wrapper in its place,
# so the desktop's "Desktop Settings" action opens Raptor Wallpaper. The
# Settings Manager's Desktop page passes --socket-id, and any other launcher
# keeps the stock dialog, so its Background/Menus/Icons tabs are not lost.
if [ -x /usr/bin/xfdesktop-settings ] && [ ! -e /usr/bin/xfdesktop-settings.raptor-real ]; then
    mv /usr/bin/xfdesktop-settings /usr/bin/xfdesktop-settings.raptor-real
fi
if [ -x /usr/bin/xfdesktop-settings.raptor-real ]; then
    cat <<'EOF' > /usr/bin/xfdesktop-settings
#!/bin/sh
# Raptor: the desktop's "Desktop Settings" action opens the Raptor picker.
# Settings Manager (with --socket-id, or launched from xfce4-settings-manager)
# keeps the stock Desktop dialog so its Background/Menus/Icons tabs still work.
case " $* " in
    *" --socket-id "*)
        exec /usr/bin/xfdesktop-settings.raptor-real "$@"
        ;;
esac
parent="$(cat "/proc/$PPID/comm" 2>/dev/null)"
case "$parent" in
    xfdesktop)
        exec /usr/bin/raptor-wallpaper-launch
        ;;
esac
exec /usr/bin/xfdesktop-settings.raptor-real "$@"
EOF
    chmod 0755 /usr/bin/xfdesktop-settings
    echo "Raptor Wallpaper: Xfce Desktop Settings opens the Raptor picker"
fi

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
# The wallpaper bundle is only useful with all ten photographs in it.
for raptor_wallpaper in \
    raptor-desert-road.jpg \
    raptor-coast-sunset.jpg \
    raptor-forest-light.jpg \
    raptor-city-skyline.jpg \
    raptor-mountain-lake.jpg \
    raptor-valley-sunrise.jpg \
    raptor-meadow-trees.jpg \
    raptor-forest-road.jpg \
    raptor-misty-woods.jpg \
    raptor-waterfall.jpg; do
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
