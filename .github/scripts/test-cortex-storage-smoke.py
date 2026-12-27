#!/usr/bin/env python3
"""Display-free stub test that builds the Cortex Storage page and uses it."""

import copy
import io
import json
import subprocess
import sys
import traceback
import types
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
INSTALL = ROOT / "files" / "scripts" / "raptor-cortex" / "install.sh"
MARKER = "cat << 'PYEOF' > /usr/bin/raptor-cortex\n"
BACKUP_HELPER = "/usr/lib/raptor/backup-helper"
ALERTS = []
sys.dont_write_bytecode = True


def extract_cortex():
    text = INSTALL.read_text(encoding="utf-8")
    start = text.index(MARKER) + len(MARKER)
    return text[start:text.index("\nPYEOF\n", start)]


class StubWidget:
    def __init__(self, **kwargs):
        self.kwargs = kwargs
        self.title = kwargs.get("title")
        self.subtitle = ""
        self.heading = kwargs.get("heading")
        self.body = kwargs.get("body")
        self.label = kwargs.get("label")
        self.children = []
        self.suffixes = []
        self.prefixes = []
        self.handlers = {}
        self.css = []
        self.sensitive = True
        self.active = bool(kwargs.get("active", False))
        self.visible = True
        self.tooltip = ""
        self.presented = 0
        self.responses = {}
        self.appearances = {}
        self.parent = None

    def connect(self, signal, callback, *args):
        self.handlers.setdefault(signal, []).append((callback, args))

    def emit(self, signal, *args):
        for callback, extra in list(self.handlers.get(signal, [])):
            callback(self, *args, *extra)

    def set_title(self, title):
        self.title = title

    def set_subtitle(self, subtitle):
        self.subtitle = subtitle

    def set_description(self, description):
        self.description = description

    def add(self, child):
        self.children.append(child)
        if isinstance(child, StubWidget):
            child.parent = self

    def append(self, child):
        self.add(child)

    def add_suffix(self, child):
        self.suffixes.append(child)
        if isinstance(child, StubWidget):
            child.parent = self

    def add_prefix(self, child):
        self.prefixes.append(child)

    def add_css_class(self, name):
        self.css.append(name)

    def set_tooltip_text(self, text):
        self.tooltip = text

    def set_valign(self, value):
        self.valign = value

    def set_sensitive(self, value):
        self.sensitive = bool(value)

    def get_sensitive(self):
        return self.sensitive

    def set_active(self, value):
        self.active = bool(value)

    def get_active(self):
        return self.active

    def add_response(self, response_id, label):
        self.responses[response_id] = label

    def set_response_appearance(self, response_id, appearance):
        self.appearances[response_id] = appearance

    def set_default_response(self, response_id):
        self.default_response = response_id

    def set_close_response(self, response_id):
        self.close_response = response_id

    def present(self, parent=None):
        self.presented += 1
        self.present_parent = parent


class StubButton(StubWidget):
    @classmethod
    def new_from_icon_name(cls, icon_name):
        button = cls()
        button.icon_name = icon_name
        return button


class StubAlertDialog(StubWidget):
    def __init__(self, **kwargs):
        super().__init__(**kwargs)
        ALERTS.append(self)


class StubToast:
    def __init__(self, message):
        self.message = message
        self.timeout = None

    @classmethod
    def new(cls, message):
        return cls(message)

    def set_timeout(self, timeout):
        self.timeout = timeout


class StubGLib:
    def __init__(self):
        self.idle = []
        self.timeouts = []

    def idle_add(self, callback, *args):
        self.idle.append((callback, args))
        return len(self.idle)

    def timeout_add(self, milliseconds, callback, *args):
        self.timeouts.append((milliseconds, callback, args))
        return len(self.timeouts)


class StubThread:
    def __init__(self, target=None, args=(), kwargs=None, daemon=None, name=None):
        self.target = target
        self.args = args
        self.kwargs = kwargs or {}
        self.daemon = daemon
        self.name = name

    def start(self):
        if self.target is not None:
            self.target(*self.args, **self.kwargs)

    def is_alive(self):
        return False


