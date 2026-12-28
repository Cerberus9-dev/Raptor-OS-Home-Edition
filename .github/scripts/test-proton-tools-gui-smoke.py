#!/usr/bin/env python3
"""Display-free GTK stub smoke test for the Raptor Proton Tools window."""

import os
import sys
import tempfile
import traceback
import types
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INSTALL = ROOT / "files" / "scripts" / "raptor-wine" / "install.sh"
MARKER = "cat <<'PROTONTOOLS' > /usr/bin/raptor-proton-tools\n"
APPLICATIONS = []
DIALOGS = []
FILE_DIALOGS = []


def extract_proton_tools():
    text = INSTALL.read_text(encoding="utf-8")
    start = text.index(MARKER) + len(MARKER)
    return text[start:text.index("\nPROTONTOOLS\n", start)]


class StubWidget:
    def __init__(self, **kwargs):
        self.kwargs = kwargs
        self.children = []
        self.parent = None
        self.handlers = {}
        self.css_classes = []
        self.sensitive = True
        self.visible = True
        self.text = ""
        self.label = kwargs.get("label")
        self.title = kwargs.get("title")
        self.xalign = kwargs.get("xalign", 0)
        self.orientation = kwargs.get("orientation")
        self.spacing = kwargs.get("spacing")
        self.response = None
        self.presented = 0

    def connect(self, signal, callback):
        self.handlers.setdefault(signal, []).append(callback)

    def emit(self, signal, *args):
        for callback in list(self.handlers.get(signal, [])):
            callback(self, *args)

    def append(self, child):
        self.children.append(child)
        if isinstance(child, StubWidget):
            child.parent = self

    def remove(self, child):
        for index, item in enumerate(self.children):
            if item is child:
                del self.children[index]
                child.parent = None
                return

    def get_first_child(self):
        return self.children[0] if self.children else None

    def get_next_sibling(self):
        if self.parent is None:
            return None
        siblings = self.parent.children
        index = siblings.index(self)
        return siblings[index + 1] if index + 1 < len(siblings) else None

    def set_child(self, child):
        self.children = []
        if child is not None:
            self.children.append(child)
            if isinstance(child, StubWidget):
                child.parent = self

    def add_css_class(self, name):
        self.css_classes.append(name)

    def set_sensitive(self, value):
        self.sensitive = bool(value)

    def set_text(self, text):
        self.text = str(text)

    def get_text(self):
        return self.text if self.text else (self.label or "")

    def get_label(self):
        return self.label or self.text

    def set_title(self, title):
        self.title = title

    def pack_end(self, child):
        self.append(child)

    def set_default_size(self, width, height):
        self.default_size = (width, height)

    def set_titlebar(self, bar):
        self.titlebar = bar

    def set_wrap(self, value):
        self.wrap = value

    def set_spacing(self, value):
        self.spacing = value

    def set_valign(self, value):
        self.valign = value

    def set_halign(self, value):
        self.halign = value

    def set_hexpand(self, value):
        self.hexpand = value

    def set_vexpand(self, value):
        self.vexpand = value

    def set_policy(self, horizontal, vertical):
        self.policy = (horizontal, vertical)

    def set_selection_mode(self, mode):
        self.selection_mode = mode

    def set_show_separators(self, value):
        self.show_separators = value

    def set_activatable(self, value):
        self.activatable = value

    def set_selectable(self, value):
        self.selectable = value

    def set_margin_top(self, value):
        self.margin_top = value

    def set_margin_bottom(self, value):
        self.margin_bottom = value

    def set_margin_start(self, value):
        self.margin_start = value

    def set_margin_end(self, value):
        self.margin_end = value

    def present(self):
        self.presented += 1

    def set_activates_default(self, value):
        self.activates_default = value

    def grab_focus(self):
        self.focused = True

    def set_default_response(self, response):
        self.default_response = response

    def set_name(self, name):
        self.filter_name = name

    def add_pattern(self, pattern):
        self.patterns = getattr(self, "patterns", []) + [pattern]

    def set_filters(self, filters):
        self.filters = filters

    def set_default_filter(self, filter_obj):
        self.default_filter = filter_obj

    def set_initial_folder(self, folder):
        self.initial_folder = folder

    def open(self, parent, cancellable, callback):
        self.open_callback = callback

    def open_finish(self, result):
        raise AssertionError("open_finish should not run without a chosen file")


class StubLabel(StubWidget):
    def __init__(self, **kwargs):
        super().__init__(**kwargs)
        if "label" in kwargs:
            self.text = str(kwargs["label"])


class StubButton(StubWidget):
    pass


class StubEntry(StubWidget):
    def __init__(self, **kwargs):
        super().__init__(**kwargs)
        self.text = ""


