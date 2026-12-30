#!/usr/bin/env python3
"""Raptor OS backup helper.

This command is shared by the Update Manager GUI and the update helper. It
keeps all backup state in plain files and uses the native rpm-ostree/ostree
deployment model for system images. No backup directory is created until an
explicit backup action starts, and every category is disabled by default.
"""

import argparse
import contextlib
import datetime
import fcntl
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path, PurePosixPath

FORMAT_VERSION = 1
CHECKSUM_RE = re.compile(r"^[0-9a-f]{64}$")
MAX_MANIFEST_BYTES = 64 * 1024 * 1024
DEFAULT_RETENTION = 3
MAX_RETENTION = 50
SYSTEM_MIN_FREE_DEFAULT = 512 * 1024 * 1024
USER_MIN_FREE_DEFAULT = 64 * 1024 * 1024

SYSTEM_ROOT = Path(os.environ.get("RAPTOR_BACKUP_SYSTEM_ROOT", "/var/lib/raptor"))
SYSTEM_CONFIG_FILE = Path(
    os.environ.get("RAPTOR_BACKUP_SYSTEM_CONFIG", str(SYSTEM_ROOT / "backup-config.json"))
)
DEFAULT_SYSTEM_DEST = SYSTEM_ROOT / "backups" / "system-images"
STATE_HOME = Path(
    os.environ.get("XDG_STATE_HOME") or str(Path.home() / ".local" / "state")
)
SETTINGS_FILE = Path(
    os.environ.get(
        "RAPTOR_BACKUP_SETTINGS_FILE", str(STATE_HOME / "raptor-update" / "settings.json")
    )
)
USER_BACKUP_ROOT = Path(
    os.environ.get("RAPTOR_BACKUP_USER_ROOT") or str(Path.home() / "Raptor-Backups")
)
CACHE_HOME = Path(
    os.environ.get("XDG_CACHE_HOME") or str(Path.home() / ".cache")
)
STATUS_CACHE_FILE = Path(
    os.environ.get(
        "RAPTOR_BACKUP_STATUS_CACHE", str(CACHE_HOME / "raptor" / "backup-status-cache.json")
    )
)
SYSTEM_STATUS_CACHE_FILE = Path(
    os.environ.get(
        "RAPTOR_BACKUP_SYSTEM_STATUS_CACHE",
        str(CACHE_HOME / "raptor" / "backup-system-status-cache.json"),
    )
)
RPM_OSTREE_BIN = os.environ.get("RAPTOR_RPM_OSTREE_BIN", "rpm-ostree")
OSTREE_BIN = os.environ.get("RAPTOR_OSTREE_BIN", "ostree")

USER_SETTINGS_DEFAULTS = {
    "show_whats_new_on_boot": True,
    "backup_steam_games_enabled": False,
    "backup_steam_games_destination": "",
    "backup_steam_config_enabled": False,
    "backup_steam_config_destination": "",
    "backup_apps_enabled": False,
    "backup_apps_destination": "",
    "backup_steam_selected_games": [],
    "backup_steam_selected_libraries": [],
    "backup_apps_selected": [],
}

USER_PERMISSION_KEYS = {
    "steam_games": "backup_steam_games_enabled",
    "steam_config": "backup_steam_config_enabled",
    "apps": "backup_apps_enabled",
}

USER_DESTINATION_KEYS = {
    "steam_games": "backup_steam_games_destination",
    "steam_config": "backup_steam_config_destination",
    "apps": "backup_apps_destination",
}

STEAM_CACHE_NAMES = {
    "cache",
    "Cache",
    "htmlcache",
    "overlaycache",
    "shader_cache",
    "ShaderCache",
    "GLCache",
    "VkCache",
    "gpucache",
    "GPUCache",
    "CrashReports",
    "crashpad",
    "dumps",
    "logs",
    "tmp",
}

FIREFOX_EXCLUDES = {
    "cache",
    "cache2",
    "startupCache",
    "minidumps",
    "crashes",
    "saved-telemetry-pings",
    "shader-cache",
    "tmp",
}

CHROMIUM_EXCLUDES = {
    "Cache",
    "Code Cache",
    "GPUCache",
    "GrShaderCache",
    "GraphiteDawnCache",
    "DawnCache",
    "DawnGraphiteCache",
    "ShaderCache",
    "Crashpad",
    "component_crx_cache",
    "extensions_crx_cache",
    "Safe Browsing",
    "segmentation_platform",
}

# Directory names skipped for automatically discovered application rules.
# Caches, crash dumps, logs and temporary files are regenerable and can be
# very large, so they are never copied into an application backup.
APP_CACHE_EXCLUDES = {
    "Cache",
    "cache",
    "cache2",
    "CachedData",
    "Code Cache",
    "GPUCache",
    "GrShaderCache",
    "GraphiteDawnCache",
    "DawnCache",
    "ShaderCache",
    "shader_cache",
    "Crashpad",
    "crashpad",
    "Crash Reports",
    "minidumps",
    "crashes",
    "logs",
    "log",
    "tmp",
    "temp",
    "Trash",
}

# Game stores keep tens of thousands of files and many gigabytes in their
# data folders. They are backed up by the dedicated Steam game/saves rules,
# never by the generic application-data scan.
APP_GAME_DATA_NAMES = {
    "steam",
    "steamapps",
    "compatdata",
    "shadercache",
    "drive_c",
    "umu",
    "bottles",
}

# Directory names skipped by the bounded application-size scan. These are
# caches, repositories and game runtimes that are never useful application
# backup data (or are already excluded from real backup rules).
APP_SCAN_SKIP_NAMES = {
    "cache",
    "cache2",
    "caches",
    "code cache",
    "gpucache",
    "grshadercache",
    "graphitedawncache",
    "dawncache",
    "dawncachegraphite",
    "shadercache",
    "crashpad",
    "crashdumps",
    "minidumps",
    "logs",
    "log",
    "tmp",
    "temp",
    "trash",
    "node_modules",
    ".git",
    "__pycache__",
    "venv",
    ".venv",
    "steamapps",
    "compatdata",
    "drive_c",
}

DESKTOP_ENTRY_DIRS = (
    (".local/share/applications", False),
    ("/usr/local/share/applications", False),
    ("/usr/share/applications", False),
    ("/var/lib/flatpak/exports/share/applications", True),
    (".local/share/flatpak/exports/share/applications", True),
)

APP_RULES = [
    {
        "id": "raptor-cortex",
        "name": "Raptor Cortex",
        "description": "Cortex settings, power mode and game profiles",
        "paths": [
            ".config/raptor-cortex-settings.json",
            ".config/raptor-cortex-mode",
            ".config/raptor-cortex-games.json",
        ],
        "excludes": set(),
    },
    {
        "id": "raptor-music",
        "name": "Raptor Music",
        "description": "Music library, playlists and catalog data",
        "paths": [".local/share/raptor-music"],
        "excludes": set(),
    },
    {
        "id": "raptor-tasks",
        "name": "Raptor Tasks",
        "description": "Tasks and task settings",
        "paths": [".config/raptor-tasks.json"],
        "excludes": set(),
    },
    {
        "id": "raptor-wallpaper",
        "name": "Raptor Wallpaper",
        "description": "Wallpaper settings and applied wallpaper copies",
        "paths": [".config/raptor-wallpaper.json", ".local/share/raptor-wallpaper"],
        "excludes": set(),
    },
    {
        "id": "raptor-update",
        "name": "Raptor Update Manager",
        "description": "Update history and Update Manager preferences",
        "paths": [".local/state/raptor-update"],
        "excludes": set(),
    },
    {
        "id": "firefox",
        "name": "Firefox profiles",
        "description": "Bookmarks, passwords, extensions and profile settings (no caches)",
        "paths": [".mozilla/firefox"],
        "excludes": FIREFOX_EXCLUDES,
    },
    {
        "id": "chromium-browsers",
        "name": "Chromium browser profiles",
        "description": "Chromium, Chrome and Brave profile data (no caches)",
        "paths": [".config/chromium", ".config/google-chrome", ".config/BraveSoftware"],
        "excludes": CHROMIUM_EXCLUDES,
    },
]


class BackupError(Exception):
    """A safe, user-facing backup failure."""


class BackupCancelled(Exception):
    """Raised when the user cancels an operation."""


def _log(message):
    print(message, flush=True)