class FakeProc:
    def __init__(self, returncode=0, stdout="", stderr=""):
        self.returncode = returncode
        self.stdout = stdout
        self.stderr = stderr


def make_fakes():
    status_data = {
        "total_bytes": 1_232_896,
        "total_bytes_text": "1.2 MiB",
        "system": {
            "enabled": False,
            "destination": "/var/lib/raptor/backups/system-images",
            "destination_exists": True,
            "bytes": 0,
            "bytes_text": "0 B",
            "backups": [],
            "invalid": [],
        },
        "steam_games": {
            "enabled": False,
            "destination": "/home/u/Raptor-Backups/steam-games",
            "destination_exists": False,
            "bytes": 1_048_576,
            "bytes_text": "1.0 MiB",
            "backups": [{"id": "game-440"}],
            "invalid": [],
        },
        "steam_config": {
            "enabled": False,
            "destination": "/home/u/Raptor-Backups/steam-config",
            "destination_exists": False,
            "bytes": 0,
            "bytes_text": "0 B",
            "backups": [],
            "invalid": [],
        },
        "apps": {
            "enabled": True,
            "destination": "/home/u/Raptor-Backups/apps",
            "destination_exists": True,
            "bytes": 184_320,
            "bytes_text": "180.0 KiB",
            "backups": [{"id": "app-raptor-music"}],
            "invalid": [],
        },
    }
    state = {
        "status_calls": 0,
        "user_calls": [],
        "privileged_calls": [],
        "repair_calls": [],
        "unexpected": [],
        "user_fail": False,
        "sudo_mode": "refuse",
        "pkexec_mode": "ok",
    }

    class FakeSubprocess:
        DEVNULL = -3

        @staticmethod
        def run(command, **_kwargs):
            command = [str(item) for item in command]
            if command[:2] == [BACKUP_HELPER, "status"]:
                state["status_calls"] += 1
                return FakeProc(0, json.dumps(status_data))
            if command[:2] == [BACKUP_HELPER, "set-user-permission"]:
                key = command[2]
                enabled = command[4] == "on"
                state["user_calls"].append((key, enabled))
                if state["user_fail"]:
                    return FakeProc(1, "", "disk full")
                if key not in ("steam_games", "steam_config", "apps"):
                    return FakeProc(1, "", "unknown category")
                status_data[key]["enabled"] = enabled
                return FakeProc(0, json.dumps({"ok": True}))
            if command[:2] == ["sudo", "-n"] or command[:1] == ["pkexec"]:
                launcher = command[0]
                if launcher == "pkexec":
                    offset = 1
                else:
                    offset = 2
                if command[offset] != BACKUP_HELPER:
                    state["unexpected"].append(command)
                    return FakeProc(1, "", "unexpected privileged path")
                args = command[offset + 1:]
                state["privileged_calls"].append((launcher, args))
                if launcher == "sudo" and state["sudo_mode"] == "refuse":
                    return FakeProc(1, "", "sudo: a password is required")
                if launcher == "pkexec" and state["pkexec_mode"] == "cancel":
                    return FakeProc(126, "", "")
                if launcher == "pkexec" and state["pkexec_mode"] == "fail":
                    return FakeProc(1, "", "not authorized")
                if args[:2] == ["set-system-config", "--enabled"] and len(args) == 3:
                    status_data["system"]["enabled"] = args[2] == "on"
                return FakeProc(0, json.dumps({"ok": True}))
            if command == ["/usr/lib/raptor/steam-config-repair", "--repair-downloads"]:
                state["repair_calls"].append(True)
                return FakeProc(0, "cleared 4 cache folder(s)")
            state["unexpected"].append(command)
            return FakeProc(1, "", f"unexpected command: {' '.join(command)}")

    class FakeShutil:
        @staticmethod
        def which(name):
            if name in ("sudo", "pkexec"):
                return f"/usr/bin/{name}"
            return None

    return status_data, state, FakeSubprocess(), FakeShutil()


