#!/usr/bin/env python3
"""Stub GTK/Adw smoke test for the embedded Backup Manager dialog.

No display or GTK libraries are needed. The embedded Update Manager is loaded
with strict stub widgets, queued fake threads, and canned helper JSON. The test
then calls the Backup Manager handlers as the dialog buttons and signals would.
"""

import copy
import json
import os
import sys
import tempfile
import threading
import types
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INSTALL = ROOT / "files" / "scripts" / "raptor-update" / "install.sh"
ACCEPT = -3
sys.dont_write_bytecode = True


class StubWidget:
    """Strict stand-in for the GTK/Adw widgets used by the dialog."""

    def __init__(self, **kwargs):
        self.visible, self.sensitive, self.active, self.value = True, True, False, 0.0
        for key, value in kwargs.items():
            setattr(self, key, value)
        self.children, self.prefixes, self.suffixes = [], [], []
        self.handlers, self.css_classes, self.responses = {}, [], {}
        self.response_appearances = {}
        self.presented = self.closed = self.destroyed = 0
        self.spinner_started = self.spinner_stopped = 0
        self.activatable, self.search_enabled, self.default_size = False, True, None
        self.present_parent = None

    def connect(self, signal, callback, *args, **_kwargs):
        self.handlers.setdefault(signal, []).append((callback, args))
        return len(self.handlers[signal])

    def emit(self, signal, *args):
        results = [cb(self, *args, *extra) for cb, extra in self.handlers.get(signal, [])]
        return results[-1] if results else None

    def add(self, child): self.children.append(child)
    append = add
    def remove(self, child):
        if child in self.children:
            self.children.remove(child)
    def add_prefix(self, widget): self.prefixes.append(widget)
    def add_suffix(self, widget): self.suffixes.append(widget)
    def add_css_class(self, name): self.css_classes.append(name)
    def set_visible(self, value): self.visible = bool(value)
    def get_visible(self): return self.visible
    def set_sensitive(self, value): self.sensitive = bool(value)
    def get_sensitive(self): return self.sensitive
    def set_active(self, value): self.active = bool(value)
    def get_active(self): return self.active
    def set_value(self, value): self.value = float(value)
    def get_value(self): return self.value
    def set_title(self, title): self.title = title
    def set_subtitle(self, subtitle): self.subtitle = subtitle
    def set_label(self, label): self.label = label
    def set_tooltip_text(self, text): self.tooltip = text
    def set_description(self, description): self.description = description
    def set_text(self, text): self.text = text
    def set_activatable(self, value): self.activatable = bool(value)
    def set_valign(self, value): self.valign = value
    def set_numeric(self, value): self.numeric = bool(value)
    def set_search_enabled(self, value): self.search_enabled = bool(value)
    def set_default_size(self, width, height): self.default_size = (width, height)
    def add_response(self, response, label): self.responses[response] = label
    def set_response_appearance(self, response, appearance):
        self.response_appearances[response] = appearance
    def present(self, parent=None):
        self.presented += 1
        self.present_parent = parent
    def close(self): self.closed += 1
    def destroy(self): self.destroyed += 1
    def start(self): self.spinner_started += 1
    def stop(self): self.spinner_stopped += 1
    def grab_focus(self): return True
    def get_path(self): return getattr(self, "path", None)

    @classmethod
    def new_from_icon_name(cls, name): return cls(icon_name=name)


class StubSpinButton(StubWidget):
    @classmethod
    def new_with_range(cls, _low, _high, _step):
        return cls()


class StubFileDialog(StubWidget):
    available, next_folder = True, None

    def __init__(self, **kwargs):
        if not type(self).available:
            raise RuntimeError("file dialog unavailable")
        super().__init__(**kwargs)
        self.result_file = None

    def select_folder(self, _parent, _cancellable, callback):
        self.result_file = StubWidget(path=str(type(self).next_folder))
        callback(self, object())

    def select_folder_finish(self, _result):
        return self.result_file


class StubFileChooserNative(StubWidget):
    next_path = None

    @classmethod
    def new(cls, title, *_args):
        return cls(title=title)

    def get_file(self):
        return StubWidget(path=str(type(self).next_path)) if type(self).next_path else None

    def show(self):
        self.emit("response", ACCEPT)


class StubGLib:
    def __init__(self):
        self.idle, self.timeouts, self.next_token = [], {}, 0

    def idle_add(self, callback, *args):
        self.idle.append((callback, args))
        self.next_token += 1
        return self.next_token

    def timeout_add(self, _delay, callback):
        self.next_token += 1
        self.timeouts[self.next_token] = callback
        return self.next_token

    def source_remove(self, token):
        self.timeouts.pop(token, None)
        return True

    def run_timeouts(self):
        while self.timeouts:
            _token, callback = self.timeouts.popitem()
            callback()


class StubThread:
    def __init__(self, owner, target=None, args=(), kwargs=None, daemon=None):
        self.owner, self.target = owner, target
        self.args, self.kwargs = tuple(args or ()), dict(kwargs or {})
        self.daemon = daemon

    def start(self): self.owner.pending.append(self)