class StubDialog(StubWidget):
    def __init__(self, **kwargs):
        super().__init__(**kwargs)
        self.area = StubWidget()
        self.buttons = []
        self.destroyed = False
        DIALOGS.append(self)

    def get_content_area(self):
        return self.area

    def add_button(self, label, response):
        button = StubButton(label=label)
        button.response = response
        self.buttons.append(button)
        return button

    def destroy(self):
        self.destroyed = True


class StubFileDialog(StubWidget):
    def __init__(self, **kwargs):
        super().__init__(**kwargs)
        FILE_DIALOGS.append(self)


class StubApplicationWindow(StubWidget):
    def __init__(self, application=None, **kwargs):
        super().__init__(**kwargs)
        self.application = application


class StubApplication(StubWidget):
    def __init__(self, application_id=None, flags=None, **kwargs):
        super().__init__(**kwargs)
        self.application_id = application_id
        self.flags = flags
        self.window = None
        APPLICATIONS.append(self)

    def run(self, _argv):
        self.do_activate()
        return 0


class StubListStore(StubWidget):
    @classmethod
    def new(cls, _item_type):
        return cls()


class StubFile:
    @classmethod
    def new_for_path(cls, path):
        obj = cls()
        obj.path = str(path)
        return obj

    def get_path(self):
        return self.path


def make_stubs():
    APPLICATIONS.clear()
    DIALOGS.clear()
    FILE_DIALOGS.clear()

    Gtk = types.SimpleNamespace(
        ApplicationWindow=StubApplicationWindow,
        Application=StubApplication,
        HeaderBar=StubWidget,
        Button=StubButton,
        Box=StubWidget,
        ScrolledWindow=StubWidget,
        Label=StubLabel,
        Frame=StubWidget,
        ListBox=StubWidget,
        ListBoxRow=StubWidget,
        Entry=StubEntry,
        Dialog=StubDialog,
        FileDialog=StubFileDialog,
        FileFilter=StubWidget,
        Orientation=types.SimpleNamespace(VERTICAL=1, HORIZONTAL=0),
        PolicyType=types.SimpleNamespace(NEVER=1, AUTOMATIC=2),
        SelectionMode=types.SimpleNamespace(NONE=0),
        Align=types.SimpleNamespace(CENTER=3),
        ResponseType=types.SimpleNamespace(CANCEL=1, OK=2),
    )
    Gio = types.SimpleNamespace(
        ApplicationFlags=types.SimpleNamespace(NON_UNIQUE=4),
        ListStore=StubListStore,
        File=StubFile,
    )

    def timeout_add(_milliseconds, _callback, *_args):
        return 1

    def idle_add(callback, *args):
        callback(*args)
        return 1

    glib = types.SimpleNamespace(timeout_add=timeout_add, idle_add=idle_add)
    return Gtk, Gio, glib, APPLICATIONS, DIALOGS, FILE_DIALOGS


class ImmediateThread:
    """Runs the scan synchronously so the GUI smoke test stays deterministic."""

    def __init__(self, target=None, args=(), kwargs=None, daemon=None, name=None):
        self.target = target
        self.args = args
        self.kwargs = kwargs or {}
        self.daemon = daemon
        self.name = name

    def start(self):
        if self.target is not None:
            self.target(*self.args, **self.kwargs)