def main():
    checks = 0

    def check(condition, message):
        nonlocal checks
        if not condition:
            raise AssertionError(message)
        checks += 1

    alerts = ALERTS
    alerts.clear()
    status_data, state, fake_subprocess, fake_shutil = make_fakes()
    glib = StubGLib()
    Gtk = types.SimpleNamespace(
        Button=StubButton,
        Align=types.SimpleNamespace(CENTER=3),
        Orientation=types.SimpleNamespace(VERTICAL=1, HORIZONTAL=0),
        SelectionMode=types.SimpleNamespace(NONE=0),
        PolicyType=types.SimpleNamespace(NEVER=1, AUTOMATIC=2),
    )
    Adw = types.SimpleNamespace(
        Application=StubWidget,
        ApplicationWindow=StubWidget,
        Window=StubWidget,
        PreferencesGroup=StubWidget,
        ActionRow=StubWidget,
        SwitchRow=StubWidget,
        AlertDialog=StubAlertDialog,
        Toast=StubToast,
        ResponseAppearance=types.SimpleNamespace(SUGGESTED="suggested", DESTRUCTIVE="destructive"),
    )
    gi_module = types.ModuleType("gi")
    repository = types.ModuleType("gi.repository")
    gi_module.require_version = lambda *_args: None
    repository.Gtk, repository.Adw, repository.GLib = Gtk, Adw, glib
    gi_module.repository = repository
    sys.modules["gi"], sys.modules["gi.repository"] = gi_module, repository

    try:
        shared_dir = str(ROOT / "files" / "scripts" / "raptor-update")
        sys.path.insert(0, shared_dir)
        try:
            ns = {"__name__": "raptor_cortex_storage_smoke"}
            exec(compile(extract_cortex(), str(INSTALL), "exec"), ns)  # noqa: S102
        finally:
            if shared_dir in sys.path:
                sys.path.remove(shared_dir)
        shared = sys.modules["raptor_privilege"]
        shared.subprocess = fake_subprocess
        shared.shutil = fake_shutil
        ns["threading"] = SimpleNamespace(Thread=StubThread, Lock=None)
        ns["subprocess"] = fake_subprocess

        stream_calls = []

        class StreamProcess:
            def __init__(self, rc, out, running=False):
                self.rc, self.out, self.running = rc, out, running
                self.stdout = io.StringIO(out)

            def wait(self, timeout=None):
                if self.running:
                    raise subprocess.TimeoutExpired("helper", timeout)
                return self.rc

        def fake_popen(command, **_kwargs):
            stream_calls.append(list(command))
            if command[0] == "sudo":
                return StreamProcess(1, "sudo: a password is required\n")
            return StreamProcess(0, "", running=True)

        original_launcher = shared.subprocess
        shared.subprocess = SimpleNamespace(
            Popen=fake_popen,
            TimeoutExpired=subprocess.TimeoutExpired,
            PIPE=-1,
            STDOUT=-2,
        )
        try:
            proc = shared.run_privileged_stream(BACKUP_HELPER, ["status"])
            check(
                stream_calls == [
                    ["sudo", "-n", BACKUP_HELPER, "status"],
                    ["pkexec", BACKUP_HELPER, "status"],
                ]
                and proc.stdout is not None,
                "Shared stream launcher should fall back from sudo refusal to pkexec",
            )
        finally:
            shared.subprocess = original_launcher
        original_shutil = shared.shutil
        shared.shutil = SimpleNamespace(which=lambda _name: None)
        try:
            try:
                shared.run_privileged_stream(BACKUP_HELPER)
                check(False, "Stream launcher should fail when no permission tool exists")
            except RuntimeError as exc:
                check(
                    "Could not get administrator permission" in str(exc),
                    "Stream launcher error should explain missing permission tools",
                )
        finally:
            shared.shutil = original_shutil

        toasts = []
        window = object.__new__(ns["RaptorCortexWindow"])
        window._destroyed = False
        window._toast_overlay = SimpleNamespace(add_toast=toasts.append)
        page = StubWidget()

        def pump():
            for _ in range(100):
                if not glib.idle:
                    return
                callback, args = glib.idle.pop(0)
                callback(*args)
            raise AssertionError("stub GLib queue did not settle")

        window._build_storage_page(page)
        pump()

        groups = {group.title: group for group in page.children}
        check(
            set(groups) == {"Optional backups", "Backup storage", "Backup Manager", "Storage tools"},
            "Storage page should add all four sections",
        )
        check(
            list(groups["Optional backups"].children) == [
                window._backup_switches[key]
                for key in ("steam_games", "steam_config", "apps", "system")
            ],
            "Optional backups should list all four switches in order",
        )
        check(
            window._backup_switches["steam_games"].title == "Steam game backups"
            and window._backup_switches["system"].title == "System image backups",
            "Backup switches should have readable titles",
        )
        check(
            window.storage_total_row.subtitle == "1.2 MiB used · 1 of 4 backup types turned on",
            "Backup storage total should use the helper's formatted size",
        )
        check(
            window._backup_switches["apps"].active is True
            and window._backup_switches["steam_config"].active is False
            and window._backup_switches["steam_games"].active is False
            and window._backup_switches["system"].active is False,
            "Switches should follow backup-helper status after loading",
        )
        check(
            window._storage_usage_rows["steam_games"].subtitle
            == "1 backup · 1.0 MiB · /home/u/Raptor-Backups/steam-games · folder not created yet"
            and window._storage_usage_rows["apps"].subtitle
            == "1 backup · 180.0 KiB · /home/u/Raptor-Backups/apps"
            and window._storage_usage_rows["system"].subtitle
            == "0 backups · 0 B · /var/lib/raptor/backups/system-images",
            "Storage usage rows should show counts, helper sizes and destinations",
        )
        check(
            window._backup_switches["steam_games"].subtitle.endswith("Off · 1 saved · 1.0 MiB.")
            and window._backup_switches["apps"].subtitle.endswith("On · 1 saved · 180.0 KiB."),
            "Backup switch subtitles should show state, count and size",
        )
        check(
            window.storage_refresh_btn.tooltip == "Refresh backup sizes"
            and window.storage_refresh_btn.sensitive is True,
            "Refresh button should be configured and enabled",
        )
        check(groups["Backup Manager"].children[0].suffixes[0].label == "Open Backup Manager", "Backup Manager button should exist")
        check(groups["Storage tools"].children[0].suffixes[0].label == "Repair", "Steam repair button should exist")
        check(not state["unexpected"], f"startup made no unexpected calls: {state['unexpected']}")

        # Toggle a user backup type through backup-helper.
        row = window._backup_switches["steam_games"]
        row.set_active(True)
        row.emit("notify::active", None)
        check(not row.sensitive and "steam_games" in window._storage_pending, "User toggle should lock the row while saving")
        pump()
        check(("steam_games", True) in state["user_calls"], "User toggle should run backup-helper set-user-permission")
        check(
            row.active and row.sensitive and "steam_games" not in window._storage_pending
            and status_data["steam_games"]["enabled"] is True,
            "Successful user toggle should unlock and keep the new state",
        )
        check(
            toasts[-1].message == "Steam game backups turned on. Open Backup Manager to choose what to back up.",
            "Turning a backup type on should show guidance",
        )
        check(
            row.subtitle.endswith("On · 1 saved · 1.0 MiB.")
            and window.storage_total_row.subtitle == "1.2 MiB used · 2 of 4 backup types turned on",
            "Successful user toggle should refresh subtitles and the total",
        )

        # A failing helper call rolls the switch back.
        state["user_fail"] = True
        row.set_active(False)
        row.emit("notify::active", None)
        pump()
        state["user_fail"] = False
        check(
            row.active and row.sensitive and status_data["steam_games"]["enabled"] is True
            and toasts[-1].message == "Could not save the steam game backups setting: disk full",
            "Failed user toggle should roll back and report the helper error",
        )

        # System backup type uses sudo, then pkexec, and rolls back on cancel.
        system_row = window._backup_switches["system"]
        system_row.set_active(True)
        system_row.emit("notify::active", None)
        check(not system_row.sensitive and "system" in window._storage_pending, "System toggle should lock the row while saving")
        pump()
        check(
            ("sudo", ["set-system-config", "--enabled", "on"]) in state["privileged_calls"]
            and ("pkexec", ["set-system-config", "--enabled", "on"]) in state["privileged_calls"],
            "System toggle should try sudo then pkexec without an action flag",
        )
        check(
            system_row.active and system_row.sensitive
            and status_data["system"]["enabled"] is True
            and "3 of 4 backup types turned on" in window.storage_total_row.subtitle,
            "Successful system toggle should enable system backups",
        )
        check(
            toasts[-1].message == "System image backups turned on after the next successful update.",
            "System toggle should explain when backups start",
        )
        state["pkexec_mode"] = "cancel"
        system_row.set_active(False)
        system_row.emit("notify::active", None)
        pump()
        state["pkexec_mode"] = "ok"
        check(
            system_row.active and status_data["system"]["enabled"] is True
            and toasts[-1].message == "Could not save the system backup setting: Permission was cancelled.",
            "Cancelled system permission should roll back with a clear message",
        )
        system_row.set_active(False)
        system_row.emit("notify::active", None)
        pump()
        check(
            not system_row.active and status_data["system"]["enabled"] is False
            and toasts[-1].message == "System image backups turned off. Existing backups were kept.",
            "Disabling system backups should keep existing backups",
        )

        # Refresh reloads status and applies remote permission changes.
        calls_before = state["status_calls"]
        status_data["steam_config"]["enabled"] = True
        window.storage_refresh_btn.emit("clicked")
        pump()
        check(
            state["status_calls"] == calls_before + 1
            and window._backup_switches["steam_config"].active is True
            and "3 of 4 backup types turned on" in window.storage_total_row.subtitle,
            "Refresh should reload switches and totals from backup-helper",
        )
        status_data["steam_games"]["enabled"] = False
        window._on_view_switched(SimpleNamespace(get_visible_child_name=lambda: "storage"), None)
        pump()
        check(
            window._backup_switches["steam_games"].active is False
            and state["status_calls"] == calls_before + 2,
            "Returning to the Storage page should reload backup state",
        )

        # Steam repair dialog and result alert run through real handlers.
        window._on_repair_steam_clicked()
        check(bool(alerts) and alerts[-1].heading == "Repair Steam downloads?", "Repair should confirm before running")
        alerts[-1].emit("response", "repair")
        pump()
        check(state["repair_calls"] == [True], "Confirmed repair should call steam-config-repair")
        check(
            alerts[-1].heading == "Steam downloads repaired" and "cleared 4 cache folder(s)" in alerts[-1].body,
            "Successful repair should show the helper output",
        )
        # A successful toggle creates a missing status section before reload.
        original_status = window._storage_status
        window._load_storage_status_async = lambda force=False: None
        window._storage_status = {}
        window._finish_backup_switch("steam_config", True, True, "")
        check(
            window._storage_status.get("steam_config", {}).get("enabled") is True
            and window._backup_switches["steam_config"].subtitle.endswith("On · 0 saved · 0 B."),
            "Successful toggle should create a missing status section",
        )
        del window._load_storage_status_async
        window._storage_status = original_status
        window._refresh_storage_total()
        window._refresh_storage_subtitles()

        # Stale status responses are discarded after a change and reloaded.
        stale = copy.deepcopy(status_data)
        stale["steam_games"]["enabled"] = True
        stale["total_bytes_text"] = "9.9 GiB"
        calls_before = state["status_calls"]
        window._finish_storage_status(
            stale, "", window._storage_status_generation - 1)
        pump()
        check(
            window._storage_status.get("total_bytes_text") != "9.9 GiB"
            and window._backup_switches["steam_games"].active is False
            and state["status_calls"] == calls_before + 1,
            "Stale status responses should be discarded and reloaded",
        )
        check(not state["unexpected"], f"no unexpected subprocess calls: {state['unexpected']}")

        print(f"PASS: Cortex Storage page stub smoke test ({checks} checks).")
        return 0
    except Exception:  # noqa: BLE001
        traceback.print_exc()
        return 1


if __name__ == "__main__":
    sys.exit(main())