class StubThreading:
    Lock = threading.Lock

    def __init__(self): self.pending = []

    def Thread(self, target=None, args=(), kwargs=None, daemon=None):
        return StubThread(self, target, args, kwargs, daemon)


class FakeProc:
    def __init__(self, rc=0):
        self.returncode, self.stdout = rc, None

    def wait(self, **_kwargs): return self.returncode


class StubSubprocess:
    PIPE, STDOUT = -1, -2

    def __init__(self):
        self.popen_calls, self.rc = [], 0

    def Popen(self, args, **kwargs):
        self.popen_calls.append({"args": list(args), "kwargs": kwargs})
        return FakeProc(self.rc)

    @staticmethod
    def run(*_args, **_kwargs): raise AssertionError("unexpected subprocess.run call")


def extract_embedded_gui():
    text = INSTALL.read_text(encoding="utf-8")
    marker = "cat << 'PYEOF' > /usr/bin/raptor-update\n"
    start = text.index(marker) + len(marker)
    return text[start:text.index("\nPYEOF\n", start)]


def make_fixtures(home, lib_one, lib_two, destination, saves_destination, apps_destination):
    system = {
        "enabled": True, "retention": 3, "destination": "/var/lib/raptor/backups/system-images",
        "destination_exists": True, "bytes": 800, "pinned_count": 1,
        "active_checksum": "c" * 64, "error": "",
        "backups": [
            {"id": "c" * 64, "checksum": "c" * 64, "version": "3.0", "image_date": "2026-12-19",
             "created_at": "2026-12-20T10:00:00Z", "active": True, "pinned": True},
            {"id": "b" * 64, "checksum": "b" * 64, "version": "2.9", "image_date": "2026-12-09",
             "created_at": "2026-12-10T10:00:00Z", "active": False, "pinned": True},
        ],
        "invalid": [{"name": "image-bad", "reason": "corrupt manifest"}],
    }
    status = {
        "total_bytes": 5_000_800, "system": system,
        "steam_games": {
            "enabled": True, "destination": destination, "destination_exists": True,
            "bytes": 2_000_000, "invalid": [],
            "backups": [{"id": "game-730", "appid": "730", "name": "Counter-Strike 2",
                         "created_at": "2026-12-21T10:00:00Z", "file_count": 2, "size_bytes": 2_000_000}],
        },
        "steam_config": {
            "enabled": False, "destination": saves_destination, "destination_exists": False,
            "bytes": 0, "backups": [], "invalid": [],
        },
        "apps": {
            "enabled": True, "destination": apps_destination, "destination_exists": True,
            "bytes": 3_000_000, "invalid": [],
            "backups": [{"id": "app-raptor-music", "app_id": "raptor-music", "name": "Raptor Music",
                         "created_at": "2026-12-22T10:00:00Z", "file_count": 3, "size_bytes": 3_000_000}],
        },
    }
    steam = {
        "steam_found": True, "destination": destination, "saves_destination": saves_destination,
        "free_bytes": 10_000_000, "saves_free_bytes": 9_000_000,
        "libraries": [
            {"path": lib_one, "appids": ["730"], "game_count": 1, "bytes": 1024},
            {"path": lib_two, "appids": ["440"], "game_count": 1, "bytes": 2048},
        ],
        "games": [
            {"appid": "730", "name": "Counter-Strike 2", "library": lib_one, "bytes": 1024, "file_count": 2},
            {"appid": "440", "name": "Team Fortress 2", "library": lib_two, "bytes": 2048, "file_count": 3},
        ],
        "saves": {"available": True, "file_count": 4, "bytes": 500},
    }
    apps = {
        "destination": apps_destination, "free_bytes": 10_000_000,
        "apps": [
            {"id": "raptor-music", "name": "Raptor Music", "description": "Music library and settings",
             "paths": [".local/share/raptor-music"], "bytes": 3072, "file_count": 3, "exists": True},
            {"id": "raptor-tasks", "name": "Raptor Tasks", "description": "Task data",
             "paths": [".local/share/raptor-tasks"], "bytes": 0, "file_count": 0, "exists": False},
        ],
    }
    dry = {
        ("steam-restore-game", "--id", "game-730", "--dry-run"): {
            "id": "game-730", "target": str(home / ".steam/steam/steamapps/common/CS2"),
            "exists": True, "files": 2, "size_bytes": 2048, "newer_count": 2, "needs_overwrite": True,
        },
        ("steam-restore-saves", "--dry-run"): {
            "target": lib_one, "total": 5, "to_restore": 4, "identical": 1,
            "newer_count": 1, "conflict_count": 2, "needs_overwrite": True,
        },
        ("apps-restore", "--id", "app-raptor-music", "--dry-run"): {
            "total": 3, "to_restore": 2, "identical": 1,
            "newer_count": 1, "conflict_count": 2, "needs_overwrite": True,
        },
    }
    return status, steam, apps, dry