def _utc_now():
    return datetime.datetime.now(datetime.UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def _fmt_bytes(size):
    value = float(max(0, int(size)))
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if value < 1024 or unit == "TiB":
            if unit == "B":
                return f"{int(value)} B"
            return f"{value:.1f} {unit}"
        value /= 1024
    return f"{value:.1f} TiB"


def _parse_bool(value, option):
    text = str(value).strip().lower()
    if text in ("1", "true", "yes", "on", "enabled"):
        return True
    if text in ("0", "false", "no", "off", "disabled"):
        return False
    raise BackupError(f"{option} must be on/off (true/false).")


def _safe_rel(value):
    """Return a safe relative POSIX path or raise BackupError."""
    if not isinstance(value, str) or not value.strip():
        raise BackupError("A backup contains an empty file path.")
    candidate = PurePosixPath(value)
    if candidate.is_absolute() or ".." in candidate.parts:
        raise BackupError(f"Unsafe path in backup record: {value!r}.")
    parts = [part for part in candidate.parts if part not in ("", ".")]
    if not parts:
        raise BackupError(f"Unsafe path in backup record: {value!r}.")
    return PurePosixPath(*parts).as_posix()


def _fsync_dir(path):
    try:
        fd = os.open(str(path), os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    except OSError:
        pass


def _atomic_write_json(path, payload, mode=0o644):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.parent / f".{path.name}.{os.getpid()}.{uuid.uuid4().hex}.tmp"
    try:
        descriptor = os.open(str(temporary), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, indent=2, sort_keys=True)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(str(temporary), mode)
        os.replace(str(temporary), str(path))
        _fsync_dir(path.parent)
    finally:
        try:
            if temporary.exists():
                temporary.unlink()
        except OSError:
            pass


@contextlib.contextmanager
def _locked_file(path):
    """Hold an exclusive advisory lock beside a state file across processes."""
    path = Path(path)
    lock_path = path.with_name(f".{path.name}.lock")
    descriptor = None
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        descriptor = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(descriptor, fcntl.LOCK_EX)
    except OSError as exc:
        if descriptor is not None:
            os.close(descriptor)
        raise BackupError(f"Cannot lock {path.name}: {exc}.") from exc
    try:
        yield
    finally:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_UN)
        finally:
            os.close(descriptor)


def _manifest_signature(payload):
    body = {key: value for key, value in payload.items() if key != "integrity"}
    encoded = json.dumps(body, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def _write_manifest(directory, payload):
    document = dict(payload)
    document["integrity"] = _manifest_signature(document)
    manifest_path = Path(directory) / "manifest.json"
    _atomic_write_json(manifest_path, document, mode=0o644)
    _write_manifest_summary(directory, document, manifest_path)
    return document


def _write_manifest_summary(directory, document, manifest_path):
    """Save small status metadata beside the manifest.

    Status and delete only need top-level fields, never the file list. The
    sidecar is trusted only while manifest.json keeps the same size and mtime.
    """
    try:
        info = manifest_path.stat()
        metadata = {key: value for key, value in document.items() if key != "files"}
        metadata["has_files"] = bool(document.get("files"))
        _atomic_write_json(
            Path(directory) / "summary.json",
            {
                "summary_version": 1,
                "manifest_size": info.st_size,
                "manifest_mtime_ns": info.st_mtime_ns,
                "manifest": metadata,
            },
            mode=0o644,
        )
    except (OSError, TypeError, ValueError):
        pass


def _manifest_from_summary(entry, manifest_stat):
    try:
        with open(Path(entry) / "summary.json", encoding="utf-8") as handle:
            summary = json.load(handle)
    except (OSError, ValueError, TypeError):
        return None
    if not isinstance(summary, dict) or summary.get("summary_version") != 1:
        return None
    if summary.get("manifest_size") != manifest_stat.st_size:
        return None
    if summary.get("manifest_mtime_ns") != manifest_stat.st_mtime_ns:
        return None
    payload = summary.get("manifest")
    if not isinstance(payload, dict):
        return None
    payload = dict(payload)
    payload["files"] = [{"path": "."}] if payload.pop("has_files", False) else []
    return payload


def _read_manifest_metadata(directory):
    """Read only the top-level manifest fields for status and delete.

    The file list of a large Steam backup can be tens of megabytes. Reading
    and parsing it made the live Storage page time out before its cache was
    saved, so every poll hung again. This reader uses summary.json when it
    matches manifest.json, and otherwise replaces the top-level "files"
    array with one placeholder entry before parsing. Restores keep using
    _read_manifest, which validates every file and the integrity signature.
    """
    entry = Path(directory)
    manifest_path = entry / "manifest.json"
    if not manifest_path.is_file():
        return None, "missing manifest.json"
    used_summary = False
    try:
        info = manifest_path.stat()
        if info.st_size > MAX_MANIFEST_BYTES:
            return None, "manifest.json is too large"
        payload = _manifest_from_summary(entry, info)
        if payload is not None:
            used_summary = True
        if payload is None:
            with open(manifest_path, encoding="utf-8") as handle:
                text = handle.read()
            marker = '\n  "files": ['
            index = text.find(marker)
            array_start = index + len('\n  "files": ')
            if index >= 0 and array_start < len(text):
                if text.startswith("[]", array_start):
                    replacement = "[]"
                    end = array_start + 2
                else:
                    close = text.find("\n  ]", array_start)
                    if close < 0:
                        return None, "manifest.json cannot be read: bad file list"
                    replacement = '[{"path": "."}]'
                    end = close + len("\n  ]")
                text = text[:index] + '\n  "files": ' + replacement + text[end:]
            payload = json.loads(text)
    except (OSError, ValueError, TypeError) as exc:
        return None, f"manifest.json cannot be read: {exc}"
    if not isinstance(payload, dict):
        return None, "manifest.json is not a JSON object"
    if payload.get("format") != FORMAT_VERSION:
        return None, "unsupported backup format"
    if payload.get("status") != "complete":
        return None, "backup is not marked complete"
    integrity = payload.get("integrity")
    if not isinstance(integrity, str) or len(integrity) != 64:
        return None, "missing manifest integrity value"
    if not used_summary:
        # Existing large backups have no sidecar yet. Save one now so later
        # status polls do not read and slice the same huge manifest again.
        _write_manifest_summary(entry, payload, manifest_path)
    return payload, None


def _read_manifest(directory):
    manifest_path = Path(directory) / "manifest.json"
    if not manifest_path.is_file():
        return None, "missing manifest.json"
    try:
        if manifest_path.stat().st_size > MAX_MANIFEST_BYTES:
            return None, "manifest.json is too large"
        with open(manifest_path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError, TypeError) as exc:
        return None, f"manifest.json cannot be read: {exc}"
    if not isinstance(data, dict):
        return None, "manifest.json is not a JSON object"
    if data.get("format") != FORMAT_VERSION:
        return None, "unsupported backup format"
    if data.get("status") != "complete":
        return None, "backup is not marked complete"
    integrity = data.get("integrity")
    if not isinstance(integrity, str) or len(integrity) != 64:
        return None, "missing manifest integrity value"
    if _manifest_signature(data) != integrity:
        return None, "manifest integrity check failed"
    return data, None


def _sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while True:
            chunk = handle.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def _nearest_existing(path):
    path = Path(path)
    try:
        if path.exists():
            return path
    except OSError:
        pass
    current = path
    while current != current.parent:
        current = current.parent
        try:
            if current.exists():
                return current
        except OSError:
            continue
    return Path("/")


def _min_free_bytes(system=False):
    override = os.environ.get("RAPTOR_BACKUP_MIN_FREE_BYTES")
    if override:
        try:
            return max(0, int(override))
        except ValueError:
            pass
    return SYSTEM_MIN_FREE_DEFAULT if system else USER_MIN_FREE_DEFAULT


def _check_destination_ready(destination, required_bytes=0, system=False, check_ostree=False,
                             must_exist=False):
    destination = Path(destination)
    if not destination.is_absolute():
        raise BackupError("Backup destination must be an absolute path.")
    if must_exist and not destination.is_dir():
        raise BackupError(
            f"Backup destination is unavailable: {destination} "
            f"{'is not a directory' if destination.exists() else 'does not exist'}. "
            "Reconnect the drive or choose another destination."
        )
    probe = _nearest_existing(destination)
    if not probe.is_dir():
        raise BackupError(f"Backup destination is not usable: {probe} is not a directory.")
    if not os.access(str(probe), os.W_OK | os.X_OK):
        raise BackupError(f"Backup destination is not writable: {probe}.")
    try:
        available = shutil.disk_usage(str(probe)).free
    except OSError as exc:
        raise BackupError(f"Cannot check free space for {probe}: {exc}.") from exc
    reserve = _min_free_bytes(system=system)
    needed = max(0, int(required_bytes)) + reserve
    if available < needed:
        raise BackupError(
            f"Not enough free space at {probe}: need {_fmt_bytes(needed)} "
            f"({_fmt_bytes(max(0, int(required_bytes)))} for this backup plus "
            f"{_fmt_bytes(reserve)} free margin), only {_fmt_bytes(available)} available. "
            "Backup cancelled safely."
        )
    if check_ostree:
        ostree_root = Path("/sysroot")
        probe_ostree = ostree_root if ostree_root.exists() else Path("/")
        try:
            ostree_free = shutil.disk_usage(str(probe_ostree)).free
        except OSError as exc:
            raise BackupError(f"Cannot check system image storage free space: {exc}.") from exc
        if ostree_free < reserve:
            raise BackupError(
                f"Not enough free space in system image storage: need {_fmt_bytes(reserve)} "
                f"free, only {_fmt_bytes(ostree_free)} available. Backup cancelled safely."
            )
    return available


def _resolve_destination(value, default_dir):
    raw = (value or "").strip()
    if not raw:
        return Path(default_dir)
    candidate = Path(os.path.expanduser(os.path.expandvars(raw)))
    if not candidate.is_absolute():
        raise BackupError("Backup destination must be an absolute path (or start with ~).")
    return candidate


def _staging_directory(destination, label, mode=0o700, create_destination=True):
    destination = Path(destination)
    if create_destination:
        try:
            destination.mkdir(parents=True, exist_ok=True)
            if mode == 0o755:
                os.chmod(str(destination), 0o755)
        except OSError as exc:
            raise BackupError(f"Cannot create backup destination {destination}: {exc}.") from exc
    elif not destination.is_dir():
        raise BackupError(
            f"Backup destination is unavailable: {destination}. "
            "Reconnect the drive or choose another destination."
        )
    if not destination.is_dir():
        raise BackupError(f"Backup destination is not a directory: {destination}.")
    try:
        staging = Path(tempfile.mkdtemp(prefix=f".partial-{label}-", dir=str(destination)))
        os.chmod(str(staging), mode)
        return staging
    except OSError as exc:
        raise BackupError(f"Cannot create a temporary backup folder in {destination}: {exc}.") from exc


def _publish_backup_dir(staging, final_dir):
    """Atomically replace an existing backup with a validated staging copy."""
    staging = Path(staging)
    final_dir = Path(final_dir)
    old_dir = None
    if final_dir.exists():
        old_dir = final_dir.parent / f".old-{final_dir.name}-{os.getpid()}-{uuid.uuid4().hex[:8]}"
        try:
            os.replace(str(final_dir), str(old_dir))
        except OSError as exc:
            raise BackupError(f"Cannot replace old backup {final_dir.name}: {exc}.") from exc
    try:
        os.replace(str(staging), str(final_dir))
        _fsync_dir(final_dir.parent)
    except OSError as exc:
        if old_dir is not None and old_dir.exists() and not final_dir.exists():
            try:
                os.replace(str(old_dir), str(final_dir))
            except OSError:
                pass
        raise BackupError(f"Cannot save backup folder {final_dir.name}: {exc}.") from exc
    if old_dir is not None and old_dir.exists():
        _fast_delete_path(old_dir, final_dir.parent)


# ── User settings ────────────────────────────────────────────────────────────

def _read_user_settings():
    settings = dict(USER_SETTINGS_DEFAULTS)
    settings["backup_steam_selected_games"] = []
    settings["backup_steam_selected_libraries"] = []
    settings["backup_apps_selected"] = []
    try:
        with open(SETTINGS_FILE, encoding="utf-8") as handle:
            data = json.load(handle)
        if not isinstance(data, dict):
            return settings
    except (OSError, ValueError, TypeError):
        return settings
    settings["show_whats_new_on_boot"] = bool(data.get("show_whats_new_on_boot", True))
    for key in ("backup_steam_games_enabled", "backup_steam_config_enabled", "backup_apps_enabled"):
        settings[key] = bool(data.get(key, False))
    for key in (
        "backup_steam_games_destination",
        "backup_steam_config_destination",
        "backup_apps_destination",
    ):
        value = data.get(key)
        settings[key] = value.strip() if isinstance(value, str) else ""
    for key in ("backup_steam_selected_games", "backup_steam_selected_libraries", "backup_apps_selected"):
        value = data.get(key)
        if isinstance(value, list):
            settings[key] = [str(item) for item in value if isinstance(item, (str, int))]
    return settings


def _write_user_settings(updates):
    """Merge backup settings into settings.json and keep unrelated keys."""
    if not isinstance(updates, dict) or not updates:
        raise BackupError("No backup settings were supplied.")
    unknown = sorted(set(updates) - set(USER_SETTINGS_DEFAULTS))
    if unknown:
        raise BackupError(f"Unknown backup setting: {', '.join(unknown)}.")
    normalized = {}
    for key, value in updates.items():
        if key in USER_PERMISSION_KEYS.values() or key == "show_whats_new_on_boot":
            if not isinstance(value, bool):
                raise BackupError(f"{key} must be true or false.")
            normalized[key] = value
        elif key in USER_DESTINATION_KEYS.values():
            if not isinstance(value, str):
                raise BackupError(f"{key} must be a folder path.")
            normalized[key] = value.strip()
        else:
            if not isinstance(value, list) or any(
                not isinstance(item, (str, int)) for item in value
            ):
                raise BackupError(f"{key} must be a list of names or IDs.")
            normalized[key] = [str(item) for item in value]
    try:
        SETTINGS_FILE.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        with _locked_file(SETTINGS_FILE):
            data = {}
            try:
                with open(SETTINGS_FILE, encoding="utf-8") as handle:
                    loaded = json.load(handle)
                if isinstance(loaded, dict):
                    data = loaded
            except (OSError, ValueError, TypeError):
                data = {}
            data.update(normalized)
            temporary = SETTINGS_FILE.with_name(f"{SETTINGS_FILE.name}.tmp-{os.getpid()}")
            try:
                descriptor = os.open(
                    temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600
                )
                with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
                    json.dump(data, handle, indent=2)
                    handle.flush()
                    os.fsync(handle.fileno())
                os.replace(temporary, SETTINGS_FILE)
            finally:
                try:
                    if temporary.exists():
                        temporary.unlink()
                except OSError:
                    pass
            try:
                os.chmod(SETTINGS_FILE, 0o600)
            except OSError:
                pass
    except OSError as exc:
        raise BackupError(f"Cannot save backup settings: {exc}.") from exc
    return _read_user_settings()


def _steam_official_backup_dir():
    """Steam's own backup folder, the default the client's Restore dialog scans."""
    root = _steam_root()
    if root is not None:
        return Path(root) / "backups"
    return None


def _user_destination(settings, category):
    if category == "steam_games":
        default = _steam_official_backup_dir() or (USER_BACKUP_ROOT / "steam-games")
        return _resolve_destination(settings.get("backup_steam_games_destination"), default)
    if category == "steam_config":
        default = USER_BACKUP_ROOT / "steam-config"
        return _resolve_destination(settings.get("backup_steam_config_destination"), default)
    if category == "apps":
        default = USER_BACKUP_ROOT / "apps"
        return _resolve_destination(settings.get("backup_apps_destination"), default)
    raise BackupError(f"Unknown backup category: {category}")


def _category_destinations(settings, category):
    """Primary destination plus the older default folder when it has data.

    Steam game backups moved from ~/Raptor-Backups/steam-games to Steam's
    official backups folder. Existing backups in the old folder stay visible,
    restorable and deletable instead of disappearing after the upgrade.
    """
    primary = _user_destination(settings, category)
    destinations = [primary]
    if category == "steam_games":
        legacy = _resolve_destination("", USER_BACKUP_ROOT / "steam-games")
        if legacy != primary:
            try:
                if legacy.is_dir():
                    destinations.append(legacy)
            except OSError:
                pass
    return destinations


def _find_backup_entry(settings, category, backup_id):
    """Return (entry_path, destination) for a backup id in any known folder."""
    for destination in _category_destinations(settings, category):
        entry = _backup_entry(destination, backup_id)
        try:
            if entry.is_dir():
                return entry, destination
        except OSError:
            continue
    return None, None


def _require_user_category_enabled(settings, key, label):
    if not settings.get(key, False):
        raise BackupError(
            f"{label} are disabled. Enable them in Raptor Cortex > Storage or Update Manager > Backups first."
        )


# ── System image backup configuration ────────────────────────────────────────

def _load_system_config():
    config = {
        "enabled": False,
        "destination": str(DEFAULT_SYSTEM_DEST),
        "retention": DEFAULT_RETENTION,
    }
    try:
        with open(SYSTEM_CONFIG_FILE, encoding="utf-8") as handle:
            data = json.load(handle)
        if not isinstance(data, dict):
            return config
    except (OSError, ValueError, TypeError):
        return config
    config["enabled"] = bool(data.get("enabled", False))
    raw_dest = data.get("destination")
    if isinstance(raw_dest, str) and raw_dest.strip():
        candidate = Path(os.path.expanduser(os.path.expandvars(raw_dest.strip())))
        if candidate.is_absolute():
            config["destination"] = str(candidate)
    try:
        retention = int(data.get("retention", DEFAULT_RETENTION))
    except (TypeError, ValueError):
        retention = DEFAULT_RETENTION
    config["retention"] = max(0, min(MAX_RETENTION, retention))
    return config


def _can_write_system_state():
    return os.geteuid() == 0 or "RAPTOR_BACKUP_SYSTEM_ROOT" in os.environ


def _require_system_write():
    if not _can_write_system_state():
        raise BackupError(
            "Administrator permission is required for system image backups. "
            "Run this action through Raptor Update Manager."
        )


def _save_system_config(config):
    _require_system_write()
    destination = _resolve_destination(config.get("destination"), DEFAULT_SYSTEM_DEST)
    retention = int(config.get("retention", DEFAULT_RETENTION))
    if retention < 0 or retention > MAX_RETENTION:
        raise BackupError(f"Retention must be between 0 and {MAX_RETENTION} (0 keeps all backups).")
    cleaned = {
        "enabled": bool(config.get("enabled", False)),
        "destination": str(destination),
        "retention": retention,
    }
    _atomic_write_json(SYSTEM_CONFIG_FILE, cleaned, mode=0o644)
    return cleaned


# ── rpm-ostree deployment helpers ────────────────────────────────────────────

def _run_command(argv, timeout=60, check=False):
    try:
        result = subprocess.run(
            argv,
            capture_output=True,
            check=False,
            text=True,
            timeout=timeout,
        )
    except FileNotFoundError as exc:
        raise BackupError(f"Required command not found: {argv[0]}.") from exc
    except subprocess.TimeoutExpired as exc:
        raise BackupError(f"Command timed out: {' '.join(argv)}.") from exc
    if check and result.returncode != 0:
        detail = (result.stderr or result.stdout or "").strip()
        raise BackupError(f"{argv[0]} failed (exit {result.returncode}): {detail or 'no output'}")
    return result


def _image_ref(deployment):
    for key in ("container-image-reference", "origin", "container-image-reference-digest"):
        value = deployment.get(key)
        if isinstance(value, str) and value.strip():
            return value.strip()
    return ""


def _image_name(ref):
    text = (ref or "").strip()
    if not text:
        return ""
    text = re.sub(r"^(?:ostree-image-signed|ostree-unverified-image|ostree-unverified-registry):", "", text)
    text = re.sub(r"^(?:docker|registry)://", "", text)
    text = text.split("@", 1)[0]
    last = text.rsplit("/", 1)[-1]
    if ":" in last:
        last = last.rsplit(":", 1)[0]
    return last.lower()


def _load_deployment_cache():
    try:
        with open(SYSTEM_STATUS_CACHE_FILE, encoding="utf-8") as handle:
            cached = json.load(handle)
        if isinstance(cached, dict) and isinstance(cached.get("data"), dict):
            return cached["data"], float(cached.get("fetched_at") or 0.0)
    except (OSError, ValueError, TypeError):
        pass
    return None, 0.0


def _save_deployment_cache(data):
    try:
        SYSTEM_STATUS_CACHE_FILE.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        temporary = SYSTEM_STATUS_CACHE_FILE.with_name(
            f".{SYSTEM_STATUS_CACHE_FILE.name}.{os.getpid()}.tmp"
        )
        with open(temporary, "w", encoding="utf-8") as handle:
            json.dump({"fetched_at": time.time(), "data": data}, handle,
                      separators=(",", ":"))
        os.replace(temporary, SYSTEM_STATUS_CACHE_FILE)
    except OSError:
        pass


def _invalidate_deployment_cache():
    try:
        SYSTEM_STATUS_CACHE_FILE.unlink()
    except OSError:
        pass


def _rpm_ostree_status(use_cache=True, max_cache_age=20):
    """Read deployments with a short cache so live status polls stay instant.

    rpm-ostree status can take several seconds or wait on the rpm-ostreed
    daemon lock while an update is staged. The Backup Manager polls twice a
    second block-for-block otherwise, so a recent successful answer is reused
    for a few seconds and an older answer is kept as a fallback when the
    daemon is busy. Any pin, switch or delete invalidates the cache.
    """
    cached_data, fetched_at = _load_deployment_cache() if use_cache else (None, 0.0)
    if cached_data is not None and time.time() - fetched_at <= max_cache_age:
        data = cached_data
    else:
        result = None
        failure = None
        try:
            result = _run_command([RPM_OSTREE_BIN, "status", "--json"], timeout=10)
        except BackupError as exc:
            failure = exc
        if result is not None and result.returncode == 0:
            try:
                data = json.loads(result.stdout)
            except ValueError as exc:
                if cached_data is None:
                    raise BackupError(f"rpm-ostree returned invalid status JSON: {exc}") from exc
                data = cached_data
            else:
                _save_deployment_cache(data)
        elif cached_data is not None:
            data = cached_data
        elif failure is not None:
            raise failure
        else:
            detail = (result.stderr or result.stdout or "").strip()
            raise BackupError(
                f"Could not read rpm-ostree deployments: {detail or 'command failed'}"
            )
    raw_deployments = data.get("deployments") if isinstance(data, dict) else None
    if not isinstance(raw_deployments, list):
        raise BackupError("rpm-ostree status JSON has no deployment list.")
    deployments = []
    for index, item in enumerate(raw_deployments):
        if not isinstance(item, dict):
            continue
        deployment = dict(item)
        deployment["_index"] = index
        deployment["_checksum"] = str(item.get("checksum") or "").strip()
        deployment["_version"] = str(item.get("version") or "").strip()
        deployment["_timestamp"] = str(item.get("timestamp") or "").strip()
        deployment["_osname"] = str(item.get("osname") or "").strip()
        deployment["_origin"] = str(item.get("origin") or "").strip()
        deployment["_image_ref"] = _image_ref(item)
        deployment["_image_name"] = _image_name(deployment["_image_ref"])
        deployment["_booted"] = item.get("booted") is True
        deployment["_staged"] = item.get("staged") is True
        deployment["_pinned"] = item.get("pinned") is True
        deployments.append(deployment)
    return deployments


def _deployment_by_checksum(deployments, checksum):
    matches = [item for item in deployments if item["_checksum"] == checksum]
    return next((item for item in matches if item["_pinned"]), matches[0] if matches else None)


def _current_booted(deployments):
    booted = [item for item in deployments if item["_booted"]]
    if len(booted) != 1:
        raise BackupError(
            "Could not identify exactly one currently booted image. "
            "System image backup and switching need that information."
        )
    return booted[0]


def _pin_deployment(checksum):
    deployments = _rpm_ostree_status(use_cache=False)
    target = _deployment_by_checksum(deployments, checksum)
    if target is None:
        raise BackupError("The image deployment is no longer present on this system.")
    if target["_pinned"]:
        return
    result = _run_command([OSTREE_BIN, "admin", "pin", str(target["_index"])], timeout=30)
    if result.returncode != 0:
        detail = (result.stderr or result.stdout or "").strip()
        raise BackupError(
            f"Could not pin the image deployment (exit {result.returncode}): "
            f"{detail or 'ostree admin pin failed'}."
        )
    _invalidate_deployment_cache()
    refreshed = _rpm_ostree_status(use_cache=False)
    target = _deployment_by_checksum(refreshed, checksum)
    if target is None or not target["_pinned"]:
        raise BackupError("ostree did not confirm that the image deployment is pinned.")


def _unpin_deployment(checksum):
    deployments = _rpm_ostree_status(use_cache=False)
    for target in deployments:
        if target["_checksum"] != checksum or not target["_pinned"]:
            continue
        result = _run_command(
            [OSTREE_BIN, "admin", "pin", "--unpin", str(target["_index"])], timeout=30
        )
        if result.returncode != 0:
            detail = (result.stderr or result.stdout or "").strip()
            raise BackupError(
                f"Could not unpin the image deployment (exit {result.returncode}): "
                f"{detail or 'ostree admin pin --unpin failed'}."
            )
        _invalidate_deployment_cache()


def _system_manifest_fields(deployment, created_at):
    return {
        "format": FORMAT_VERSION,
        "category": "system-image",
        "status": "complete",
        "id": deployment["_checksum"],
        "created_at": created_at,
        "checksum": deployment["_checksum"],
        "version": deployment["_version"] or deployment["_checksum"][:12],
        "image_date": deployment["_timestamp"],
        "osname": deployment["_osname"],
        "origin": deployment["_origin"],
        "image_ref": deployment["_image_ref"],
        "image_name": deployment["_image_name"],
        "kind": "ostree-pinned-deployment",
    }


def _validate_system_backup(entry_dir, deployments, booted):
    payload, error = _read_manifest(entry_dir)
    if error:
        return None, error
    if payload.get("category") != "system-image":
        return None, "not a system image backup"
    checksum = payload.get("checksum")
    if not isinstance(checksum, str) or not CHECKSUM_RE.match(checksum):
        return None, "invalid image checksum"
    if payload.get("id") != checksum:
        return None, "backup id does not match its image checksum"
    if not isinstance(payload.get("created_at"), str) or not payload["created_at"].strip():
        return None, "missing backup date"
    target = _deployment_by_checksum(deployments, checksum)
    if target is None:
        return None, "image deployment is no longer present on this system"
    manifest_os = str(payload.get("osname") or "")
    manifest_image = str(payload.get("image_name") or "")
    if not manifest_os:
        return None, "backup has no OS identity"
    if target["_osname"] and manifest_os != target["_osname"]:
        return None, "backup system identity does not match this deployment"
    if booted is None or not booted["_osname"]:
        return None, "cannot verify backup compatibility: booted image identity is missing"
    if manifest_os != booted["_osname"]:
        return None, "incompatible system image (different OS identity)"
    if manifest_image and target["_image_name"] and manifest_image != target["_image_name"]:
        return None, "backup image name does not match its deployment"
    result = dict(payload)
    result["directory"] = str(entry_dir)
    result["directory_name"] = Path(entry_dir).name
    result["active"] = bool(booted is not None and checksum == booted["_checksum"])
    result["deployment"] = target
    result["pinned"] = bool(target["_pinned"])
    return result, None


def _scan_system_backups(destination=None, deployments=None, booted=None):
    config = _load_system_config()
    destination = Path(destination) if destination is not None else Path(config["destination"])
    destination_exists = destination.is_dir()
    if deployments is None:
        try:
            deployments = _rpm_ostree_status()
            booted = _current_booted(deployments)
        except BackupError as exc:
            deployments = []
            booted = None
            status_error = str(exc)
        else:
            status_error = ""
    else:
        status_error = ""
    backups = []
    invalid = []
    total_bytes = 0
    if not destination_exists:
        return {
            "config": config,
            "destination": str(destination),
            "destination_exists": False,
            "backups": backups,
            "invalid": invalid,
            "bytes": 0,
            "pinned_count": 0,
            "active_checksum": booted["_checksum"] if booted else "",
            "error": status_error,
        }
    try:
        entries = sorted(destination.iterdir(), key=lambda item: item.name)
    except OSError as exc:
        return {
            "config": config,
            "destination": str(destination),
            "destination_exists": True,
            "backups": [],
            "invalid": [{"name": "", "reason": f"cannot read backup directory: {exc}"}],
            "bytes": 0,
            "pinned_count": 0,
            "active_checksum": booted["_checksum"] if booted else "",
            "error": status_error,
        }
    for entry in entries:
        if not entry.is_dir() or entry.name.startswith("."):
            continue
        if status_error:
            invalid.append({"name": entry.name, "reason": status_error})
            continue
        record, error = _validate_system_backup(entry, deployments, booted)
        if error:
            invalid.append({"name": entry.name, "reason": error})
            continue
        backups.append(
            {
                "id": record["id"],
                "directory": str(entry),
                "directory_name": entry.name,
                "created_at": record.get("created_at", ""),
                "version": record.get("version", ""),
                "image_date": record.get("image_date", ""),
                "checksum": record["checksum"],
                "osname": record.get("osname", ""),
                "image_ref": record.get("image_ref", ""),
                "image_name": record.get("image_name", ""),
                "active": record["active"],
                "pinned": record["pinned"],
            }
        )
        # Only the small manifest lives here; deployment data stays in OSTree.
        try:
            total_bytes += (entry / "manifest.json").stat().st_size
        except OSError:
            pass
    backups.sort(key=lambda item: (item.get("created_at") or "", item.get("id") or ""), reverse=True)
    return {
        "config": config,
        "destination": str(destination),
        "destination_exists": True,
        "backups": backups,
        "invalid": invalid,
        "bytes": total_bytes,
        "pinned_count": sum(1 for item in backups if item.get("pinned")),
        "active_checksum": booted["_checksum"] if booted else "",
        "error": status_error,
    }


def _path_state():
    config = _load_system_config()
    destination = Path(config["destination"])
    exists = destination.is_dir()
    manifests = 0
    if exists:
        try:
            for entry in destination.iterdir():
                if entry.name.startswith("."):
                    continue
                if entry.is_dir() and (entry / "manifest.json").is_file():
                    manifests += 1
        except OSError:
            manifests = 0
    return {
        "system_enabled": config["enabled"],
        "system_destination": str(destination),
        "system_destination_exists": exists,
        "system_manifest_count": manifests,
        "system_retention": config["retention"],
    }


# ── File tree copy/validation helpers ────────────────────────────────────────

def _collect_path_files(source, relative_prefix, excludes, output):
    """Collect files and safe relative symlinks below one source path."""
    source = Path(source)
    if not source.exists():
        return
    if source.is_symlink():
        target = os.readlink(source)
        if not os.path.isabs(target):
            normalized = os.path.normpath(target)
            if not normalized.startswith(".."):
                output.append(
                    {
                        "path": _safe_rel(relative_prefix),
                        "type": "symlink",
                        "target": target,
                    }
                )
        return
    if source.is_file():
        info = source.stat()
        output.append(
            {
                "path": _safe_rel(relative_prefix),
                "type": "file",
                "source": str(source),
                "size": info.st_size,
                "mtime_ns": info.st_mtime_ns,
            }
        )
        return
    if not source.is_dir():
        return

    def walk(directory, rel_prefix):
        try:
            children = sorted(os.scandir(directory), key=lambda item: item.name)
        except OSError as exc:
            raise BackupError(f"Cannot read backup source {directory}: {exc}.") from exc
        for child in children:
            rel = f"{rel_prefix}/{child.name}" if rel_prefix else child.name
            try:
                if child.is_symlink():
                    target = os.readlink(child.path)
                    if not os.path.isabs(target):
                        normalized = os.path.normpath(target)
                        if not normalized.startswith(".."):
                            output.append(
                                {
                                    "path": _safe_rel(rel),
                                    "type": "symlink",
                                    "target": target,
                                }
                            )
                    continue
                if child.is_dir(follow_symlinks=False):
                    if child.name in excludes:
                        continue
                    walk(child.path, rel)
                    continue
                if child.is_file(follow_symlinks=False):
                    info = child.stat(follow_symlinks=False)
                    output.append(
                        {
                            "path": _safe_rel(rel),
                            "type": "file",
                            "source": child.path,
                            "size": info.st_size,
                            "mtime_ns": info.st_mtime_ns,
                        }
                    )
            except OSError as exc:
                raise BackupError(f"Cannot inspect backup source {child.path}: {exc}.") from exc

    walk(source, relative_prefix)


def _copy_collected_files(collected, data_root, label):
    data_root = Path(data_root)
    files = []
    total_bytes = 0
    total_count = len(collected)
    copied_count = 0
    for item in collected:
        rel = _safe_rel(item["path"])
        destination = data_root / Path(rel)
        destination.parent.mkdir(parents=True, exist_ok=True)
        if item["type"] == "symlink":
            destination.unlink(missing_ok=True)
            os.symlink(item["target"], destination)
            files.append({"path": rel, "type": "symlink", "target": item["target"]})
            copied_count += 1
            continue
        source = Path(item["source"])
        try:
            before = source.stat()
            shutil.copy2(source, destination, follow_symlinks=False)
            after = source.stat()
        except OSError as exc:
            raise BackupError(f"Could not copy {source}: {exc}.") from exc
        if before.st_size != after.st_size or before.st_mtime_ns != after.st_mtime_ns:
            raise BackupError(
                f"Source data changed while backing up: {source}. "
                "No incomplete backup was saved; try again."
            )
        digest = _sha256_file(destination)
        size = destination.stat().st_size
        files.append(
            {
                "path": rel,
                "type": "file",
                "size": size,
                "mtime_ns": after.st_mtime_ns,
                "sha256": digest,
            }
        )
        copied_count += 1
        total_bytes += size
        if copied_count <= 3 or copied_count == total_count or copied_count % 100 == 0:
            _log(f"  {label}: copied {copied_count}/{total_count} files ({_fmt_bytes(total_bytes)})")
    return files, total_bytes


def _validate_files_payload(data_root, files, verify_hashes=True, verify_files=True):
    """Validate a manifest file list.

    With verify_files=False only the manifest structure and path safety are
    checked (no stat, readlink or hash work), so live status stays fast on
    multi-gigabyte backups. Restores always pass verify_files=True.
    """
    data_root = Path(data_root)
    if not isinstance(files, list) or not files:
        raise BackupError("Backup contains no file data.")
    seen = set()
    for item in files:
        if not isinstance(item, dict):
            raise BackupError("Backup has an invalid file record.")
        rel = _safe_rel(item.get("path"))
        if rel in seen:
            raise BackupError(f"Backup lists the same file twice: {rel}.")
        seen.add(rel)
        target = data_root / Path(rel)
        kind = item.get("type", "file")
        if kind == "symlink":
            target_text = item.get("target")
            if not isinstance(target_text, str) or not target_text or os.path.isabs(target_text):
                raise BackupError(f"Backup has an unsafe symlink: {rel}.")
            normalized = os.path.normpath(target_text)
            if normalized.startswith(".."):
                raise BackupError(f"Backup has an unsafe symlink: {rel}.")
            if verify_files and (not target.is_symlink() or os.readlink(target) != target_text):
                raise BackupError(f"Backup symlink is missing or changed: {rel}.")
            continue
        if kind != "file":
            raise BackupError(f"Backup has an unknown file type for {rel}.")
        expected = item.get("sha256")
        if not isinstance(expected, str) or len(expected) != 64:
            raise BackupError(f"Backup hash is missing for {rel}.")
        if not verify_files:
            continue
        if target.is_symlink() or not target.is_file():
            raise BackupError(f"Backup file is missing: {rel}.")
        try:
            info = target.stat()
        except OSError as exc:
            raise BackupError(f"Backup file cannot be read: {rel}: {exc}.") from exc
        if info.st_size != item.get("size"):
            raise BackupError(f"Backup file size does not match for {rel}.")
        if verify_hashes:
            actual = _sha256_file(target)
            if actual != expected:
                raise BackupError(f"Backup file failed its integrity check: {rel}.")


def _plan_restore_files(files, target_root, data_root):
    target_root = Path(target_root)
    data_root = Path(data_root)
    plan = {"total": len(files), "identical": [], "conflicts": [], "newer": [], "restore": []}
    for item in files:
        rel = _safe_rel(item.get("path"))
        target = target_root / Path(rel)
        if item.get("type") == "symlink":
            if target.is_symlink() and os.readlink(target) == item.get("target"):
                plan["identical"].append(rel)
            elif target.exists() or target.is_symlink():
                plan["conflicts"].append(rel)
                plan["restore"].append(rel)
            else:
                plan["restore"].append(rel)
            continue
        existing = target.is_file() and not target.is_symlink()
        if existing:
            try:
                same_size = target.stat().st_size == item.get("size")
                if same_size and _sha256_file(target) == item.get("sha256"):
                    plan["identical"].append(rel)
                    continue
                target_mtime = target.stat().st_mtime_ns
                if target_mtime > int(item.get("mtime_ns") or 0):
                    plan["newer"].append(rel)
                else:
                    plan["conflicts"].append(rel)
            except OSError:
                plan["conflicts"].append(rel)
        elif target.exists() or target.is_symlink():
            plan["conflicts"].append(rel)
        plan["restore"].append(rel)
    plan["needs_overwrite"] = bool(plan["conflicts"] or plan["newer"])
    return plan


def _restore_files_payload(data_root, files, target_root, overwrite=False, dry_run=False):
    target_root = Path(target_root)
    data_root = Path(data_root)
    _validate_files_payload(data_root, files, verify_hashes=True)
    plan = _plan_restore_files(files, target_root, data_root)
    summary = {
        "total": plan["total"],
        "to_restore": len(plan["restore"]),
        "identical": len(plan["identical"]),
        "conflicts": plan["conflicts"][:100],
        "newer": plan["newer"][:100],
        "conflict_count": len(plan["conflicts"]),
        "newer_count": len(plan["newer"]),
        "needs_overwrite": plan["needs_overwrite"],
    }
    if dry_run:
        return summary
    if plan["needs_overwrite"] and not overwrite:
        raise BackupError(
            f"Restore would overwrite {len(plan['conflicts']) + len(plan['newer'])} existing "
            f"file(s), including {len(plan['newer'])} newer file(s). "
            "Confirm the overwrite before restoring."
        )
    by_path = {item["path"]: item for item in files}
    restored = 0
    for rel in plan["restore"]:
        item = by_path[rel]
        source = data_root / Path(rel)
        target = target_root / Path(rel)
        try:
            target.parent.mkdir(parents=True, exist_ok=True)
            if item.get("type") == "symlink":
                temporary = target.parent / f".{target.name}.raptor-restore-{os.getpid()}"
                temporary.unlink(missing_ok=True)
                os.symlink(item["target"], temporary)
                os.replace(temporary, target)
            else:
                temporary = target.parent / f".{target.name}.raptor-restore-{os.getpid()}"
                shutil.copy2(source, temporary)
                os.replace(temporary, target)
            restored += 1
        except OSError as exc:
            raise BackupError(f"Could not restore {rel}: {exc}.") from exc
    _log(f"Restored {restored} file(s) to {target_root}.")
    return summary


def _backup_entry(destination, backup_id):
    if not isinstance(backup_id, str) or not re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]*$", backup_id):
        raise BackupError("Invalid backup id.")
    destination = Path(destination)
    entry = destination / backup_id
    if entry.parent.resolve() != destination.resolve():
        raise BackupError("Invalid backup id.")
    return entry


def _status_cache_key(entry):
    try:
        info = (Path(entry) / "manifest.json").stat()
    except OSError:
        return ""
    try:
        directory = str(Path(entry).resolve())
    except OSError:
        directory = str(Path(entry))
    return f"{directory}|{info.st_mtime_ns}|{info.st_size}"


def _load_status_cache():
    try:
        with open(STATUS_CACHE_FILE, encoding="utf-8") as handle:
            data = json.load(handle)
        if isinstance(data, dict) and isinstance(data.get("manifests"), dict):
            return data
    except (OSError, ValueError, TypeError):
        pass
    return {"version": 1, "manifests": {}}


def _save_status_cache(cache):
    manifests = cache.get("manifests") if isinstance(cache, dict) else None
    if not isinstance(manifests, dict):
        return
    if len(manifests) > 1024:
        for stale_key in list(manifests)[: len(manifests) - 512]:
            manifests.pop(stale_key, None)
    try:
        STATUS_CACHE_FILE.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        temporary = STATUS_CACHE_FILE.with_name(
            f".{STATUS_CACHE_FILE.name}.{os.getpid()}.tmp"
        )
        with open(temporary, "w", encoding="utf-8") as handle:
            json.dump({"version": 1, "manifests": manifests}, handle,
                      separators=(",", ":"))
        os.replace(temporary, STATUS_CACHE_FILE)
    except OSError:
        pass


def _backup_manifest_documents(destination, category, verify_hashes=False,
                               status_cache=None):
    """Scan one destination folder for backups of a user category.

    Sizes come from the validated manifest, so status stays fast even when the
    backup folder holds multi-gigabyte Steam games. Live status also keeps a
    small cache keyed by manifest path+mtime+size: re-reading and re-hashing a
    64 MiB manifest on every 2-second Cortex poll froze the Storage page.
    Restores never use the cache and still validate every file and hash.
    """
    destination = Path(destination)
    exists = destination.is_dir()
    result = {
        "destination": str(destination),
        "destination_exists": exists,
        "backups": [],
        "invalid": [],
        "bytes": 0,
    }
    if not exists:
        return result
    cache_manifests = None
    if not verify_hashes and isinstance(status_cache, dict):
        cache_manifests = status_cache.setdefault("manifests", {})
    try:
        entries = sorted(destination.iterdir(), key=lambda item: item.name)
    except OSError as exc:
        result["invalid"].append({"name": "", "reason": f"cannot read backup directory: {exc}"})
        return result
    for entry in entries:
        if not entry.is_dir() or entry.name.startswith("."):
            continue
        cache_key = ""
        if cache_manifests is not None:
            cache_key = _status_cache_key(entry)
            cached = cache_manifests.get(cache_key) if cache_key else None
            if (isinstance(cached, dict)
                    and cached.get("category") == category
                    and cached.get("directory_name") == entry.name):
                if cached.get("invalid"):
                    result["invalid"].append({
                        "name": entry.name, "reason": str(cached["invalid"]),
                    })
                    continue
                record = {key: value for key, value in cached.items()
                          if key != "category"}
                result["backups"].append(record)
                result["bytes"] += max(0, int(record.get("size_bytes") or 0))
                continue
        payload, error = _read_manifest_metadata(entry)
        if error:
            result["invalid"].append({"name": entry.name, "reason": error})
            if cache_manifests is not None and cache_key:
                cache_manifests[cache_key] = {
                    "category": category, "directory_name": entry.name,
                    "invalid": error,
                }
            continue
        if payload.get("category") != category:
            continue
        try:
            if payload.get("category") == "application":
                _validate_app_manifest_shape(payload)
            elif payload.get("category") == "steam-game":
                _validate_game_manifest_shape(payload)
            elif payload.get("category") == "steam-saves":
                _validate_saves_manifest_shape(payload)
            if verify_hashes:
                _validate_files_payload(
                    entry / "data", payload.get("files"),
                    verify_hashes=True, verify_files=True,
                )
            else:
                # Status only needs a non-empty file list. Walking every file
                # record of a large manifest on each poll was what stalled
                # the Storage page; restores still validate every entry.
                files = payload.get("files")
                if not isinstance(files, list) or not files:
                    raise BackupError("Backup contains no file data.")
        except BackupError as exc:
            result["invalid"].append({"name": entry.name, "reason": str(exc)})
            if cache_manifests is not None and cache_key:
                cache_manifests[cache_key] = {
                    "category": category, "directory_name": entry.name,
                    "invalid": str(exc),
                }
            continue
        try:
            size_bytes = max(0, int(payload.get("size_bytes", 0)))
        except (TypeError, ValueError):
            size_bytes = 0
        record = {
            "id": payload.get("id", ""),
            "directory": str(entry),
            "directory_name": entry.name,
            "category": category,
            "created_at": payload.get("created_at", ""),
            "size_bytes": size_bytes,
            "file_count": payload.get("file_count", len(payload.get("files") or [])),
            "name": payload.get("name", ""),
            "version": payload.get("version", ""),
        }
        if category == "steam-game":
            record["appid"] = payload.get("appid", "")
            record["library"] = payload.get("source_library", "")
            record["install_dir"] = payload.get("install_dir", "")
        elif category == "application":
            record["app_id"] = payload.get("app_id", "")
        result["backups"].append(record)
        result["bytes"] += size_bytes
        if cache_manifests is not None and cache_key:
            cache_manifests[cache_key] = dict(record)
    result["backups"].sort(
        key=lambda item: (item.get("created_at") or "", item.get("id") or ""), reverse=True
    )
    return result


def _scan_user_category(settings, category, verify_hashes=False, status_cache=None):
    """Merge backup documents from the primary and legacy folders."""
    manifest_category = {
        "steam_games": "steam-game",
        "steam_config": "steam-saves",
        "apps": "application",
    }[category]
    destinations = _category_destinations(settings, category)
    merged = None
    seen_ids = set()
    for destination in destinations:
        document = _backup_manifest_documents(
            destination, manifest_category, verify_hashes=verify_hashes,
            status_cache=status_cache,
        )
        if merged is None:
            merged = {
                "destination": document["destination"],
                "destination_exists": document["destination_exists"],
                "backups": [],
                "invalid": [],
                "bytes": 0,
                "destinations": [str(item) for item in destinations],
            }
        merged["destination_exists"] = merged["destination_exists"] or document["destination_exists"]
        merged["invalid"].extend(document["invalid"])
        merged["bytes"] += document["bytes"]
        for record in document["backups"]:
            key = record.get("id") or record.get("directory_name")
            if key in seen_ids:
                continue
            seen_ids.add(key)
            merged["backups"].append(record)
    merged["backups"].sort(
        key=lambda item: (item.get("created_at") or "", item.get("id") or ""), reverse=True
    )
    return merged


def _fast_delete_path(path, parent=None):
    """Delete a backup folder instantly and free its space in the background.

    Renaming the folder inside the same parent is atomic and immediate, even
    for a multi-gigabyte Steam backup. A detached rm -rf then removes the
    renamed folder while the UI keeps working. Space finishes freeing within
    seconds to minutes depending on the file count and disk.
    """
    path = Path(path)
    parent = Path(parent) if parent is not None else path.parent
    if not path.exists():
        return
    target = parent / f".raptor-deleting-{path.name}-{os.getpid()}-{uuid.uuid4().hex[:8]}"
    try:
        os.replace(str(path), str(target))
        _fsync_dir(parent)
    except OSError:
        # Cross-device or unusual filesystem: fall back to a detached removal
        # of the original path.
        target = path
    try:
        subprocess.Popen(
            ["rm", "-rf", "--", str(target)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            close_fds=True,
        )
    except OSError:
        shutil.rmtree(target, ignore_errors=True)


# ── Steam detection ──────────────────────────────────────────────────────────

def _vdf_pairs(text):
    pattern = re.compile(r'"((?:[^"\\]|\\.)*)"\s+"((?:[^"\\]|\\.)*)"')
    for match in pattern.finditer(text):
        key = match.group(1).replace('\\"', '"').replace("\\\\", "\\")
        value = match.group(2).replace('\\"', '"').replace("\\\\", "\\")
        yield key, value


def _steam_root():
    override = os.environ.get("RAPTOR_STEAM_ROOT")
    home = Path.home()
    candidates = []
    if override:
        candidates.append(Path(os.path.expanduser(override)))
    else:
        candidates.extend(
            [
                home / ".steam" / "steam",
                home / ".steam" / "root",
                home / ".local" / "share" / "Steam",
                home / ".var" / "app" / "com.valvesoftware.Steam" / ".local" / "share" / "Steam",
                home / ".var" / "app" / "com.valvesoftware.Steam" / "data" / "Steam",
            ]
        )
    for candidate in candidates:
        try:
            if candidate.is_dir():
                return candidate.resolve()
        except OSError:
            continue
    return None


def _steam_libraries(root):
    root = Path(root)
    libraries = []
    seen = set()

    def add(path):
        try:
            candidate = Path(os.path.expanduser(str(path))).resolve()
        except OSError:
            return
        key = str(candidate)
        if key not in seen and candidate.is_dir():
            seen.add(key)
            libraries.append(candidate)

    add(root)
    for vdf in (root / "steamapps" / "libraryfolders.vdf", root / "config" / "libraryfolders.vdf"):
        try:
            text = vdf.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        for key, value in _vdf_pairs(text):
            if key == "path":
                add(value)
    return libraries


def _acf_data(path):
    try:
        text = Path(path).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return {}
    pairs = {}
    for key, value in _vdf_pairs(text):
        if key not in pairs:
            pairs[key] = value
    return pairs


def _scan_game_dir(game_dir):
    files = []
    _collect_path_files(game_dir, "", set(), files)
    total = sum(int(item.get("size") or 0) for item in files)
    return len(files), total


def _scan_steam_games(libraries):
    games = []
    seen_appids = set()
    for library in libraries:
        steamapps = library / "steamapps"
        if not steamapps.is_dir():
            continue
        for manifest_path in sorted(steamapps.glob("appmanifest_*.acf")):
            data = _acf_data(manifest_path)
            appid = str(data.get("appid") or manifest_path.stem.replace("appmanifest_", "")).strip()
            if not appid.isdigit() or appid in seen_appids:
                continue
            name = str(data.get("name") or f"Steam app {appid}").strip()
            install_dir = str(data.get("installdir") or "").strip()
            if not install_dir or "/" in install_dir or "\\" in install_dir or install_dir in (".", ".."):
                continue
            game_dir = steamapps / "common" / install_dir
            if not game_dir.is_dir():
                continue
            try:
                file_count, size_bytes = _scan_game_dir(game_dir)
            except BackupError:
                continue
            if file_count <= 0:
                continue
            seen_appids.add(appid)
            games.append(
                {
                    "appid": appid,
                    "name": name,
                    "install_dir": install_dir,
                    "library": str(library),
                    "path": str(game_dir),
                    "bytes": size_bytes,
                    "file_count": file_count,
                }
            )
    games.sort(key=lambda item: (item["name"].lower(), item["appid"]))
    return games


def _steam_save_roots(root):
    root = Path(root)
    roots = []
    config_dir = root / "config"
    if config_dir.is_dir():
        roots.append(("config", config_dir, set()))
    userdata = root / "userdata"
    if userdata.is_dir():
        try:
            users = sorted(userdata.iterdir(), key=lambda item: item.name)
        except OSError:
            users = []
        for user in users:
            if not user.is_dir() or user.name.startswith("."):
                continue
            localconfig = user / "config" / "localconfig.vdf"
            if localconfig.is_file():
                roots.append((f"userdata/{user.name}/config/localconfig.vdf", localconfig, set()))
            try:
                app_dirs = sorted(user.iterdir(), key=lambda item: item.name)
            except OSError:
                app_dirs = []
            for app_dir in app_dirs:
                if not app_dir.is_dir() or not app_dir.name.isdigit() or app_dir.name == "760":
                    continue
                remote = app_dir / "remote"
                if remote.is_dir():
                    roots.append((f"userdata/{user.name}/{app_dir.name}/remote", remote, set()))
    return roots


def _collect_save_files(root):
    collected = []
    for relative, path, excludes in _steam_save_roots(root):
        _collect_path_files(path, relative, excludes | STEAM_CACHE_NAMES, collected)
    return collected


def _steam_scan(settings):
    root = _steam_root()
    libraries = _steam_libraries(root) if root else []
    games = _scan_steam_games(libraries) if root else []
    save_files = _collect_save_files(root) if root else []
    save_bytes = sum(int(item.get("size") or 0) for item in save_files)
    destination = _user_destination(settings, "steam_games")
    saves_destination = _user_destination(settings, "steam_config")
    probe = _nearest_existing(destination)
    try:
        free_bytes = shutil.disk_usage(str(probe)).free if probe.is_dir() else 0
    except OSError:
        free_bytes = 0
    saves_probe = _nearest_existing(saves_destination)
    try:
        saves_free_bytes = shutil.disk_usage(str(saves_probe)).free if saves_probe.is_dir() else 0
    except OSError:
        saves_free_bytes = 0
    library_info = []
    for library in libraries:
        library_games = [game for game in games if game["library"] == str(library)]
        library_info.append(
            {
                "path": str(library),
                "game_count": len(library_games),
                "bytes": sum(game["bytes"] for game in library_games),
                "appids": [game["appid"] for game in library_games],
            }
        )
    return {
        "steam_root": str(root) if root else "",
        "steam_found": bool(root),
        "libraries": library_info,
        "games": games,
        "saves": {
            "available": bool(root and save_files),
            "bytes": save_bytes,
            "file_count": len(save_files),
        },
        "enabled": bool(settings.get("backup_steam_games_enabled", False)),
        "saves_enabled": bool(settings.get("backup_steam_config_enabled", False)),
        "destination": str(destination),
        "saves_destination": str(saves_destination),
        "destination_exists": destination.is_dir(),
        "saves_destination_exists": saves_destination.is_dir(),
        "free_bytes": free_bytes,
        "saves_free_bytes": saves_free_bytes,
    }


def _backup_game(libraries, appid, destination, create_destination=True):
    games = _scan_steam_games(libraries)
    game = next((item for item in games if item["appid"] == str(appid)), None)
    if game is None:
        raise BackupError(
            f"Steam game {appid} was not found as an installed game with data on this system."
        )
    game_dir = Path(game["path"])
    if not game_dir.is_dir():
        raise BackupError(f"Steam game folder is missing: {game_dir}.")
    collected = []
    _collect_path_files(game_dir, "", set(), collected)
    if not collected:
        raise BackupError(f"Steam game {game['name']} has no game data to back up.")
    staging = _staging_directory(destination, f"game-{appid}", create_destination=create_destination)
    try:
        data_root = staging / "data"
        data_root.mkdir(parents=True, exist_ok=True)
        _log(f"Backing up Steam game: {game['name']} (appid {appid}, {_fmt_bytes(game['bytes'])})")
        files, total_bytes = _copy_collected_files(collected, data_root, game["name"])
        manifest = {
            "format": FORMAT_VERSION,
            "category": "steam-game",
            "status": "complete",
            "id": f"game-{appid}",
            "appid": appid,
            "name": game["name"],
            "install_dir": game["install_dir"],
            "source_library": game["library"],
            "source_path": game["path"],
            "created_at": _utc_now(),
            "size_bytes": total_bytes,
            "file_count": len(files),
            "files": files,
        }
        # Copy the app manifest beside the game data so a restore also puts
        # appmanifest_<appid>.acf back into steamapps. Steam then lists the
        # game as installed and validates the restored files in place.
        manifest_name = f"appmanifest_{appid}.acf"
        source_manifest = Path(game["library"]) / "steamapps" / manifest_name
        if source_manifest.is_file():
            copied_manifest = staging / manifest_name
            try:
                shutil.copy2(source_manifest, copied_manifest)
            except OSError as exc:
                raise BackupError(
                    f"Could not copy Steam app manifest {source_manifest}: {exc}."
                ) from exc
            manifest["app_manifest"] = manifest_name
            manifest["app_manifest_sha256"] = _sha256_file(copied_manifest)
        _write_manifest(staging, manifest)
        _validate_game_manifest_shape(manifest)
        _validate_files_payload(data_root, files, verify_hashes=True)
        final_dir = Path(destination) / f"game-{appid}"
        _publish_backup_dir(staging, final_dir)
        _log(f"Verified and saved {final_dir} ({_fmt_bytes(total_bytes)}).")
    finally:
        if staging.exists():
            shutil.rmtree(staging, ignore_errors=True)


def _validate_game_manifest_shape(payload):
    if payload.get("category") != "steam-game":
        raise BackupError("not a Steam game backup")
    appid = payload.get("appid")
    if not isinstance(appid, str) or not appid.isdigit():
        raise BackupError("Steam game backup has an invalid appid")
    if payload.get("id") != f"game-{appid}":
        raise BackupError("Steam game backup id is invalid")
    install_dir = payload.get("install_dir")
    if not isinstance(install_dir, str) or not install_dir or "/" in install_dir or "\\" in install_dir or install_dir in (".", ".."):
        raise BackupError("Steam game backup has an invalid install folder")
    if not isinstance(payload.get("created_at"), str) or not payload["created_at"].strip():
        raise BackupError("Steam game backup is missing its date")
    if "app_manifest" in payload:
        if payload.get("app_manifest") != f"appmanifest_{appid}.acf":
            raise BackupError("Steam game backup has an invalid app manifest name")
        digest = payload.get("app_manifest_sha256")
        if not isinstance(digest, str) or not CHECKSUM_RE.match(digest):
            raise BackupError("Steam game backup is missing its app manifest checksum")


def _validate_saves_manifest_shape(payload):
    if payload.get("category") != "steam-saves":
        raise BackupError("not a Steam saves backup")
    if payload.get("id") != "saves-config":
        raise BackupError("Steam saves backup id is invalid")
    if not isinstance(payload.get("created_at"), str) or not payload["created_at"].strip():
        raise BackupError("Steam saves backup is missing its date")


def _backup_steam_games(settings, appids, destination):
    _require_user_category_enabled(settings, "backup_steam_games_enabled", "Steam game backups")
    root = _steam_root()
    if root is None:
        raise BackupError("Steam installation was not found on this system.")
    libraries = _steam_libraries(root)
    if not libraries:
        raise BackupError("No Steam library folders were found.")
    games = _scan_steam_games(libraries)
    by_id = {game["appid"]: game for game in games}
    wanted = []
    for raw in appids:
        appid = str(raw).strip()
        if not appid:
            continue
        if appid not in by_id:
            raise BackupError(
                f"Steam game {appid} is not installed with game data, or its app manifest is missing."
            )
        if appid not in wanted:
            wanted.append(appid)
    if not wanted:
        raise BackupError("No Steam games were selected.")
    total = sum(by_id[appid]["bytes"] for appid in wanted)
    configured = bool(str(settings.get("backup_steam_games_destination") or "").strip())
    _check_destination_ready(destination, required_bytes=total, system=False,
                             must_exist=configured)
    _log(
        f"Selected {len(wanted)} Steam game(s), estimated size {_fmt_bytes(total)}. "
        f"Destination: {destination}"
    )
    errors = []
    for appid in wanted:
        try:
            _backup_game(libraries, appid, destination,
                         create_destination=not configured)
        except BackupError as exc:
            errors.append(f"{by_id[appid]['name']}: {exc}")
            _log(f"Could not back up Steam game {appid}: {exc}")
            if "Not enough free space" in str(exc) or "destination" in str(exc).lower():
                break
    if errors:
        raise BackupError("Some Steam game backups failed: " + " | ".join(errors))
    _log("Selected Steam game backups completed and verified.")


def _backup_steam_saves(settings, destination):
    _require_user_category_enabled(settings, "backup_steam_config_enabled", "Steam save and configuration backups")
    root = _steam_root()
    if root is None:
        raise BackupError("Steam installation was not found on this system.")
    collected = _collect_save_files(root)
    if not collected:
        raise BackupError("No supported Steam saves or configuration files were found.")
    total = sum(int(item.get("size") or 0) for item in collected)
    configured = bool(str(settings.get("backup_steam_config_destination") or "").strip())
    _check_destination_ready(destination, required_bytes=total, system=False,
                             must_exist=configured)
    _log(f"Backing up Steam saves and configuration ({_fmt_bytes(total)}) to {destination}")
    staging = _staging_directory(destination, "steam-saves",
                                 create_destination=not configured)
    try:
        data_root = staging / "data"
        data_root.mkdir(parents=True, exist_ok=True)
        files, total_bytes = _copy_collected_files(collected, data_root, "Steam saves/config")
        manifest = {
            "format": FORMAT_VERSION,
            "category": "steam-saves",
            "status": "complete",
            "id": "saves-config",
            "name": "Steam saves and configuration",
            "steam_root": str(root),
            "created_at": _utc_now(),
            "size_bytes": total_bytes,
            "file_count": len(files),
            "files": files,
        }
        _write_manifest(staging, manifest)
        _validate_saves_manifest_shape(manifest)
        _validate_files_payload(data_root, files, verify_hashes=True)
        final_dir = Path(destination) / "saves-config"
        _publish_backup_dir(staging, final_dir)
        _log(f"Verified and saved {final_dir} ({_fmt_bytes(total_bytes)}).")
    finally:
        if staging.exists():
            shutil.rmtree(staging, ignore_errors=True)


def _steam_game_restore_target(payload, libraries):
    """Find the right game folder, including a missing game in a second library."""
    games = _scan_steam_games(libraries)
    game = next((item for item in games if item["appid"] == payload["appid"]), None)
    if game is not None:
        return Path(game["path"])
    appid = payload["appid"]
    install_dir = payload["install_dir"]
    for library in libraries:
        manifest_path = library / "steamapps" / f"appmanifest_{appid}.acf"
        if not manifest_path.is_file():
            continue
        data = _acf_data(manifest_path)
        manifest_install_dir = str(data.get("installdir") or "").strip()
        if not manifest_install_dir or manifest_install_dir == install_dir:
            return library / "steamapps" / "common" / install_dir
    source_library = payload.get("source_library")
    if isinstance(source_library, str) and source_library.strip():
        try:
            recorded = Path(source_library).expanduser().resolve()
        except OSError:
            recorded = None
        if recorded in libraries:
            return recorded / "steamapps" / "common" / install_dir
    return libraries[0] / "steamapps" / "common" / install_dir


def _steam_restore_game(settings, backup_id, overwrite, dry_run):
    entry, _destination = _find_backup_entry(settings, "steam_games", backup_id)
    if entry is None:
        raise BackupError("That Steam game backup was not found.")
    payload, error = _read_manifest(entry)
    if error:
        raise BackupError(f"Cannot restore Steam game backup: {error}.")
    _validate_game_manifest_shape(payload)
    if payload.get("id") != backup_id:
        raise BackupError("Backup id does not match its folder.")
    _validate_files_payload(entry / "data", payload.get("files"), verify_hashes=True)
    root = _steam_root()
    if root is None:
        raise BackupError("Steam installation was not found; cannot restore this game.")
    libraries = _steam_libraries(root)
    if not libraries:
        raise BackupError("No Steam library folders were found; cannot restore this game.")
    target = _steam_game_restore_target(payload, libraries)
    newer = []
    if target.is_dir():
        for item in payload["files"]:
            if item.get("type", "file") != "file":
                continue
            target_file = target / Path(_safe_rel(item["path"]))
            if target_file.is_file():
                try:
                    if target_file.stat().st_mtime_ns > int(item.get("mtime_ns") or 0):
                        newer.append(item["path"])
                except OSError:
                    pass
    summary = {
        "id": payload["id"],
        "name": payload.get("name", ""),
        "appid": payload["appid"],
        "target": str(target),
        "exists": target.exists(),
        "files": len(payload["files"]),
        "size_bytes": payload.get("size_bytes", 0),
        "newer_count": len(newer),
        "newer_files": newer[:50],
        "needs_overwrite": target.exists(),
    }
    if dry_run:
        return summary
    if target.exists() and not overwrite:
        raise BackupError(
            f"Steam game folder already exists at {target}. "
            "Confirm replacing it before restoring."
        )
    parent = target.parent
    try:
        parent.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        raise BackupError(f"Cannot create Steam game folder {parent}: {exc}.") from exc
    try:
        free = shutil.disk_usage(str(parent)).free
    except OSError as exc:
        raise BackupError(f"Cannot check free space for game restore: {exc}.") from exc
    required = int(payload.get("size_bytes", 0))
    if free < required + _min_free_bytes(system=False):
        raise BackupError(
            f"Not enough free space to restore {summary['name']}: need "
            f"{_fmt_bytes(required + _min_free_bytes())}, only {_fmt_bytes(free)} available."
        )
    staging = Path(tempfile.mkdtemp(prefix=f".raptor-restore-{payload['appid']}-", dir=str(parent)))
    old_dir = None
    try:
        for item in payload["files"]:
            rel = _safe_rel(item["path"])
            source = entry / "data" / Path(rel)
            destination_file = staging / Path(rel)
            destination_file.parent.mkdir(parents=True, exist_ok=True)
            if item.get("type") == "symlink":
                os.symlink(item["target"], destination_file)
            else:
                shutil.copy2(source, destination_file)
                if _sha256_file(destination_file) != item.get("sha256"):
                    raise BackupError(f"Restored file failed its integrity check: {rel}.")
        if target.exists():
            old_dir = parent / f".raptor-old-{payload['appid']}-{os.getpid()}-{uuid.uuid4().hex[:6]}"
            os.replace(str(target), str(old_dir))
        os.replace(str(staging), str(target))
        _fsync_dir(parent)
    except Exception:
        if old_dir is not None and old_dir.exists() and not target.exists():
            try:
                os.replace(str(old_dir), str(target))
            except OSError:
                pass
        shutil.rmtree(staging, ignore_errors=True)
        raise
    if old_dir is not None and old_dir.exists():
        _fast_delete_path(old_dir, parent)
    # Put the Steam app manifest back so Steam detects the restored game as
    # installed (instead of showing it as uninstalled with unknown files).
    manifest_name = payload.get("app_manifest")
    if isinstance(manifest_name, str) and manifest_name:
        manifest_source = entry / manifest_name
        steamapps_dir = target.parent.parent
        manifest_destination = steamapps_dir / manifest_name
        if manifest_source.is_file():
            try:
                if _sha256_file(manifest_source) != payload.get("app_manifest_sha256"):
                    raise BackupError("Steam app manifest failed its integrity check.")
                if overwrite or not manifest_destination.exists():
                    temporary_manifest = steamapps_dir / f".{manifest_name}.raptor-restore-{os.getpid()}"
                    shutil.copy2(manifest_source, temporary_manifest)
                    os.replace(temporary_manifest, manifest_destination)
                    _fsync_dir(steamapps_dir)
                summary["app_manifest"] = str(manifest_destination)
            except OSError as exc:
                raise BackupError(
                    f"Game files were restored, but the Steam app manifest could not be written: {exc}."
                ) from exc
    _log(f"Restored Steam game {summary['name']} to {target}.")
    return summary


def _steam_restore_saves(settings, overwrite, dry_run):
    entry, _destination = _find_backup_entry(settings, "steam_config", "saves-config")
    if entry is None:
        raise BackupError("That Steam saves backup was not found.")
    payload, error = _read_manifest(entry)
    if error:
        raise BackupError(f"Cannot restore Steam saves backup: {error}.")
    _validate_saves_manifest_shape(payload)
    root = _steam_root()
    if root is None:
        raise BackupError("Steam installation was not found; cannot restore saves and configuration.")
    summary = _restore_files_payload(
        entry / "data", payload["files"], root, overwrite=overwrite, dry_run=dry_run
    )
    summary["target"] = str(root)
    if dry_run:
        return summary
    _log(f"Steam saves and configuration restored to {root}.")
    return summary


def _steam_open_official_backup(appid):
    """Open Steam's own backup dialog for one game."""
    appid = str(appid or "").strip()
    if not appid.isdigit():
        raise BackupError("A numeric Steam app id is required.")
    url = f"steam://backup/{appid}"
    if shutil.which("steam"):
        try:
            subprocess.Popen(
                ["steam", url], stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            _log(f"Opened Steam backup for app {appid}.")
            return
        except OSError:
            pass
    if shutil.which("flatpak"):
        try:
            subprocess.Popen(
                ["flatpak", "run", "com.valvesoftware.Steam", url],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL, start_new_session=True,
            )
            _log(f"Opened Steam backup for app {appid}.")
            return
        except OSError:
            pass
    raise BackupError("Steam was not found. Start Steam, then try again.")


# ── Application backup rules ─────────────────────────────────────────────────

def _slugify_app_id(text):
    slug = re.sub(r"[^a-z0-9._-]+", "-", str(text or "").strip().lower())
    slug = re.sub(r"-{2,}", "-", slug).strip("-._")
    return slug or "app"


def _desktop_entry(path):
    """Read the [Desktop Entry] group from a .desktop file."""
    data = {}
    in_section = False
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            for raw in handle:
                line = raw.strip()
                if not line or line.startswith("#"):
                    continue
                if line.startswith("[") and line.endswith("]"):
                    in_section = line == "[Desktop Entry]"
                    continue
                if not in_section or "=" not in line:
                    continue
                key, value = line.split("=", 1)
                key = key.strip()
                if key in ("Name", "Exec", "Type", "NoDisplay", "Hidden"):
                    data.setdefault(key, value.strip())
    except OSError:
        return {}
    return data


def _exec_basename(exec_line):
    for token in str(exec_line or "").split():
        if "=" in token and not token.startswith("/"):
            continue
        name = os.path.basename(token.strip("\"'"))
        if name:
            return name
    return ""


def _home_top_level_names(home):
    """Map lower-case directory names in ~/.config and ~/.local/share to real names."""
    names = {}
    for folder in (".config", ".local/share"):
        base = Path(home) / folder
        try:
            children = list(base.iterdir())
        except OSError:
            continue
        for child in children:
            try:
                if child.is_dir() and not child.name.startswith("."):
                    names.setdefault(folder, {}).setdefault(child.name.lower(), child.name)
            except OSError:
                continue
    return names


def _discover_app_rules(home=None):
    """Build application backup rules for every installed desktop app.

    Desktop entries from the user, system and Flatpak export folders name the
    app; matching folders in ~/.config, ~/.local/share or ~/.var/app supply
    the data paths. Curated rules win, and paths already covered by a curated
    rule are not duplicated.
    """
    home = Path(home or Path.home())
    top = _home_top_level_names(home)
    curated_paths = {
        relative for rule in APP_RULES for relative in rule.get("paths", [])
    }
    curated_ids = {rule["id"] for rule in APP_RULES}
    matched = set(curated_paths)
    rules = {}
    order = []

    def add_rule(rule_id, name, paths):
        existing = rules.get(rule_id)
        if existing is not None:
            for rel in paths:
                if rel not in existing["paths"]:
                    existing["paths"].append(rel)
            existing["description"] = "Application data (" + ", ".join(existing["paths"]) + ")"
            return
        rules[rule_id] = {
            "id": rule_id,
            "name": name,
            "description": "Application data (" + ", ".join(paths) + ")",
            "paths": list(paths),
            "excludes": set(APP_CACHE_EXCLUDES),
            "discovered": True,
        }
        order.append(rule_id)

    for base_rel, is_flatpak in DESKTOP_ENTRY_DIRS:
        base = Path(os.path.expanduser(base_rel)) if base_rel.startswith(("/", "~")) else home / base_rel
        try:
            files = sorted(base.glob("*.desktop"), key=lambda item: item.name)
        except OSError:
            continue
        for desktop in files:
            entry = _desktop_entry(desktop)
            if not entry or entry.get("Type", "Application") != "Application":
                continue
            if entry.get("NoDisplay", "").lower() == "true" or entry.get("Hidden", "").lower() == "true":
                continue
            name = entry.get("Name") or desktop.stem
            flatpak_id = desktop.stem if is_flatpak else ""
            # Steam's Flatpak data holds the whole game library; it is
            # handled by the dedicated Steam backup categories.
            if flatpak_id.lower() == "com.valvesoftware.steam":
                continue
            bin_name = _exec_basename(entry.get("Exec", ""))
            paths = []
            if flatpak_id:
                for rel in (f".var/app/{flatpak_id}/data", f".var/app/{flatpak_id}/config"):
                    if (home / rel).exists():
                        paths.append(rel)
            tokens = {bin_name.lower(), desktop.stem.lower()}
            if "." in desktop.stem:
                tokens.add(desktop.stem.rsplit(".", 1)[-1].lower())
            for token in sorted(token for token in tokens if token):
                for folder, index in top.items():
                    actual = index.get(token)
                    if actual:
                        rel = f"{folder}/{actual}"
                        if (home / rel).exists():
                            paths.append(rel)
            cleaned = []
            for rel in paths:
                matched.add(rel)
                if rel in cleaned or rel in curated_paths:
                    continue
                if any(part.lower() in APP_GAME_DATA_NAMES for part in Path(rel).parts):
                    continue
                cleaned.append(rel)
            if not cleaned:
                continue
            rule_id = _slugify_app_id(flatpak_id or bin_name or desktop.stem or name)
            if rule_id in curated_ids:
                continue
            add_rule(rule_id, name.strip(), cleaned)
    # Apps without a matching desktop entry still keep user data in ~/.config
    # or ~/.local/share (for example GIMP 3, games with their own launchers,
    # and Java/Electron apps). Include those leftover top-level folders so
    # every app with data can be backed up, skipping generic desktop plumbing.
    generic_skip = {
        "autostart", "dconf", "gtk-3.0", "gtk-4.0", "kde.org", "menus",
        "systemd", "pulse", "pipewire", "fontconfig", "gconf", "ibus",
        "fcitx", "fcitx5", "libaccounts-glib", "goa-1.0", "enchant",
        "tracker", "tracker3", "applications", "desktop-directories",
        "icons", "themes", "fonts", "locale", "man", "doc", "mime",
        "sounds", "pixmaps", "policykit-1", "gvfs-metadata", "trash",
        "flatpak", "containers", "waydroid", "baloo", "kio", "kxmlgui5",
        "knotifications6", "plasma", "konsole", "dolphin",         "kde", "steam", "steamapps", "compatdata", "shadercache", "drive_c",
        "umu", "bottles", "lutris", "heroic", "games",
    }
    for folder, index in top.items():
        for lower_name in sorted(index):
            actual = index[lower_name]
            rel = f"{folder}/{actual}"
            if rel in matched or lower_name in generic_skip:
                continue
            if not (home / rel).is_dir():
                continue
            rule_id = _slugify_app_id(actual)
            if rule_id in curated_ids:
                matched.add(rel)
                continue
            add_rule(rule_id, actual, [rel])
            matched.add(rel)
    return [rules[item] for item in order]


def _all_app_rules():
    """Curated rules plus every discovered desktop application."""
    curated = []
    for rule in APP_RULES:
        item = dict(rule)
        item["excludes"] = set(rule.get("excludes") or ())
        curated.append(item)
    try:
        discovered = _discover_app_rules()
    except (OSError, ValueError):
        discovered = []
    known = {rule["id"] for rule in curated}
    for rule in discovered:
        if rule["id"] not in known:
            curated.append(rule)
            known.add(rule["id"])
    return curated


def _app_rule(rule_id):
    rule = next((item for item in _all_app_rules() if item["id"] == rule_id), None)
    if rule is None:
        raise BackupError(f"Unsupported application backup: {rule_id}.")
    return rule


def _app_rule_collected(rule, home):
    collected = []
    for relative in rule["paths"]:
        source = Path(home) / Path(_safe_rel(relative))
        _collect_path_files(source, relative, rule["excludes"], collected)
    return collected


def _scan_path_stats(source, excludes, deadline, max_files):
    """Count files and bytes under one path with hard time and file limits."""
    source = Path(source)
    excluded = {name.lower() for name in excludes} | APP_SCAN_SKIP_NAMES
    total_bytes = 0
    file_count = 0
    truncated = False
    try:
        if not source.exists() or source.is_symlink():
            return 0, 0, False
        if source.is_file():
            return 1, max(0, int(source.stat().st_size)), False
        if not source.is_dir():
            return 0, 0, False
    except OSError:
        return 0, 0, False
    stack = [str(source)]
    while stack:
        if file_count >= max_files or time.monotonic() >= deadline:
            truncated = True
            break
        directory = stack.pop()
        try:
            with os.scandir(directory) as iterator:
                for child in iterator:
                    if file_count >= max_files or time.monotonic() >= deadline:
                        truncated = True
                        break
                    try:
                        if child.is_symlink():
                            continue
                        if child.is_dir(follow_symlinks=False):
                            if child.name.lower() in excluded:
                                continue
                            stack.append(child.path)
                            continue
                        if child.is_file(follow_symlinks=False):
                            info = child.stat(follow_symlinks=False)
                            file_count += 1
                            total_bytes += max(0, int(info.st_size))
                    except OSError:
                        continue
        except OSError:
            continue
        if truncated:
            break
    return file_count, total_bytes, truncated


def _app_scan(settings):
    home = Path.home()
    destination = _user_destination(settings, "apps")
    apps = []
    # The scan only estimates sizes for the picker. Large app folders can
    # hold tens of thousands of files, so cap the whole scan to a few seconds
    # and give each folder a short slice. Backup creation still walks the
    # complete selected rule.
    overall_deadline = time.monotonic() + 8.0
    try:
        rules = _all_app_rules()
    except (OSError, ValueError):
        rules = []
    for rule in rules:
        now = time.monotonic()
        remaining = overall_deadline - now
        targets = []
        for relative in rule["paths"]:
            try:
                targets.append(home / Path(_safe_rel(relative)))
            except BackupError:
                continue
        # Existence is a cheap stat per path, not a result of the bounded
        # size walk. A large folder must stay selectable even when its size
        # measurement hits the time cap or the overall budget is used up.
        exists = False
        for target in targets:
            try:
                if target.exists() and not target.is_symlink():
                    exists = True
                    break
            except OSError:
                continue
        count = 0
        size = 0
        truncated = False
        if remaining <= 0:
            # Not measured at all: only mark it as capped when data exists.
            truncated = exists
        else:
            per_rule_deadline = now + max(0.05, min(0.5, remaining))
            for index, target in enumerate(targets):
                part_count, part_bytes, part_truncated = _scan_path_stats(
                    target, rule["excludes"], per_rule_deadline, 20000,
                )
                count += part_count
                size += part_bytes
                truncated = truncated or part_truncated
                if time.monotonic() >= per_rule_deadline:
                    if index + 1 < len(targets) and exists:
                        truncated = True
                    break
        apps.append(
            {
                "id": rule["id"],
                "name": rule["name"],
                "description": rule["description"],
                "paths": list(rule["paths"]),
                "exists": exists,
                "bytes": size,
                "file_count": count,
                "truncated": truncated,
            }
        )
    apps.sort(key=lambda item: (not item["exists"], item["name"].lower(), item["id"]))
    probe = _nearest_existing(destination)
    try:
        free_bytes = shutil.disk_usage(str(probe)).free if probe.is_dir() else 0
    except OSError:
        free_bytes = 0
    return {
        "apps": apps,
        "available_count": sum(1 for item in apps if item["exists"]),
        "total_count": len(apps),
        "enabled": bool(settings.get("backup_apps_enabled", False)),
        "destination": str(destination),
        "destination_exists": destination.is_dir(),
        "free_bytes": free_bytes,
    }


def _validate_app_manifest_shape(payload):
    if payload.get("category") != "application":
        raise BackupError("not an application backup")
    app_id = payload.get("app_id")
    if not isinstance(app_id, str) or not re.match(r"^[a-z0-9][a-z0-9._-]*$", app_id):
        raise BackupError("application backup has an invalid app id")
    if payload.get("id") != f"app-{app_id}":
        raise BackupError("application backup id is invalid")
    if not isinstance(payload.get("created_at"), str) or not payload["created_at"].strip():
        raise BackupError("application backup is missing its date")


def _backup_app(rule, home, destination, create_destination=True):
    collected = _app_rule_collected(rule, home)
    if not collected:
        raise BackupError(f"No data was found for {rule['name']}.")
    total = sum(int(item.get("size") or 0) for item in collected)
    staging = _staging_directory(destination, f"app-{rule['id']}",
                                 create_destination=create_destination)
    try:
        data_root = staging / "data"
        data_root.mkdir(parents=True, exist_ok=True)
        _log(f"Backing up {rule['name']} ({_fmt_bytes(total)})")
        files, total_bytes = _copy_collected_files(collected, data_root, rule["name"])
        manifest = {
            "format": FORMAT_VERSION,
            "category": "application",
            "status": "complete",
            "id": f"app-{rule['id']}",
            "app_id": rule["id"],
            "name": rule["name"],
            "description": rule["description"],
            "created_at": _utc_now(),
            "size_bytes": total_bytes,
            "file_count": len(files),
            "files": files,
        }
        _write_manifest(staging, manifest)
        _validate_app_manifest_shape(manifest)
        _validate_files_payload(data_root, files, verify_hashes=True)
        final_dir = Path(destination) / f"app-{rule['id']}"
        _publish_backup_dir(staging, final_dir)
        _log(f"Verified and saved {final_dir} ({_fmt_bytes(total_bytes)}).")
    finally:
        if staging.exists():
            shutil.rmtree(staging, ignore_errors=True)


def _apps_backup(settings, app_ids, destination):
    _require_user_category_enabled(settings, "backup_apps_enabled", "Application backups")
    rules = []
    for raw in app_ids:
        rule_id = str(raw).strip()
        if not rule_id:
            continue
        rule = _app_rule(rule_id)
        if rule not in rules:
            rules.append(rule)
    if not rules:
        raise BackupError("No applications were selected for backup.")
    home = Path.home()
    collected_map = {}
    for rule in rules:
        collected = _app_rule_collected(rule, home)
        if not collected:
            continue
        collected_map[rule["id"]] = collected
    if not collected_map:
        raise BackupError("No data was found for the selected applications.")
    total = sum(
        sum(int(item.get("size") or 0) for item in collected)
        for collected in collected_map.values()
    )
    configured = bool(str(settings.get("backup_apps_destination") or "").strip())
    _check_destination_ready(destination, required_bytes=total, system=False,
                             must_exist=configured)
    _log(f"Selected {len(collected_map)} application(s), estimated size {_fmt_bytes(total)}.")
    errors = []
    for rule in rules:
        if rule["id"] not in collected_map:
            _log(f"No data found for {rule['name']}; skipped.")
            continue
        try:
            _backup_app(rule, home, destination, create_destination=not configured)
        except BackupError as exc:
            errors.append(f"{rule['name']}: {exc}")
            _log(f"Could not back up {rule['name']}: {exc}")
    if errors:
        raise BackupError("Some application backups failed: " + " | ".join(errors))


def _apps_restore(settings, backup_id, overwrite, dry_run):
    entry, _destination = _find_backup_entry(settings, "apps", backup_id)
    if entry is None:
        raise BackupError("That application backup was not found.")
    payload, error = _read_manifest(entry)
    if error:
        raise BackupError(f"Cannot restore application backup: {error}.")
    _validate_app_manifest_shape(payload)
    if payload.get("id") != backup_id:
        raise BackupError("Backup id does not match its folder.")
    summary = _restore_files_payload(
        entry / "data", payload["files"], Path.home(), overwrite=overwrite, dry_run=dry_run
    )
    summary["id"] = payload["id"]
    summary["name"] = payload.get("name", "")
    if dry_run:
        return summary
    _log(f"Application data for {summary['name']} restored.")
    return summary


def _delete_user_backup(settings, category, backup_id):
    key = {
        "steam_games": "steam_games",
        "steam_config": "steam_config",
        "apps": "apps",
    }.get(category)
    if key is None:
        raise BackupError("Unknown backup category.")
    expected_category = {
        "steam_games": "steam-game",
        "steam_config": "steam-saves",
        "apps": "application",
    }[category]
    entry, destination = _find_backup_entry(settings, key, backup_id)
    if entry is None:
        raise BackupError("That backup was not found.")
    payload, error = _read_manifest_metadata(entry)
    if error or payload.get("category") != expected_category or payload.get("id") != backup_id:
        raise BackupError("Refusing to delete an unrecognized or invalid backup folder.")
    _fast_delete_path(entry, destination)
    _log(f"Deleted backup {backup_id} from {destination}. Space is freed in the background.")


def _delete_all_user_backups(settings, category):
    """Instantly remove every valid backup of one user category.

    Each folder is renamed out of the way first, so the list clears at once,
    then removed in the background.
    """
    manifest_category = {
        "steam_games": "steam-game",
        "steam_config": "steam-saves",
        "apps": "application",
    }.get(category)
    if manifest_category is None:
        raise BackupError("Unknown backup category.")
    deleted = 0
    bytes_freed = 0
    status_cache = _load_status_cache()
    for destination in _category_destinations(settings, category):
        document = _backup_manifest_documents(
            destination, manifest_category, status_cache=status_cache)
        for record in document["backups"]:
            entry = _backup_entry(destination, record["id"])
            payload, error = _read_manifest_metadata(entry)
            if error or payload.get("category") != manifest_category or payload.get("id") != record["id"]:
                continue
            _fast_delete_path(entry, destination)
            deleted += 1
            bytes_freed += int(record.get("size_bytes") or 0)
    if deleted:
        _save_status_cache(status_cache)
    if not deleted:
        raise BackupError("There are no valid backups to delete.")
    _log(
        f"Deleted {deleted} backup{'' if deleted == 1 else 's'} ({_fmt_bytes(bytes_freed)}). "
        "Space is freed in the background."
    )
    return {"deleted": deleted, "bytes": bytes_freed}



# ── System image commands ────────────────────────────────────────────────────

def _system_backup(reason):
    config = _load_system_config()
    if not config["enabled"]:
        _log("System image backups are disabled; no backup was created.")
        return
    _require_system_write()
    destination = Path(config["destination"])
    deployments = _rpm_ostree_status(use_cache=False)
    booted = _current_booted(deployments)
    checksum = booted["_checksum"]
    if not CHECKSUM_RE.match(checksum):
        raise BackupError("The booted deployment has no valid image checksum; backup cancelled.")
    if not booted["_osname"]:
        raise BackupError("The booted deployment has no OS identity; backup cancelled.")
    existing = _scan_system_backups(destination, deployments, booted)
    duplicate = next((item for item in existing["backups"] if item["checksum"] == checksum), None)
    if duplicate is not None:
        try:
            _pin_deployment(checksum)
        except BackupError as exc:
            _log(f"Image is already recorded, but pinning failed: {exc}")
            raise
        _log(
            f"Image {duplicate['version']} ({checksum[:12]}) is already backed up; "
            "no duplicate backup was created."
        )
        return
    custom_destination = (
        os.path.normpath(str(destination)) != os.path.normpath(str(DEFAULT_SYSTEM_DEST))
    )
    _check_destination_ready(destination, required_bytes=0, system=True, check_ostree=True,
                             must_exist=custom_destination)
    _pin_deployment(checksum)
    staging = None
    published = False
    try:
        staging = _staging_directory(
            destination, "system-image", mode=0o755, create_destination=not custom_destination)
        manifest = _system_manifest_fields(booted, _utc_now())
        _write_manifest(staging, manifest)
        record, error = _validate_system_backup(
            staging, _rpm_ostree_status(use_cache=False), booted
        )
        if error:
            raise BackupError(f"New system image backup failed validation: {error}.")
        final_dir = destination / f"image-{checksum[:16]}"
        _publish_backup_dir(staging, final_dir)
        published = True
        _log(
            f"Saved system image backup {record['version']} from {record['created_at']} "
            f"to {final_dir}."
        )
    except Exception:
        if staging is not None and staging.exists():
            shutil.rmtree(staging, ignore_errors=True)
        if not published:
            try:
                refreshed = _rpm_ostree_status(use_cache=False)
                other_backups = _scan_system_backups(destination, refreshed, booted)["backups"]
                if not any(item["checksum"] == checksum for item in other_backups):
                    _unpin_deployment(checksum)
            except BackupError:
                pass
        raise
    finally:
        if staging is not None and staging.exists():
            shutil.rmtree(staging, ignore_errors=True)
    _prune_system_backups(destination, config["retention"], checksum)
    action = "during update" if reason == "update" else "manually"
    _log(f"System image backup complete ({action}).")


def _delete_system_backup_record(destination, entry_name, checksum, deployment):
    entry = Path(destination) / entry_name
    if deployment is not None and deployment["_pinned"]:
        _unpin_deployment(checksum)
    shutil.rmtree(entry)
    _fsync_dir(destination)
    _invalidate_deployment_cache()


def _prune_system_backups(destination, retention, active_checksum):
    if retention == 0:
        return
    try:
        deployments = _rpm_ostree_status(use_cache=False)
        booted = _current_booted(deployments)
        scan = _scan_system_backups(destination, deployments, booted)
    except BackupError as exc:
        _log(f"Retention cleanup skipped: {exc}")
        return
    backups = list(scan["backups"])
    if len(backups) <= retention:
        return
    backups.sort(key=lambda item: (item.get("created_at") or "", item.get("id") or ""))
    for candidate in list(backups):
        if len(backups) <= retention:
            break
        if candidate["checksum"] == active_checksum or candidate.get("active"):
            continue
        non_active = [item for item in backups if not item.get("active")]
        if len(non_active) <= 1 and candidate in non_active:
            _log(
                "Retention stopped at the only recovery image backup; it was kept."
            )
            break
        try:
            _delete_system_backup_record(
                destination,
                candidate["directory_name"],
                candidate["checksum"],
                _deployment_by_checksum(deployments, candidate["checksum"]),
            )
        except (BackupError, OSError) as exc:
            _log(f"Retention kept {candidate['version']}: {exc}")
            continue
        backups.remove(candidate)
        _log(
            f"Retention removed older backup {candidate['version']} "
            f"({candidate['directory_name']})."
        )


def _system_switch(backup_id):
    _require_system_write()
    config = _load_system_config()
    destination = Path(config["destination"])
    deployments = _rpm_ostree_status(use_cache=False)
    booted = _current_booted(deployments)
    scan = _scan_system_backups(destination, deployments, booted)
    record = next((item for item in scan["backups"] if item["id"] == backup_id), None)
    if record is None:
        invalid = next((item for item in scan["invalid"] if item["name"] == backup_id), None)
        reason = invalid["reason"] if invalid else "backup not found"
        raise BackupError(f"Cannot switch image: {reason}.")
    if record["active"]:
        raise BackupError("That image is already the active image.")
    if not record.get("pinned"):
        _pin_deployment(record["checksum"])
    before_deployments = _rpm_ostree_status(use_cache=False)
    before_staged_targets = {
        item["_checksum"] for item in before_deployments
        if item["_staged"] and not item["_booted"]
    }
    before_count = len(before_deployments)
    _log(
        f"Staging switch to Raptor OS {record['version']} "
        f"({record['checksum'][:12]}) using rpm-ostree deploy."
    )
    result = _run_command([RPM_OSTREE_BIN, "deploy", record["checksum"]], timeout=1800)
    if result.stdout:
        for line in result.stdout.splitlines():
            _log(line)
    if result.stderr:
        for line in result.stderr.splitlines():
            _log(line)
    if result.returncode != 0:
        raise BackupError(
            f"rpm-ostree deploy failed (exit {result.returncode}). "
            "The active image and current boot were not changed."
        )
    _invalidate_deployment_cache()
    refreshed = _rpm_ostree_status(use_cache=False)
    booted_after = _current_booted(refreshed)
    if booted_after["_checksum"] != booted["_checksum"]:
        raise BackupError(
            "The active deployment changed unexpectedly. Do not reboot; run rpm-ostree status."
        )
    new_staged = [
        item for item in refreshed
        if item["_checksum"] == record["checksum"] and not item["_booted"]
        and (
            (item["_staged"] and item["_checksum"] not in before_staged_targets)
            or (
                not item["_staged"] and not item["_pinned"]
                and item["_index"] == 0 and len(refreshed) > before_count
            )
        )
    ]
    if not new_staged:
        raise BackupError(
            "rpm-ostree finished but did not stage a new deployment for the selected image. "
            "The active image was not changed."
        )
    _log(
        f"Switch staged. Restart to boot {record['version']}. "
        "Your active image is unchanged until the restart."
    )


def _system_delete(backup_id, force_last_recovery=False):
    _require_system_write()
    config = _load_system_config()
    destination = Path(config["destination"])
    deployments = _rpm_ostree_status(use_cache=False)
    booted = _current_booted(deployments)
    scan = _scan_system_backups(destination, deployments, booted)
    record = next((item for item in scan["backups"] if item["id"] == backup_id), None)
    if record is None:
        raise BackupError("That system image backup was not found.")
    if record["active"]:
        raise BackupError("The backup for the active image cannot be deleted.")
    non_active = [item for item in scan["backups"] if not item["active"]]
    if len(non_active) == 1 and record in non_active and not force_last_recovery:
        raise BackupError(
            "This is the only recovery image backup. Confirm again to delete the last recovery image."
        )
    _delete_system_backup_record(
        destination,
        record["directory_name"],
        record["checksum"],
        record.get("deployment"),
    )
    _log(f"Deleted system image backup {record['version']} ({record['checksum'][:12]}).")


def _status_json(user_only=False):
    settings = _read_user_settings()
    status_cache = _load_status_cache()
    steam_games = _scan_user_category(settings, "steam_games", status_cache=status_cache)
    steam_config = _scan_user_category(settings, "steam_config", status_cache=status_cache)
    apps = _scan_user_category(settings, "apps", status_cache=status_cache)
    _save_status_cache(status_cache)
    games_bytes = int(steam_games.get("bytes", 0)) + int(steam_config.get("bytes", 0))
    user_total = games_bytes + int(apps.get("bytes", 0))
    result = {
        "steam_games": {
            "enabled": bool(settings.get("backup_steam_games_enabled", False)),
            "destination": steam_games["destination"],
            "destinations": steam_games.get("destinations", [steam_games["destination"]]),
            "destination_exists": steam_games["destination_exists"],
            "backups": steam_games["backups"],
            "invalid": steam_games["invalid"],
            "bytes": steam_games["bytes"],
            "bytes_text": _fmt_bytes(steam_games["bytes"]),
        },
        "steam_config": {
            "enabled": bool(settings.get("backup_steam_config_enabled", False)),
            "destination": steam_config["destination"],
            "destinations": steam_config.get("destinations", [steam_config["destination"]]),
            "destination_exists": steam_config["destination_exists"],
            "backups": steam_config["backups"],
            "invalid": steam_config["invalid"],
            "bytes": steam_config["bytes"],
            "bytes_text": _fmt_bytes(steam_config["bytes"]),
        },
        "apps": {
            "enabled": bool(settings.get("backup_apps_enabled", False)),
            "destination": apps["destination"],
            "destinations": apps.get("destinations", [apps["destination"]]),
            "destination_exists": apps["destination_exists"],
            "backups": apps["backups"],
            "invalid": apps["invalid"],
            "bytes": apps["bytes"],
            "bytes_text": _fmt_bytes(apps["bytes"]),
        },
        "games": {
            "bytes": games_bytes,
            "bytes_text": _fmt_bytes(games_bytes),
            "backup_count": (
                len(steam_games.get("backups") or [])
                + len(steam_config.get("backups") or [])
            ),
            "destination": steam_games["destination"],
            "official_steam_backup_folder": str(_steam_official_backup_dir() or ""),
        },
        "user_total_bytes": user_total,
        "user_total_bytes_text": _fmt_bytes(user_total),
        "user_only": bool(user_only),
    }
    if user_only:
        result["total_bytes"] = user_total
        result["total_bytes_text"] = _fmt_bytes(user_total)
        return result
    system = _scan_system_backups()
    total = int(system.get("bytes", 0)) + games_bytes + int(apps.get("bytes", 0))
    result["system"] = {
        "enabled": system["config"]["enabled"],
        "destination": system["destination"],
        "retention": system["config"]["retention"],
        "destination_exists": system["destination_exists"],
        "backups": system["backups"],
        "invalid": system["invalid"],
        "bytes": system["bytes"],
        "bytes_text": _fmt_bytes(system["bytes"]),
        "pinned_count": system.get("pinned_count", 0),
        "active_checksum": system["active_checksum"],
        "error": system["error"],
    }
    result["total_bytes"] = total
    result["total_bytes_text"] = _fmt_bytes(total)
    result["rpm_ostree_error"] = system["error"]
    return result


# ── CLI ──────────────────────────────────────────────────────────────────────

def _require_confirm(args, action):
    if not getattr(args, "confirm", False):
        raise BackupError(f"Explicit confirmation is required to {action}. Re-run with --confirm.")


def _cmd_status(args):
    print(json.dumps(_status_json(user_only=getattr(args, "user_only", False)),
                     indent=2, sort_keys=True))


def _cmd_user_status(_args):
    print(json.dumps(_status_json(user_only=True), indent=2, sort_keys=True))


def _cmd_path_state(_args):
    print(json.dumps(_path_state(), sort_keys=True))


def _cmd_user_settings(_args):
    print(json.dumps(_read_user_settings(), indent=2, sort_keys=True))


def _cmd_set_user_permission(args):
    key = USER_PERMISSION_KEYS[args.category]
    _write_user_settings({key: _parse_bool(args.enabled, "--enabled")})
    _cmd_user_settings(args)


def _cmd_set_user_destination(args):
    path = args.path.strip()
    if not path:
        raise BackupError("Backup destination cannot be empty.")
    key = USER_DESTINATION_KEYS[args.category]
    settings = _write_user_settings({key: path})
    print(json.dumps(settings, indent=2, sort_keys=True))


def _cmd_update_user_settings(_args):
    try:
        updates = json.loads(sys.stdin.read())
    except ValueError as exc:
        raise BackupError(f"Invalid settings JSON: {exc}.") from exc
    settings = _write_user_settings(updates)
    print(json.dumps(settings, indent=2, sort_keys=True))


def _cmd_set_system_config(args):
    _require_system_write()
    with _locked_file(SYSTEM_CONFIG_FILE):
        config = _load_system_config()
        changed = False
        if args.enabled is not None:
            config["enabled"] = _parse_bool(args.enabled, "--enabled")
            changed = True
        if args.destination is not None:
            destination = _resolve_destination(args.destination, DEFAULT_SYSTEM_DEST)
            config["destination"] = str(destination)
            changed = True
        if args.retention is not None:
            if args.retention < 0 or args.retention > MAX_RETENTION:
                raise BackupError(
                    f"Retention must be between 0 and {MAX_RETENTION} (0 keeps all backups)."
                )
            config["retention"] = args.retention
            changed = True
        if changed:
            config = _save_system_config(config)
    print(json.dumps(config, sort_keys=True))


def _cmd_system_backup(args):
    _require_confirm(args, "back up the system image")
    _system_backup(args.reason)


def _cmd_system_switch(args):
    _require_confirm(args, "switch the system image")
    _system_switch(args.id)


def _cmd_system_delete(args):
    _require_confirm(args, "delete a system image backup")
    _system_delete(args.id, force_last_recovery=args.force_last_recovery)


def _cmd_steam_scan(_args):
    print(json.dumps(_steam_scan(_read_user_settings()), indent=2, sort_keys=True))


def _cmd_steam_backup_games(args):
    _require_confirm(args, "back up Steam games")
    settings = _read_user_settings()
    destination = _user_destination(settings, "steam_games")
    appids = [item.strip() for item in (args.appids or "").split(",") if item.strip()]
    _backup_steam_games(settings, appids, destination)


def _cmd_steam_backup_saves(args):
    _require_confirm(args, "back up Steam saves and configuration")
    settings = _read_user_settings()
    destination = _user_destination(settings, "steam_config")
    _backup_steam_saves(settings, destination)


def _cmd_steam_restore_game(args):
    if not args.dry_run:
        _require_confirm(args, "restore a Steam game")
    settings = _read_user_settings()
    result = _steam_restore_game(settings, args.id, args.overwrite, args.dry_run)
    if args.dry_run:
        print(json.dumps(result, sort_keys=True))


def _cmd_steam_restore_saves(args):
    if not args.dry_run:
        _require_confirm(args, "restore Steam saves and configuration")
    settings = _read_user_settings()
    result = _steam_restore_saves(settings, args.overwrite, args.dry_run)
    if args.dry_run:
        print(json.dumps(result, sort_keys=True))


def _cmd_steam_delete(args):
    _require_confirm(args, "delete a Steam backup")
    settings = _read_user_settings()
    category = "steam_config" if args.id == "saves-config" else "steam_games"
    _delete_user_backup(settings, category, args.id)


def _cmd_steam_open_official_backup(args):
    _steam_open_official_backup(args.appid)


def _cmd_user_delete_all(args):
    _require_confirm(args, "delete saved backups")
    settings = _read_user_settings()
    if args.category == "all":
        categories = ["steam_games", "steam_config", "apps"]
    else:
        categories = [args.category]
    results = {}
    for category in categories:
        try:
            results[category] = _delete_all_user_backups(settings, category)
        except BackupError as exc:
            if args.category == "all" and "no valid backups" in str(exc).lower():
                results[category] = {"deleted": 0, "bytes": 0}
                continue
            raise
    print(json.dumps(results, sort_keys=True))


def _cmd_apps_scan(_args):
    print(json.dumps(_app_scan(_read_user_settings()), indent=2, sort_keys=True))


def _cmd_apps_backup(args):
    _require_confirm(args, "back up application data")
    settings = _read_user_settings()
    destination = _user_destination(settings, "apps")
    raw = (args.app_ids or "").strip()
    if getattr(args, "all", False) or raw.lower() in ("all", "*"):
        home = Path.home()
        app_ids = []
        for rule in _all_app_rules():
            try:
                if _app_rule_collected(rule, home):
                    app_ids.append(rule["id"])
            except BackupError:
                continue
        _log(f"All applications selected: {len(app_ids)} with data to back up.")
    else:
        app_ids = [item.strip() for item in raw.split(",") if item.strip()]
    _apps_backup(settings, app_ids, destination)


def _cmd_apps_restore(args):
    if not args.dry_run:
        _require_confirm(args, "restore application data")
    settings = _read_user_settings()
    result = _apps_restore(settings, args.id, args.overwrite, args.dry_run)
    if args.dry_run:
        print(json.dumps(result, sort_keys=True))


def _cmd_apps_delete(args):
    _require_confirm(args, "delete an application backup")
    settings = _read_user_settings()
    _delete_user_backup(settings, "apps", args.id)


def _build_parser():
    parser = argparse.ArgumentParser(prog="backup-helper", description="Raptor OS backup helper")
    sub = parser.add_subparsers(dest="command", required=True)

    p = sub.add_parser("status", help="Show backup state and storage use as JSON")
    p.add_argument("--user-only", action="store_true",
                   help="Skip system images and only scan games and application backups")
    p.set_defaults(func=_cmd_status)
    sub.add_parser(
        "user-status",
        help="Fast games and application backup status (no rpm-ostree call)",
    ).set_defaults(func=_cmd_user_status)
    sub.add_parser("path-state", help="Lightweight system backup directory state as JSON").set_defaults(
        func=_cmd_path_state
    )
    sub.add_parser("user-settings", help="All user backup settings as JSON").set_defaults(
        func=_cmd_user_settings
    )

    p = sub.add_parser("set-user-permission")
    p.add_argument("category", choices=sorted(USER_PERMISSION_KEYS))
    p.add_argument("--enabled", required=True, choices=["on", "off", "true", "false"])
    p.set_defaults(func=_cmd_set_user_permission)

    p = sub.add_parser("set-user-destination")
    p.add_argument("category", choices=sorted(USER_DESTINATION_KEYS))
    p.add_argument("path")
    p.set_defaults(func=_cmd_set_user_destination)

    sub.add_parser("update-user-settings").set_defaults(func=_cmd_update_user_settings)

    p = sub.add_parser("set-system-config")
    p.add_argument("--enabled", choices=["on", "off", "true", "false"])
    p.add_argument("--destination")
    p.add_argument("--retention", type=int)
    p.set_defaults(func=_cmd_set_system_config)

    p = sub.add_parser("system-backup")
    p.add_argument("--reason", choices=["update", "manual"], default="manual")
    p.add_argument("--confirm", action="store_true")
    p.set_defaults(func=_cmd_system_backup)

    p = sub.add_parser("system-switch")
    p.add_argument("--id", required=True)
    p.add_argument("--confirm", action="store_true")
    p.set_defaults(func=_cmd_system_switch)

    p = sub.add_parser("system-delete")
    p.add_argument("--id", required=True)
    p.add_argument("--confirm", action="store_true")
    p.add_argument("--force-last-recovery", action="store_true")
    p.set_defaults(func=_cmd_system_delete)

    sub.add_parser("steam-scan").set_defaults(func=_cmd_steam_scan)

    p = sub.add_parser("steam-backup-games")
    p.add_argument("--appids", required=True)
    p.add_argument("--confirm", action="store_true")
    p.set_defaults(func=_cmd_steam_backup_games)

    p = sub.add_parser("steam-backup-saves")
    p.add_argument("--confirm", action="store_true")
    p.set_defaults(func=_cmd_steam_backup_saves)

    p = sub.add_parser("steam-restore-game")
    p.add_argument("--id", required=True)
    p.add_argument("--overwrite", action="store_true")
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--confirm", action="store_true")
    p.set_defaults(func=_cmd_steam_restore_game)

    p = sub.add_parser("steam-restore-saves")
    p.add_argument("--overwrite", action="store_true")
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--confirm", action="store_true")
    p.set_defaults(func=_cmd_steam_restore_saves)

    p = sub.add_parser("steam-delete")
    p.add_argument("--id", required=True)
    p.add_argument("--confirm", action="store_true")
    p.set_defaults(func=_cmd_steam_delete)

    p = sub.add_parser("steam-open-official-backup")
    p.add_argument("--appid", required=True)
    p.set_defaults(func=_cmd_steam_open_official_backup)

    p = sub.add_parser("user-delete-all", help="Delete every backup in a user category instantly")
    p.add_argument("--category", required=True,
                   choices=["steam_games", "steam_config", "apps", "all"])
    p.add_argument("--confirm", action="store_true")
    p.set_defaults(func=_cmd_user_delete_all)

    sub.add_parser("apps-scan").set_defaults(func=_cmd_apps_scan)

    p = sub.add_parser("apps-backup")
    p.add_argument("--app-ids")
    p.add_argument("--all", action="store_true", help="Back up every application with data")
    p.add_argument("--confirm", action="store_true")
    p.set_defaults(func=_cmd_apps_backup)

    p = sub.add_parser("apps-restore")
    p.add_argument("--id", required=True)
    p.add_argument("--overwrite", action="store_true")
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--confirm", action="store_true")
    p.set_defaults(func=_cmd_apps_restore)

    p = sub.add_parser("apps-delete")
    p.add_argument("--id", required=True)
    p.add_argument("--confirm", action="store_true")
    p.set_defaults(func=_cmd_apps_delete)
    return parser


def _signal_handler(_signum, _frame):
    raise BackupCancelled()


def main(argv=None):
    signal.signal(signal.SIGTERM, _signal_handler)
    signal.signal(signal.SIGINT, _signal_handler)
    parser = _build_parser()
    args = parser.parse_args(argv)
    try:
        args.func(args)
        return 0
    except BackupCancelled:
        print("Operation cancelled. No incomplete backup was saved.", file=sys.stderr)
        return 130
    except BackupError as exc:
        print(f"Backup error: {exc}", file=sys.stderr)
        return 1
    except TimeoutError as exc:
        print(f"Backup error: {exc}", file=sys.stderr)
        return 1
    except OSError as exc:
        print(f"Backup error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