def main():
    checks = 0

    def check(condition, message):
        nonlocal checks
        if not condition:
            raise AssertionError(message)
        checks += 1

    Gtk, Gio, glib, applications, dialogs, file_dialogs = make_stubs()
    gi_module = types.ModuleType("gi")
    repository = types.ModuleType("gi.repository")
    gi_module.require_version = lambda *_args: None
    repository.Gtk, repository.Gio, repository.GLib = Gtk, Gio, glib
    gi_module.repository = repository
    saved_modules = {name: sys.modules.get(name) for name in ("gi", "gi.repository")}
    sys.modules["gi"], sys.modules["gi.repository"] = gi_module, repository

    saved_env = {
        key: os.environ.get(key)
        for key in ("HOME", "XDG_DATA_HOME", "XDG_STATE_HOME")
    }
    try:
        with tempfile.TemporaryDirectory(prefix="raptor-proton-tools-gui-") as temp_dir:
            home = Path(temp_dir) / "home"
            home.mkdir()
            os.environ["HOME"] = str(home)
            os.environ["XDG_DATA_HOME"] = str(home / ".local" / "share")
            os.environ["XDG_STATE_HOME"] = str(home / ".local" / "state")
            prefix = home / ".local" / "share" / "Steam" / "steamapps" / "compatdata" / "12345" / "pfx"
            exe = prefix / "drive_c" / "Program Files" / "My Test Game" / "game.exe"
            exe.parent.mkdir(parents=True, exist_ok=True)
            exe.write_bytes(b"MZ" + b"\0" * (200 * 1024))
            steamapps = prefix.parents[2]
            (steamapps / "appmanifest_12345.acf").write_text(
                '"AppState"\n{\n\t"appid"\t"12345"\n\t"name"\t"My Test Game"\n}\n',
                encoding="utf-8",
            )

            ns = {"__name__": "raptor_proton_tools_gui_smoke"}
            exec(compile(extract_proton_tools(), str(INSTALL), "exec"), ns)  # noqa: S102
            ns["threading"] = types.SimpleNamespace(Thread=ImmediateThread)
            entry = ns["add_tool"](str(prefix), str(exe), "Test Game")
            wrapper = ns["bin_dir"]() / f"raptor-proton-{entry['slug']}"
            check(wrapper.is_file(), "test fixture tool wrapper should exist before startup")

            result = ns["run_gui"]()
            check(result == 0, "run_gui should start the window and return 0")
            check(len(applications) == 1, "run_gui should create one application")
            window = applications[0].window
            check(window is not None and window.presented == 1, "application activation should present the window")
            check(window.title == "Raptor Proton Tools", "window title should be set")
            check(window.default_size == (900, 680), "window default size should be set")
            check(
                window.status_label.get_text() == "Choose Run to launch a tool, or add an app from a prefix.",
                "startup status message should be shown",
            )

            def walk(node):
                yield node
                titlebar = getattr(node, "titlebar", None)
                if titlebar is not None:
                    yield from walk(titlebar)
                for child in getattr(node, "children", []):
                    yield from walk(child)

            def labels():
                return [w.get_text() for w in walk(window) if isinstance(w, StubLabel)]

            def widgets():
                return list(walk(window))

            def find_button(label):
                for widget in widgets():
                    if isinstance(widget, StubButton) and widget.get_label() == label:
                        return widget
                raise AssertionError(f"button not found: {label}")

            check("Your tools" in labels() and "Test Game" in labels(), "saved tools should be listed on startup")
            check(
                "Steam and Proton prefixes" in labels()
                and "My Test Game" in labels()
                and "Game" in labels()
                and "Add another app" in labels(),
                "discovered prefixes and apps should be listed on startup",
            )
            check(window.titlebar.children[0].get_label() == "Refresh", "header bar should hold the Refresh button")
            check(find_button("Added").sensitive is False, "already added apps should show a disabled Added button")
            check(find_button("Run").sensitive and find_button("Remove").sensitive, "saved tools should have Run and Remove buttons")
            check(find_button("Browse…").sensitive, "prefix app list should offer Browse")

            find_button("Refresh").emit("clicked")
            check(
                window.status_label.get_text() == "Choose Run to launch a tool, or add an app from a prefix.",
                "Refresh should rebuild the window without errors",
            )

            find_button("Browse…").emit("clicked")
            check(bool(file_dialogs) and file_dialogs[-1].open_callback is not None, "Browse should open the GTK file dialog")
            check(file_dialogs[-1].title == "Choose a Windows program", "file dialog should use the program title")

            find_button("Remove").emit("clicked")
            check(bool(dialogs) and dialogs[-1].title == "Remove Test Game?", "Remove should ask for confirmation")
            dialogs[-1].emit("response", Gtk.ResponseType.OK)
            check(window.status_label.get_text() == "Removed Test Game.", "Remove should refresh with a confirmation status")
            check(not ns["load_tools"](import_legacy=False), "removed tool should leave the saved tool list")
            check(not wrapper.exists(), "removed tool should delete its wrapper")
            check(
                not [w for w in widgets() if isinstance(w, StubButton) and w.get_label() == "Run"],
                "removed tool should no longer show Run",
            )

            add_button = find_button("Add")
            check(add_button.sensitive, "apps can be added again after removal")
            add_button.emit("clicked")
            check(bool(dialogs) and dialogs[-1].title == "Add app to Raptor Proton Tools", "Add should ask for a display name")
            entries = [w for w in dialogs[-1].area.children if isinstance(w, StubEntry)]
            check(len(entries) == 1 and entries[0].get_text() == "Game", "name prompt should default to the program name")
            dialogs[-1].emit("response", Gtk.ResponseType.OK)
            check(window.status_label.get_text() == "Added Game to Raptor Proton Tools.", "Add should refresh with a confirmation status")
            saved_tools = ns["load_tools"](import_legacy=False)
            check(len(saved_tools) == 1 and saved_tools[0]["name"] == "Game", "added app should be saved")
            check((ns["bin_dir"]() / "raptor-proton-game").is_file(), "added app should get a wrapper")
            check(find_button("Added").sensitive is False, "added app should switch to the Added state")

            print(f"PASS: Proton Tools stub GTK window smoke test ({checks} checks).")
            return 0
    except Exception:  # noqa: BLE001
        traceback.print_exc()
        return 1
    finally:
        for name, module in saved_modules.items():
            if module is None:
                sys.modules.pop(name, None)
            else:
                sys.modules[name] = module
        for key, value in saved_env.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value


if __name__ == "__main__":
    sys.exit(main())