def main():
    checks = 0

    def check(condition, message):
        nonlocal checks
        if not condition:
            raise AssertionError(message)
        checks += 1

    glib, alerts, prefs_windows = StubGLib(), [], []

    class StubAlertDialog(StubWidget):
        def __init__(self, **kwargs):
            super().__init__(**kwargs)
            alerts.append(self)

    class StubPreferencesWindow(StubWidget):
        def __init__(self, **kwargs):
            super().__init__(**kwargs)
            prefs_windows.append(self)

    Gtk = types.SimpleNamespace(
        Box=StubWidget, Button=StubWidget, Label=StubWidget, Image=StubWidget,
        Spinner=StubWidget, SpinButton=StubSpinButton, CheckButton=StubWidget,
        FileDialog=StubFileDialog, FileChooserNative=StubFileChooserNative,
        Orientation=types.SimpleNamespace(HORIZONTAL=0, VERTICAL=1),
        Align=types.SimpleNamespace(CENTER=3),
        ResponseType=types.SimpleNamespace(ACCEPT=ACCEPT),
        FileChooserAction=types.SimpleNamespace(SELECT_FOLDER=2),
    )
    Adw = types.SimpleNamespace(
        Application=StubWidget, ApplicationWindow=StubWidget,
        PreferencesWindow=StubPreferencesWindow, PreferencesPage=StubWidget,
        PreferencesGroup=StubWidget, ActionRow=StubWidget, SwitchRow=StubWidget,
        AlertDialog=StubAlertDialog, MessageDialog=StubAlertDialog,
        ResponseAppearance=types.SimpleNamespace(SUGGESTED="suggested", DESTRUCTIVE="destructive"),
    )
    Gio = types.SimpleNamespace(
        ApplicationFlags=types.SimpleNamespace(HANDLES_COMMAND_LINE=1),
    )
    gi_module, repository = types.ModuleType("gi"), types.ModuleType("gi.repository")
    gi_module.require_version = lambda *_args: None
    repository.Gtk, repository.Adw, repository.GLib, repository.Gio = Gtk, Adw, glib, Gio
    gi_module.repository = repository
    sys.modules["gi"], sys.modules["gi.repository"] = gi_module, repository

    with tempfile.TemporaryDirectory(prefix="raptor-gui-smoke-") as temp_dir:
        temp = Path(temp_dir)
        state_home, home = temp / "state", temp / "home"
        state_home.mkdir()
        home.mkdir()
        old_env = {key: os.environ.get(key) for key in ("XDG_STATE_HOME", "HOME")}
        os.environ["XDG_STATE_HOME"], os.environ["HOME"] = str(state_home), str(home)
        try:
            helper_file = temp / "fake-backup-helper"
            helper_file.write_text("#!/bin/sh\n", encoding="utf-8")
            helper_file.chmod(0o755)
            ns = {"__name__": "raptor_update_gui_smoke"}
            shared_dir = str(ROOT / "files" / "scripts" / "raptor-update")
            sys.path.insert(0, shared_dir)
            try:
                exec(compile(extract_embedded_gui(), str(INSTALL), "exec"), ns)  # noqa: S102
            finally:
                if shared_dir in sys.path:
                    sys.path.remove(shared_dir)
            threading_stub, subprocess_stub = StubThreading(), StubSubprocess()
            ns["threading"], ns["subprocess"], ns["GLib"] = threading_stub, subprocess_stub, glib
            ns["BACKUP_HELPER"] = str(helper_file)

            def pump():
                for _ in range(100):
                    worked = False
                    while threading_stub.pending:
                        thread = threading_stub.pending.pop(0)
                        worked = True
                        assert thread.target is not None
                        thread.target(*thread.args, **thread.kwargs)
                    while glib.idle:
                        callback, args = glib.idle.pop(0)
                        worked = True
                        callback(*args)
                    if not worked:
                        return
                raise AssertionError("stub queue did not settle")

            lib_one = str(home / ".steam" / "steam")
            lib_two = str(temp / "SteamLibrary")
            destination = str(home / "Raptor-Backups" / "steam-games")
            saves_destination = str(home / "Raptor-Backups" / "steam-config")
            apps_destination = str(home / "Raptor-Backups" / "apps")
            status_data, steam_scan, apps_scan, dry_fixtures = make_fixtures(
                home, lib_one, lib_two, destination, saves_destination, apps_destination)
            settings_file = state_home / "raptor-update" / "settings.json"
            path_exists, path_timeouts, helper_calls, privileged_calls = [True], [], [], []
            privileged_rc, stream_rc, stopped = [0], [0], []
            console, status_calls, reboot_calls = [], [], []
            settings_defaults = {
                "show_whats_new_on_boot": True,
                "backup_steam_games_enabled": False,
                "backup_steam_config_enabled": False,
                "backup_apps_enabled": False,
                "backup_steam_games_destination": "",
                "backup_steam_config_destination": "",
                "backup_apps_destination": "",
                "backup_steam_selected_games": [],
                "backup_steam_selected_libraries": [],
                "backup_apps_selected": [],
            }

            def saved_settings():
                saved = copy.deepcopy(settings_defaults)
                if settings_file.exists():
                    loaded = json.loads(settings_file.read_text(encoding="utf-8"))
                    if isinstance(loaded, dict):
                        saved.update(loaded)
                return saved

            def helper_output(args, **kwargs):
                key = tuple(args)
                helper_calls.append(key)
                if key == ("path-state",):
                    path_timeouts.append(kwargs.get("timeout"))
                    return {"system_destination_exists": path_exists[0],
                            "system_manifest_count": 2 if path_exists[0] else 0}, ""
                if key == ("user-settings",):
                    return saved_settings(), ""
                if key == ("status",):
                    data = copy.deepcopy(status_data)
                    saved = saved_settings()
                    for section, pref_key, default in (
                        ("steam_games", "backup_steam_games_destination", destination),
                        ("steam_config", "backup_steam_config_destination", saves_destination),
                        ("apps", "backup_apps_destination", apps_destination),
                    ):
                        dest = saved.get(pref_key) or default
                        data[section]["destination"] = dest
                        data[section]["destination_exists"] = Path(dest).is_dir()
                    return data, ""
                if key == ("steam-scan",):
                    return copy.deepcopy(steam_scan), ""
                if key == ("apps-scan",):
                    return copy.deepcopy(apps_scan), ""
                if key in dry_fixtures:
                    return copy.deepcopy(dry_fixtures[key]), ""
                return None, f"unexpected helper command: {' '.join(key)}"

            def helper_write(args, payload=None, **kwargs):
                key = tuple(args)
                helper_calls.append(key)
                saved = saved_settings()
                if key[:1] == ("set-user-permission",) and len(key) == 4 and key[2] == "--enabled":
                    section, state = key[1], key[3]
                    if section not in ("steam_games", "steam_config", "apps") or state not in ("on", "off"):
                        return f"invalid permission command: {' '.join(key)}"
                    saved[f"backup_{section}_enabled"] = state == "on"
                elif key[:1] == ("set-user-destination",) and len(key) == 3:
                    section = key[1]
                    if section not in ("steam_games", "steam_config", "apps"):
                        return f"invalid destination command: {' '.join(key)}"
                    saved[f"backup_{section}_destination"] = key[2]
                elif key == ("update-user-settings",) and isinstance(payload, dict):
                    saved.update(payload)
                else:
                    return f"unexpected helper write: {' '.join(key)}"
                settings_file.parent.mkdir(parents=True, exist_ok=True)
                settings_file.write_text(json.dumps(saved, indent=2), encoding="utf-8")
                return ""

            def fake_run_privileged(helper_path, args=None):
                args = list(args or [])
                privileged_calls.append({"helper": helper_path, "args": args})
                rc = privileged_rc[0]
                if rc == 0 and args[:1] == ["set-system-config"] and len(args) >= 3:
                    if args[1] == "--enabled":
                        status_data["system"]["enabled"] = args[2] == "on"
                    elif args[1] == "--retention":
                        status_data["system"]["retention"] = int(args[2])
                    elif args[1] == "--destination":
                        status_data["system"]["destination"] = args[2]
                        status_data["system"]["destination_exists"] = Path(args[2]).is_dir()
                return FakeProc(rc)

            def fake_stream_process(_proc, emit, **_kwargs):
                emit("fake helper output\n")
                return stream_rc[0]

            def fake_stop_process_group(proc):
                stopped.append(proc)

            ns["run_privileged"] = fake_run_privileged
            ns["stream_process"] = fake_stream_process
            ns["_stop_process_group"] = fake_stop_process_group

            window = object.__new__(ns["RaptorUpdateWindow"])
            for name, value in {
                "_destroyed": False, "_update_running": False, "_rollback_running": False,
                "_backup_running": False, "_backup_cancel_requested": False,
                "_backup_active_proc": None, "_backup_dialog": None,
                "_backup_status_data": {}, "_steam_scan_data": {}, "_apps_scan_data": {},
                "_backup_path_state": {}, "_backup_poll_busy": False,
                "_backup_status_refresh_pending": False, "_backup_syncing_ui": False,
                "_backup_syncing_scan": False, "_backup_operation_label": "",
                "_backup_retention_timeout": None, "_backup_folder_native": None,
                "_steam_selected_appids": [], "_apps_selected_ids": [],
                "_check_generation": 0, "_ostree_has_update": False, "_flatpak_has_update": False,
                "_backup_proc_lock": threading.Lock(), "_backup_write_lock": threading.Lock(),
                "_backup_pending_toggles": set(), "_backup_capture_busy": set(),
                "_selection_save_lock": threading.Lock(), "_selection_pending": {},
                "_selection_save_running": False, "_show_boot_enabled": True,
                "_show_boot_saving": False, "_show_boot_touched": False,
                "_backup_rows": {}, "_backup_row_buttons": {}, "_steam_game_checks": {},
                "_steam_library_checks": {}, "_steam_game_meta": {}, "_apps_checks": {},
                "_apps_meta": {},
            }.items():
                setattr(window, name, value)
            window.backup_btn = StubWidget(label="Backup Manager")
            window.switch_image_btn = StubWidget(label="Switch Image")
            window.switch_image_btn.set_visible(False)
            window.backup_summary_row = StubWidget(title="Backups", subtitle="")
            window.show_boot_btn = StubWidget(label="Show on boot")
            window.subtitle, window.check_spinner, window.flatpak_spinner = (
                StubWidget(), StubWidget(), StubWidget())
            window._append_console = console.append
            window._append_log = console.append
            window._set_status = lambda *args, **kwargs: status_calls.append((args, kwargs))
            window._show_reboot_button = lambda: reboot_calls.append(True)
            window._backup_helper_output = helper_output
            window._backup_helper_write = helper_write

            def last_alert():
                check(bool(alerts), "expected an AlertDialog")
                return alerts[-1]

            def confirm_response(response="go"):
                last_alert().emit("response", response)

            def last_user_args():
                return subprocess_stub.popen_calls[-1]["args"][1:]

            def set_switch(switch, active):
                switch.set_active(active)
                switch.emit("notify::active", None)

            expected_groups = {
                "Backup Operation", "System Images", "Steam Games",
                "Detected Steam Libraries", "Saved Steam Game Backups",
                "Steam Saves & Configuration", "Saved Steam Saves & Configuration",
                "Application Backups", "Supported Application Data",
                "Saved Application Backups", "Backup Storage",
            }

            # Conditional slot button updates from the path-state poll.
            window._apply_backup_path_state(None)
            check(window.backup_btn.visible and not window.switch_image_btn.visible, "absent backup folder shows Backup Manager")
            check(window._backup_path_poll_tick() is True and window._backup_poll_busy is True, "poll tick should schedule a check")
            pump()
            check(not window.backup_btn.visible and window.switch_image_btn.visible, "existing backup folder shows Switch Image")
            path_exists[0] = False
            window._backup_path_poll_tick()
            pump()
            check(window.backup_btn.visible and not window.switch_image_btn.visible, "removed backup folder restores Backup Manager")
            path_exists[0] = True
            window._backup_path_poll_tick()
            pump()
            check(("path-state",) in helper_calls and bool(path_timeouts)
                  and all(timeout == 4 for timeout in path_timeouts), "polling uses lightweight path-state")

            # Open and build the dialog through the real handler.
            window.on_backup_manager_clicked()
            pump()
            check(window._backup_dialog is not None and window._backup_dialog.title == "Backup Manager", "Backup Manager dialog should open")
            check(prefs_windows[-1].presented == 1, "dialog should be presented")
            page_groups = {group.title for group in window._backup_dialog.children[0].children}
            check(expected_groups <= page_groups, f"dialog groups missing: {expected_groups - page_groups}")
            check(window.sys_switch.active and window.steam_games_switch.active and not window.steam_saves_switch.active and window.apps_switch.active, "switches should follow status")
            check(window.sys_retention_spin.get_value() == 3.0, "retention should follow status")
            check("800 B manifest data · 1 pinned image(s)" in window.sys_usage_row.subtitle, "system usage shows manifest bytes and pinned count")
            check("existing OSTree data not counted" in window.storage_rows["system"].subtitle, "system storage explains pinned deployment data")
            check(window.storage_rows["total"].subtitle == ns["_fmt_backup_bytes"](5_000_800), "combined storage total should match summed bytes")
            check("Enabled:" in window.backup_summary_row.subtitle and "Backup storage:" in window.backup_summary_row.subtitle, "summary shows enabled categories and storage")
            check(len(window._backup_row_buttons["system"]) == 2 and len(window._backup_row_buttons["steam_games"]) == 2 and len(window._backup_row_buttons["apps"]) == 2, "backup rows should have their action buttons")
            check(any("Unusable backup: image-bad" in getattr(row, "title", "") for row in window._backup_rows["sys_backups"]), "invalid system backup should be listed unusable")
            check(window.sys_backup_btn.sensitive and not window.steam_backup_games_btn.sensitive, "backup controls should reflect enabled flags and selection")

            # A refresh requested during a status read must run after it finishes.
            window._backup_capture_busy.add("status")
            window._load_backup_status_async()
            check(window._backup_status_refresh_pending, "busy refresh should be remembered")
            window._on_backup_status_loaded(copy.deepcopy(status_data), "")
            pump()
            check(not window._backup_status_refresh_pending, "pending refresh should clear")

            # User toggle persists settings off the UI thread without deleting backups.
            set_switch(window.steam_saves_switch, True)
            check(window.steam_saves_switch.sensitive is False and "steam_config" in window._backup_pending_toggles, "user switch locks while saving")
            pump()
            saved = json.loads(settings_file.read_text(encoding="utf-8"))
            check(saved["backup_steam_config_enabled"] is True and saved["backup_apps_enabled"] is False and saved["backup_steam_games_enabled"] is False, "category toggle saves only its own setting")
            check(window.steam_saves_switch.sensitive and "steam_config" not in window._backup_pending_toggles, "user switch unlocks after saving")
            check("Steam saves" in window.backup_summary_row.subtitle, "summary updates after a toggle")
            set_switch(window.steam_saves_switch, False)
            pump()
            saved = json.loads(settings_file.read_text(encoding="utf-8"))
            check(saved["backup_steam_config_enabled"] is False and window._backup_status_data["steam_config"]["backups"] == [], "disabling keeps existing backups")
            check("disabled. Existing backups were kept" in window.backup_op_row.subtitle, "disable message says backups are kept")

            # A failed helper write rolls the switch back and reports the error.
            window._backup_helper_write = lambda *_args, **_kwargs: "disk full"
            set_switch(window.steam_saves_switch, True)
            pump()
            check(
                not window.steam_saves_switch.active and window.steam_saves_switch.sensitive
                and "Could not save" in window.backup_op_row.subtitle
                and "disk full" in window.backup_op_row.subtitle,
                "failed user toggle rolls back and reports the helper error",
            )
            window._backup_helper_write = helper_write

            # System toggle uses the privileged helper and rolls back on failure.
            privileged_rc[0] = 1
            set_switch(window.sys_switch, False)
            check(window.sys_switch.sensitive is False, "switch locks while saving")
            pump()
            privileged_rc[0] = 0
            check(privileged_calls[-1]["helper"] == ns["BACKUP_HELPER"] and privileged_calls[-1]["args"] == ["set-system-config", "--enabled", "off"], "system toggle uses the backup helper")
            check(window.sys_switch.active and window.sys_switch.sensitive and "Could not save system backup setting" in window.backup_op_row.subtitle, "failed system toggle rolls back and reports the error")
            set_switch(window.sys_switch, False)
            pump()
            check(not window.sys_switch.active and "disabled. Existing backups were kept" in window.backup_op_row.subtitle, "successful system toggle turns off and keeps backups")
            set_switch(window.sys_switch, True)
            pump()
            check(window.sys_switch.active and "System image backups enabled" in window.backup_op_row.subtitle, "successful system toggle turns on future update backups")

            # Retention uses a debounce timer before saving.
            window.sys_retention_spin.set_value(5)
            window.sys_retention_spin.emit("value-changed")
            check(bool(glib.timeouts), "retention change schedules a debounce")
            glib.run_timeouts()
            pump()
            check(privileged_calls[-1]["args"] == ["set-system-config", "--retention", "5"] and any("retention set to 5" in line for line in console), "retention saves through the helper")
            check(window._backup_dialog.emit("close-request") is False and window._backup_dialog is None, "dialog close signal should release the dialog")
            window.on_backup_manager_clicked()
            pump()

            # Folder pickers: native FileDialog path and FileChooserNative fallback.
            steam_pick, config_pick = temp / "steam-games-pick", temp / "steam-config-pick"
            steam_pick.mkdir()
            config_pick.mkdir()
            StubFileDialog.next_folder = steam_pick
            window._choose_backup_folder("steam_games")
            pump()
            saved = json.loads(settings_file.read_text(encoding="utf-8"))
            check(saved["backup_steam_games_destination"] == str(steam_pick), "folder dialog saves the Steam games destination")
            check(str(steam_pick) in window.steam_dest_row.subtitle, "destination row should show the saved folder")
            StubFileDialog.available = False
            StubFileChooserNative.next_path = config_pick
            window._choose_backup_folder("steam_config")
            pump()
            StubFileDialog.available = True
            saved = json.loads(settings_file.read_text(encoding="utf-8"))
            check(saved["backup_steam_config_destination"] == str(config_pick), "native folder picker fallback saves the destination")

            # Destination saving validates folders; the status fixture follows settings.
            custom_dest = temp / "custom-backup-dest"
            custom_dest.mkdir()
            window._apply_backup_destination("apps", str(custom_dest))
            pump()
            saved = json.loads(settings_file.read_text(encoding="utf-8"))
            check(saved["backup_apps_destination"] == str(custom_dest) and str(custom_dest) in window.apps_dest_row.subtitle, "user destination should save and show in the dialog")
            window._apply_backup_destination("system", str(custom_dest))
            pump()
            check(privileged_calls[-1]["args"] == ["set-system-config", "--destination", str(custom_dest)], "system destination saves through the helper")
            before_bad = settings_file.read_text(encoding="utf-8")
            window._apply_backup_destination("apps", str(temp / "missing-folder"))
            check(settings_file.read_text(encoding="utf-8") == before_bad and "not an accessible writable folder" in window.backup_op_row.subtitle, "invalid destination is reported and not saved")

            # Steam scan populates libraries and games; selection persists.
            window._on_steam_scan_clicked()
            pump()
            check(("steam-scan",) in helper_calls and len(window._steam_game_checks) == 2 and len(window._steam_library_checks) == 2, "Steam scan lists both libraries and games")
            check("4 file(s)" in window.steam_saves_info_row.subtitle, "Steam scan shows the saves estimate")
            second_lib = window._steam_library_checks[lib_two]["check"]
            second_lib.set_active(True)
            second_lib.emit("toggled")
            pump()
            saved = json.loads(settings_file.read_text(encoding="utf-8"))
            check(saved["backup_steam_selected_games"] == ["440"] and saved["backup_steam_selected_libraries"] == [lib_two] and "1 game(s) selected" in window.steam_selection_row.subtitle, "library selection chooses its games and persists")
            window._steam_game_checks["730"].set_active(True)
            window._steam_game_checks["730"].emit("toggled")
            pump()
            check("2 game(s) selected" in window.steam_selection_row.subtitle and window.steam_backup_games_btn.sensitive, "individual game selection updates the estimate")
            window.steam_backup_games_btn.emit("clicked")
            dialog = last_alert()
            check(dialog.heading == "Back up Steam games?" and "Estimated backup size" in dialog.body and "Available free space" in dialog.body, "Steam games confirmation shows size and free space")
            confirm_response("go")
            check(window._backup_running and window.backup_cancel_btn.visible, "confirmed backup starts with Cancel visible")
            pump()
            check(last_user_args() == ["steam-backup-games", "--appids", "730,440", "--confirm"], "Steam games backup passes selected app ids")
            check(not window._backup_running and not window.backup_cancel_btn.visible and any("fake helper output" in line for line in console), "completed backup clears running controls and logs output")

            # Steam saves category can be enabled and backed up separately.
            set_switch(window.steam_saves_switch, True)
            pump()
            check(window.steam_backup_saves_btn.sensitive, "Steam saves backup enables after its switch")
            window.steam_backup_saves_btn.emit("clicked")
            dialog = last_alert()
            check(dialog.heading == "Back up Steam saves and configuration?" and "caches are excluded" in dialog.body, "Steam saves confirmation explains exclusions")
            confirm_response("go")
            pump()
            check(last_user_args() == ["steam-backup-saves", "--confirm"], "Steam saves backup calls steam-backup-saves")

            # Application scan and selective backup.
            window._on_apps_scan_clicked()
            pump()
            check(("apps-scan",) in helper_calls and len(window._apps_checks) == 2 and window._apps_checks["raptor-tasks"].sensitive is False, "app scan lists supported apps and disables missing ones")
            window._apps_checks["raptor-music"].set_active(True)
            window._apps_checks["raptor-music"].emit("toggled")
            pump()
            saved = json.loads(settings_file.read_text(encoding="utf-8"))
            check(saved["backup_apps_selected"] == ["raptor-music"] and window.apps_backup_btn.sensitive, "selected application persists and enables backup")
            window.apps_backup_btn.emit("clicked")
            dialog = last_alert()
            check(dialog.heading == "Back up application data?" and "Caches and temporary files are excluded" in dialog.body, "apps confirmation explains exclusions")
            confirm_response("go")
            pump()
            check(last_user_args() == ["apps-backup", "--app-ids", "raptor-music", "--confirm"], "apps backup passes selected application ids")

            # Restore dry-run handlers warn about newer data before overwrite.
            window._confirm_steam_game_restore("game-730", "Counter-Strike 2")
            pump()
            dialog = last_alert()
            check(dialog.heading == "Restore Steam game?" and "2 existing file(s) are newer" in dialog.body and dialog.response_appearances.get("go") == "destructive", "game restore warns about newer files before overwrite")
            confirm_response("go")
            pump()
            check(last_user_args() == ["steam-restore-game", "--id", "game-730", "--confirm", "--overwrite"], "game restore passes overwrite after confirmation")
            window._confirm_steam_saves_restore()
            pump()
            dialog = last_alert()
            check(dialog.heading == "Restore Steam saves and configuration?" and "2 existing file(s) differ" in dialog.body and "1 existing file(s) are newer" in dialog.body, "saves restore reports conflicts and newer files")
            confirm_response("go")
            pump()
            check(last_user_args() == ["steam-restore-saves", "--confirm", "--overwrite"], "saves restore passes overwrite after confirmation")
            window._confirm_apps_restore("app-raptor-music", "Raptor Music")
            pump()
            dialog = last_alert()
            check(dialog.heading == "Restore application data?" and "1 existing file(s) are newer" in dialog.body and "2 existing file(s) differ" in dialog.body and dialog.responses.get("go") == "Overwrite and Restore", "app restore reports conflicts and newer files")
            confirm_response("go")
            pump()
            check(last_user_args() == ["apps-restore", "--id", "app-raptor-music", "--confirm", "--overwrite"], "app restore passes overwrite after confirmation")

            # System switch and delete confirmations use the privileged helper.
            window._confirm_system_switch("b" * 64, "2.9")
            dialog = last_alert()
            check(dialog.heading == "Switch system image?" and "rpm-ostree deploy" in dialog.body, "system switch confirmation names the deployment tool")
            confirm_response("go")
            pump()
            check(privileged_calls[-1]["args"] == ["system-switch", "--id", "b" * 64, "--confirm"] and reboot_calls and status_calls and "restart" in window.subtitle.text, "staged switch exposes the reboot action")
            window._confirm_system_delete("b" * 64, "2.9")
            dialog = last_alert()
            check(dialog.heading == "Delete system image backup?" and "only recovery image backup" in dialog.body and dialog.response_appearances.get("go") == "destructive", "last recovery delete warns and asks for confirmation")
            confirm_response("go")
            pump()
            check(privileged_calls[-1]["args"] == ["system-delete", "--id", "b" * 64, "--confirm", "--force-last-recovery"], "last recovery delete passes the extra flag")
            window._confirm_user_delete("apps", "app-raptor-music", "Raptor Music")
            dialog = last_alert()
            check(dialog.heading == "Delete backup?" and dialog.response_appearances.get("go") == "destructive", "user delete asks for destructive confirmation")
            confirm_response("go")
            pump()
            check(last_user_args() == ["apps-delete", "--id", "app-raptor-music", "--confirm"], "user delete calls apps-delete")

            # Failure alerts and cancellation reset the dialog state.
            stream_rc[0] = 1
            window._start_backup_operation(
                "Backing up test", ["apps-backup", "--app-ids", "raptor-music", "--confirm"],
                privileged=False, kind="apps-backup")
            pump()
            stream_rc[0] = 0
            check(last_alert().heading == "Backing up test failed" and "failed" in window.backup_op_row.subtitle, "failed helper run shows an alert and updates the row")
            stream_rc[0] = -15
            window._start_backup_operation(
                "Backing up cancelled test",
                ["apps-backup", "--app-ids", "raptor-music", "--confirm"],
                privileged=False, kind="apps-backup")
            window._cancel_backup_operation()
            check(window._backup_cancel_requested and not window.backup_cancel_btn.sensitive, "cancel marks the operation and disables Cancel")
            pump()
            stream_rc[0] = 0
            check(bool(stopped) and any("cancelled. No incomplete backup was kept." in line for line in console) and not window._backup_running and not window.backup_cancel_btn.visible, "cancelled operation stops the process and clears running controls")

            # Removed directory updates the slot directly; Switch Image reopens the dialog.
            path_exists[0] = False
            window._backup_refresh_path_state_now()
            pump()
            check(window.backup_btn.visible and not window.switch_image_btn.visible, "removed backup directory restores Backup Manager in the slot")
            path_exists[0] = True
            shown_before = prefs_windows[-1].presented
            window.on_switch_image_clicked()
            pump()
            check(window._backup_dialog is not None and prefs_windows[-1].presented > shown_before, "Switch Image opens Backup Manager")

            # Show on boot is loaded and saved through backup-helper off the UI thread.
            window._show_boot_enabled = True
            window._show_boot_touched = False
            window._sync_show_boot_button()
            pump()
            check(
                window.show_boot_btn.label == "Show on boot"
                and "Currently ON" in window.show_boot_btn.tooltip,
                "Show on boot state loads from backup-helper",
            )
            window.on_show_boot_toggled(None)
            check(
                window.show_boot_btn.label == "Show on boot: off"
                and window.show_boot_btn.sensitive is False,
                "Show on boot updates immediately and locks while saving",
            )
            pump()
            saved = json.loads(settings_file.read_text(encoding="utf-8"))
            check(
                saved["show_whats_new_on_boot"] is False
                and "Currently OFF" in window.show_boot_btn.tooltip
                and window.show_boot_btn.sensitive is True,
                "Show on boot toggle saves through backup-helper and unlocks",
            )
            window._apply_show_boot_sync(True)
            check(
                window.show_boot_btn.label == "Show on boot: off",
                "Stale Show on boot load does not overwrite a user toggle",
            )
            window._backup_helper_write = lambda *_args, **_kwargs: "disk full"
            window.on_show_boot_toggled(None)
            check(
                window.show_boot_btn.label == "Show on boot"
                and window.show_boot_btn.sensitive is False,
                "Show on boot turns on immediately and locks while saving",
            )
            pump()
            check(
                window.show_boot_btn.label == "Show on boot: off"
                and window.show_boot_btn.sensitive is True
                and "disk full" in window.show_boot_btn.tooltip
                and any("Could not save Show on boot setting" in line for line in console),
                "failed Show on boot save rolls back, unlocks and reports the error",
            )
            window._backup_helper_write = helper_write

            print(f"PASS: Backup Manager stub GTK/Adw smoke test ({checks} checks).")
        finally:
            for key, value in old_env.items():
                if value is None:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = value


if __name__ == "__main__":
    main()
