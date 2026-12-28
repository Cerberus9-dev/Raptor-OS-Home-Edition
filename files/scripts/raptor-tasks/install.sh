#!/bin/bash
set -euo pipefail

# Raptor Tasks: local board and list task manager with search, lists, priorities,
# due dates, notes, tags and keyboard shortcuts. GTK4/Adwaita native.

mkdir -p /usr/bin /usr/share/applications /usr/share/icons/hicolor/scalable/apps

# ── Python GUI ────────────────────────────────────────────────────────────────
cat << 'PYEOF' > /usr/bin/raptor-tasks
#!/usr/bin/env python3
"""Raptor Tasks: local board and list task manager with search and filters."""

import json
import os
import sys
import time
import uuid
from datetime import date, datetime
from pathlib import Path

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gdk, Gio, GLib, Gtk

CONFIG_FILE = Path.home() / ".config" / "raptor-tasks.json"
DEFAULT_LISTS = ["Personal"]
PRIORITIES = [("low", "Low"), ("normal", "Normal"), ("high", "High"), ("urgent", "Urgent")]
PRIORITY_LABELS = dict(PRIORITIES)
PRIORITY_ORDER = {"urgent": 0, "high": 1, "normal": 2, "low": 3}
SORT_OPTIONS = [
    ("smart", "Smart"),
    ("newest", "Newest"),
    ("oldest", "Oldest"),
    ("priority", "Priority"),
    ("due", "Due date"),
    ("alpha", "A to Z"),
]
SORT_LABELS = dict(SORT_OPTIONS)
DEFAULT_SETTINGS = {
    "view": "board",
    "category": "All",
    "status": "all",
    "sort": "smart",
    "window_width": 1100,
    "window_height": 720,
}

_CSS_INSTALLED = False


def _clean_name(value):
    return " ".join(str(value or "").split())[:48].strip()


def _normalize_tags(value):
    if isinstance(value, str):
        value = value.split(",")
    if not isinstance(value, (list, tuple)):
        return []
    tags = []
    seen = set()
    for item in value:
        tag = " ".join(str(item or "").strip().lstrip("#").split())[:24]
        if not tag:
            continue
        key = tag.casefold()
        if key in seen:
            continue
        seen.add(key)
        tags.append(tag)
    return tags[:8]


def parse_due(value):
    text = str(value or "").strip()
    if not text:
        return None
    try:
        return datetime.strptime(text, "%Y-%m-%d").date()
    except ValueError:
        return None


def valid_due(value):
    due = parse_due(value)
    return due.isoformat() if due is not None else ""


def _normalize_status(value):
    return {
        "all": "all",
        "open": "open",
        "completed": "done",
        "done": "done",
    }.get(str(value or "").strip().casefold(), "all")


class Task:
    def __init__(self, text, category="Personal", done=False, id=None, created=None,
                 updated=None, notes="", due="", priority="normal", tags=None,
                 completed_at=0):
        self.id = str(id) if id else uuid.uuid4().hex
        self.text = text
        self.category = category
        self.done = bool(done)
        self.created = int(created) if created is not None else int(time.time())
        self.updated = int(updated) if updated is not None else self.created
        self.notes = notes or ""
        self.due = valid_due(due)
        self.priority = priority if priority in PRIORITY_LABELS else "normal"
        self.tags = _normalize_tags(tags)
        self.completed_at = int(completed_at) if completed_at else 0

    def clone(self):
        return Task(
            self.text, self.category, self.done, self.id, self.created,
            self.updated, self.notes, self.due, self.priority,
            list(self.tags), self.completed_at,
        )

    def to_dict(self):
        return {
            "id": self.id,
            "text": self.text,
            "category": self.category,
            "done": self.done,
            "created": self.created,
            "updated": self.updated,
            "notes": self.notes,
            "due": self.due,
            "priority": self.priority,
            "tags": list(self.tags),
            "completed_at": self.completed_at,
        }

    @classmethod
    def from_dict(cls, data):
        # Tolerate entries from older saves or hand-edited files: missing
        # fields get safe defaults instead of failing the whole file.
        return cls(
            data["text"],
            data.get("category") or "Personal",
            bool(data.get("done", False)),
            data.get("id"),
            data.get("created", 0),
            data.get("updated", data.get("created", 0)),
            str(data.get("notes") or ""),
            str(data.get("due") or ""),
            str(data.get("priority") or "normal").lower(),
            data.get("tags") or [],
            data.get("completed_at", 0),
        )


def _preserve_corrupt(exc):
    """Move an unreadable task file aside so it is never overwritten, and
    return a short message the UI can show the user."""
    backup = CONFIG_FILE.with_suffix(".json.corrupt")
    suffix = 1
    while backup.exists():
        backup = CONFIG_FILE.with_suffix(f".json.corrupt.{suffix}")
        suffix += 1
    try:
        CONFIG_FILE.replace(backup)
        message = f"Task file was unreadable, kept a backup at {backup}"
        print(f"[raptor-tasks] {message}: {exc}", file=sys.stderr)
    except OSError as backup_error:
        message = "Task file was unreadable and could not be backed up"
        print(f"[raptor-tasks] {message} ({exc}; {backup_error})", file=sys.stderr)
    return message


def load_state():
    """Return (tasks, lists, settings, notice).

    Older files (a plain task list, or version 1 with categories and basic
    settings) still load. A single bad entry is skipped and counted instead of
    throwing the whole file away; only an unparseable file is moved aside.
    """
    tasks = []
    lists = list(DEFAULT_LISTS)
    settings = dict(DEFAULT_SETTINGS)
    notice = None
    if not CONFIG_FILE.exists():
        return tasks, lists, settings, notice
    try:
        with CONFIG_FILE.open(encoding="utf-8") as stream:
            data = json.load(stream)
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        return tasks, lists, settings, _preserve_corrupt(exc)
    if isinstance(data, list):
        raw_tasks, raw_lists, raw_settings = data, None, {}
    elif isinstance(data, dict):
        raw_tasks = data.get("tasks", [])
        raw_lists = data.get("lists")
        raw_settings = data.get("settings", {})
        if not isinstance(raw_tasks, list) or not isinstance(raw_settings, dict):
            return tasks, lists, settings, _preserve_corrupt(ValueError("task file has an unexpected shape"))
    else:
        return tasks, lists, settings, _preserve_corrupt(ValueError("task file root must be a list or an object"))

    clean_lists = []
    seen_lists = set()
    if isinstance(raw_lists, list):
        for item in raw_lists:
            if not isinstance(item, str):
                continue
            name = _clean_name(item)
            if name and name.casefold() not in seen_lists:
                seen_lists.add(name.casefold())
                clean_lists.append(name)
    if clean_lists:
        lists = clean_lists

    skipped = 0
    for item in raw_tasks:
        if not isinstance(item, dict) or not isinstance(item.get("text"), str):
            skipped += 1
            continue
        try:
            task = Task.from_dict(item)
        except (TypeError, ValueError, KeyError):
            skipped += 1
            continue
        task.text = task.text.strip()
        if not task.text:
            skipped += 1
            continue
        name = _clean_name(task.category)
        if not name:
            task.category = lists[0]
        else:
            existing = next((entry for entry in lists if entry.casefold() == name.casefold()), None)
            if existing is None:
                lists.append(name)
                existing = name
            task.category = existing
        tasks.append(task)
    if skipped:
        word = "task" if skipped == 1 else "tasks"
        verb = "was" if skipped == 1 else "were"
        notice = f"{skipped} {word} couldn't be loaded and {verb} skipped"

    for key in DEFAULT_SETTINGS:
        if key in raw_settings:
            settings[key] = raw_settings[key]

    category = str(settings.get("category") or "All")
    if category != "All":
        match = next((name for name in lists if name.casefold() == category.casefold()), None)
        category = match or "All"
    settings["category"] = category
    settings["status"] = _normalize_status(settings.get("status"))
    settings["view"] = settings.get("view") if settings.get("view") in ("board", "list") else "board"
    settings["sort"] = settings.get("sort") if settings.get("sort") in SORT_LABELS else "smart"
    for key, lowest, highest in (
        ("window_width", 680, 3840),
        ("window_height", 480, 2400),
    ):
        try:
            settings[key] = max(lowest, min(highest, int(settings[key])))
        except (TypeError, ValueError):
            settings[key] = DEFAULT_SETTINGS[key]
    return tasks, lists, settings, notice


def save_state(tasks, lists, settings):
    CONFIG_FILE.parent.mkdir(parents=True, exist_ok=True)
    payload = {
        "version": 2,
        "tasks": [task.to_dict() for task in tasks],
        "lists": list(lists),
        "settings": settings,
    }
    temporary = CONFIG_FILE.with_suffix(".json.tmp")
    try:
        with temporary.open("w", encoding="utf-8") as stream:
            json.dump(payload, stream, indent=2, ensure_ascii=False)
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
        print(f"[raptor-tasks] could not save: {exc}", file=sys.stderr)
        return False


def due_state(task):
    due = parse_due(task.due)
    if due is None:
        return "none"
    delta = (due - date.today()).days
    if delta < 0:
        return "overdue"
    if delta == 0:
        return "today"
    return "upcoming"


def due_label(task):
    due = parse_due(task.due)
    if due is None:
        return ""
    delta = (due - date.today()).days
    if delta == 0:
        return "Today"
    if delta == 1:
        return "Tomorrow"
    if delta == -1:
        return "Yesterday"
    if delta < 0:
        return f"Overdue · {due.strftime('%b %d')}"
    return due.strftime("%b %d")


def task_matches(task, list_filter, status_filter, terms):
    if list_filter != "All" and task.category != list_filter:
        return False
    if status_filter == "open" and task.done:
        return False
    if status_filter == "done" and not task.done:
        return False
    if terms:
        haystack = " ".join((
            task.text, task.notes, task.category, " ".join(task.tags),
        )).casefold()
        if not all(term in haystack for term in terms):
            return False
    return True


def _due_sort_key(task):
    due = parse_due(task.due)
    if due is None:
        return (1, 0)
    return (0, due.toordinal())


def sort_tasks(tasks, mode):
    result = list(tasks)
    if mode == "oldest":
        return sorted(result, key=lambda task: (task.done, task.created, task.text.casefold()))
    if mode == "newest":
        return sorted(result, key=lambda task: (task.done, -task.created, -task.updated))
    if mode == "alpha":
        return sorted(result, key=lambda task: (task.done, task.text.casefold(), -task.created))
    if mode == "priority":
        return sorted(result, key=lambda task: (
            task.done, PRIORITY_ORDER.get(task.priority, 2),
            _due_sort_key(task), -task.created,
        ))
    if mode == "due":
        return sorted(result, key=lambda task: (
            task.done, _due_sort_key(task), PRIORITY_ORDER.get(task.priority, 2), -task.created,
        ))
    return sorted(result, key=lambda task: (
        task.done, PRIORITY_ORDER.get(task.priority, 2),
        _due_sort_key(task), -task.created,
    ))


def install_css():
    global _CSS_INSTALLED
    if _CSS_INSTALLED:
        return
    _CSS_INSTALLED = True
    css = Gtk.CssProvider()
    css.load_from_string("""
        .board-column {
            background-color: alpha(@card_bg_color, 0.62);
            border-radius: 14px;
            padding: 12px;
        }
        .task-card {
            background-color: @card_bg_color;
            border-radius: 10px;
            padding: 10px;
        }
        .badge {
            background-color: alpha(@accent_bg_color, 0.18);
            color: @accent_color;
            border-radius: 999px;
            padding: 1px 8px;
        }
        .badge-warning {
            background-color: alpha(@warning_color, 0.18);
            color: @warning_color;
        }
        .badge-error {
            background-color: alpha(@error_color, 0.18);
            color: @error_color;
        }
        .list-count {
            background-color: alpha(@accent_bg_color, 0.35);
            border-radius: 999px;
            padding: 1px 8px;
            font-weight: 600;
        }
        .column-title {
            font-weight: 700;
        }
    """)
    display = Gdk.Display.get_default()
    if display is not None:
        Gtk.StyleContext.add_provider_for_display(
            display, css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
        )


class TaskCard(Gtk.Box):
    def __init__(self, task, window):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        self.task = task
        self.add_css_class("task-card")

        top = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        check = Gtk.CheckButton(active=task.done, valign=Gtk.Align.START)
        check.set_tooltip_text("Mark as open" if task.done else "Mark as completed")
        check.connect("toggled", lambda *_args: window._toggle_task(task.id))
        top.append(check)

        edit_btn = Gtk.Button()
        edit_btn.add_css_class("flat")
        edit_btn.set_hexpand(True)
        edit_btn.set_halign(Gtk.Align.FILL)
        edit_btn.set_tooltip_text("Edit task")
        title = Gtk.Label(label=task.text, xalign=0, wrap=True)
        title.set_hexpand(True)
        if task.done:
            title.add_css_class("dim-label")
        edit_btn.set_child(title)
        edit_btn.connect("clicked", lambda *_args: window._edit_task(task.id))
        top.append(edit_btn)
        top.append(window._task_menu_button(task))
        self.append(top)

        meta = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        has_meta = False
        state = due_state(task)
        if task.due:
            badge = Gtk.Label(label=due_label(task))
            badge.add_css_class("caption")
            badge.add_css_class("badge")
            if state == "overdue":
                badge.add_css_class("badge-error")
            elif state == "today":
                badge.add_css_class("badge-warning")
            meta.append(badge)
            has_meta = True
        if task.priority != "normal":
            badge = Gtk.Label(label=PRIORITY_LABELS.get(task.priority, "Normal"))
            badge.add_css_class("caption")
            badge.add_css_class("badge")
            if task.priority == "urgent":
                badge.add_css_class("badge-error")
            elif task.priority == "high":
                badge.add_css_class("badge-warning")
            meta.append(badge)
            has_meta = True
        if task.tags:
            tag_text = " ".join("#" + tag for tag in task.tags[:3])
            if len(task.tags) > 3:
                tag_text += f" +{len(task.tags) - 3}"
            tags_label = Gtk.Label(label=tag_text, xalign=0)
            tags_label.add_css_class("caption")
            tags_label.add_css_class("dim-label")
            tags_label.set_hexpand(True)
            tags_label.set_halign(Gtk.Align.START)
            meta.append(tags_label)
            has_meta = True
        if has_meta:
            self.append(meta)

        if task.notes.strip():
            snippet = " ".join(task.notes.split())
            if len(snippet) > 120:
                snippet = snippet[:117] + "…"
            notes = Gtk.Label(label=snippet, xalign=0, wrap=True)
            notes.add_css_class("caption")
            notes.add_css_class("dim-label")
            self.append(notes)


class TaskListRow(Adw.ActionRow):
    def __init__(self, task, window):
        super().__init__()
        self.task = task
        self.set_activatable(True)
        self.set_tooltip_text("Click to edit task")
        self.set_title(GLib.markup_escape_text(task.text))
        parts = [task.category]
        if task.due:
            parts.append(due_label(task))
        if task.priority != "normal":
            parts.append(PRIORITY_LABELS.get(task.priority, "Normal"))
        if task.tags:
            parts.append(" ".join("#" + tag for tag in task.tags))
        if task.notes.strip():
            parts.append("has notes")
        self.set_subtitle(GLib.markup_escape_text("  •  ".join(parts)))
        self.connect("activated", lambda *_args: window._edit_task(task.id))

        check = Gtk.CheckButton(active=task.done, valign=Gtk.Align.CENTER)
        check.set_tooltip_text("Mark as open" if task.done else "Mark as completed")
        check.connect("toggled", lambda *_args: window._toggle_task(task.id))
        self.add_prefix(check)

        if task.due:
            badge = Gtk.Label(label=due_label(task))
            badge.add_css_class("caption")
            badge.add_css_class("badge")
            state = due_state(task)
            if state == "overdue":
                badge.add_css_class("badge-error")
            elif state == "today":
                badge.add_css_class("badge-warning")
            self.add_suffix(badge)
        if task.priority != "normal":
            badge = Gtk.Label(label=PRIORITY_LABELS.get(task.priority, "Normal"))
            badge.add_css_class("caption")
            badge.add_css_class("badge")
            if task.priority == "urgent":
                badge.add_css_class("badge-error")
            elif task.priority == "high":
                badge.add_css_class("badge-warning")
            self.add_suffix(badge)
        self.add_suffix(window._task_menu_button(task))


class RaptorTasksWindow(Adw.ApplicationWindow):
    def __init__(self, app):
        super().__init__(application=app)
        self.set_title("Raptor Tasks")

        self.tasks, self.lists, self.settings, self._load_notice = load_state()
        if not self.lists:
            self.lists = list(DEFAULT_LISTS)
        self._filter_list = self.settings.get("category", "All")
        if self._filter_list != "All" and self._filter_list not in self.lists:
            self._filter_list = "All"
        self._filter_status = self.settings.get("status", "all")
        self._sort_mode = self.settings.get("sort", "smart")
        self._search_text = ""
        self._search_terms = []
        self._syncing = False
        # False until the UI is fully built: signals fired while saved values
        # are applied must not save or rebuild half-built widgets.
        self._ui_ready = False
        self.set_default_size(int(self.settings["window_width"]), int(self.settings["window_height"]))
        self.connect("close-request", self._on_close_request)

        install_css()
        self._build_ui()
        self._apply_saved_settings()
        self._refresh_all()
        self._ui_ready = True
        if self._load_notice:
            self.load_banner.set_title(self._load_notice)
            self.load_banner.set_revealed(True)

    # ── UI construction ───────────────────────────────────────────────────────
    def _build_ui(self):
        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.set_content(root)

        self.view_stack = Gtk.Stack()
        self.view_stack.set_vexpand(True)
        switcher = Gtk.StackSwitcher()
        switcher.set_stack(self.view_stack)

        header = Adw.HeaderBar()
        header.set_title_widget(switcher)
        root.append(header)

        add_btn = Gtk.Button(icon_name="list-add-symbolic")
        add_btn.add_css_class("suggested-action")
        add_btn.set_tooltip_text("New task (Ctrl+N)")
        add_btn.connect("clicked", self._on_add_clicked)
        header.pack_end(add_btn)
        header.pack_end(self._build_main_menu())

        self.toast_overlay = Adw.ToastOverlay()
        self.toast_overlay.set_vexpand(True)
        root.append(self.toast_overlay)

        main = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        self.toast_overlay.set_child(main)

        self.load_banner = Adw.Banner.new("")
        self.load_banner.set_button_label("Dismiss")
        self.load_banner.connect("button-clicked", lambda *_args: self.load_banner.set_revealed(False))
        self.load_banner.set_revealed(False)
        main.append(self.load_banner)

        toolbar = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        toolbar.set_margin_top(10)
        toolbar.set_margin_bottom(6)
        toolbar.set_margin_start(14)
        toolbar.set_margin_end(14)
        main.append(toolbar)

        self.search_entry = Gtk.SearchEntry()
        self.search_entry.set_placeholder_text("Search tasks, notes or tags")
        self.search_entry.set_hexpand(True)
        self.search_entry.set_tooltip_text("Search tasks (Ctrl+F)")
        self.search_entry.connect("search-changed", self._on_search_changed)
        toolbar.append(self.search_entry)

        self.list_combo = Gtk.ComboBoxText()
        self.list_combo.set_tooltip_text("Filter by list")
        self.list_combo.set_size_request(140, -1)
        self.list_combo.connect("changed", self._on_category_changed)
        toolbar.append(self.list_combo)

        self.status_combo = Gtk.ComboBoxText()
        self.status_combo.append("all", "All tasks")
        self.status_combo.append("open", "Open")
        self.status_combo.append("done", "Completed")
        self.status_combo.set_tooltip_text("Filter by status")
        self.status_combo.set_size_request(125, -1)
        self.status_combo.connect("changed", self._on_status_changed)
        toolbar.append(self.status_combo)

        self.sort_combo = Gtk.ComboBoxText()
        for key, label in SORT_OPTIONS:
            self.sort_combo.append(key, label)
        self.sort_combo.set_tooltip_text("Sort tasks")
        self.sort_combo.set_size_request(120, -1)
        self.sort_combo.connect("changed", self._on_sort_changed)
        toolbar.append(self.sort_combo)

        summary_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        summary_box.set_margin_start(16)
        summary_box.set_margin_end(16)
        summary_box.set_margin_bottom(8)
        main.append(summary_box)

        self.summary_label = Gtk.Label(xalign=0)
        self.summary_label.add_css_class("caption")
        self.summary_label.add_css_class("dim-label")
        self.summary_label.set_hexpand(True)
        summary_box.append(self.summary_label)

        self.progress_bar = Gtk.ProgressBar()
        self.progress_bar.set_size_request(120, -1)
        self.progress_bar.set_valign(Gtk.Align.CENTER)
        self.progress_bar.set_show_text(False)
        self.progress_bar.set_tooltip_text("Completed tasks")
        summary_box.append(self.progress_bar)

        # Board view
        board_scroll = Gtk.ScrolledWindow()
        board_scroll.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.NEVER)
        board_scroll.set_vexpand(True)
        self.board_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=14)
        self.board_box.set_valign(Gtk.Align.FILL)
        self.board_box.set_vexpand(True)
        self.board_box.set_margin_top(4)
        self.board_box.set_margin_bottom(16)
        self.board_box.set_margin_start(16)
        self.board_box.set_margin_end(16)
        board_scroll.set_child(self.board_box)
        self.view_stack.add_titled(board_scroll, "board", "Board")

        # List view
        list_scroll = Gtk.ScrolledWindow()
        list_scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        list_scroll.set_vexpand(True)
        list_inner = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        list_inner.set_margin_top(4)
        list_inner.set_margin_bottom(20)
        list_inner.set_margin_start(18)
        list_inner.set_margin_end(18)
        self.list_box = Gtk.ListBox()
        self.list_box.set_selection_mode(Gtk.SelectionMode.NONE)
        self.list_box.add_css_class("boxed-list")
        self.list_empty = Adw.StatusPage()
        self.list_empty.set_icon_name("view-list-symbolic")
        self.list_empty.set_title("No tasks yet")
        self.list_empty.set_description("Add a task to start organizing your day.")
        self.list_box.set_placeholder(self.list_empty)
        list_inner.append(self.list_box)
        clamp = Adw.Clamp()
        clamp.set_maximum_size(900)
        clamp.set_tightening_threshold(700)
        clamp.set_child(list_inner)
        list_scroll.set_child(clamp)
        self.view_stack.add_titled(list_scroll, "list", "List")

        main.append(self.view_stack)
        self.view_stack.connect("notify::visible-child-name", self._on_view_changed)

        controller = Gtk.ShortcutController()
        controller.set_scope(Gtk.ShortcutScope.LOCAL)
        for trigger, callback in (
            ("<Ctrl>n", self._shortcut_new_task),
            ("<Ctrl>f", self._shortcut_focus_search),
            ("<Ctrl>1", self._shortcut_board),
            ("<Ctrl>2", self._shortcut_list),
        ):
            shortcut = Gtk.Shortcut.new(
                Gtk.ShortcutTrigger.parse_string(trigger),
                Gtk.CallbackAction.new(callback, None),
            )
            controller.add_shortcut(shortcut)
        self.add_controller(controller)

    def _build_main_menu(self):
        menu_btn = Gtk.MenuButton()
        menu_btn.set_icon_name("open-menu-symbolic")
        menu_btn.set_tooltip_text("Main menu")
        popover = Gtk.Popover()
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
        for side in ("top", "bottom", "start", "end"):
            getattr(box, f"set_margin_{side}")(6)

        def add_item(label, callback, destructive=False):
            button = Gtk.Button(label=label)
            button.add_css_class("flat")
            button.set_halign(Gtk.Align.FILL)
            if destructive:
                button.add_css_class("destructive-action")
            button.connect("clicked", lambda _button, p=popover, cb=callback: (p.popdown(), cb()))
            box.append(button)

        add_item("New task", self._on_add_clicked)
        add_item("New list…", self._on_new_list_dialog)
        add_item("Manage lists…", self._on_manage_lists)
        add_item("Clear completed…", self._on_clear_completed)
        add_item("Open data folder", self._open_data_folder)
        popover.set_child(box)
        menu_btn.set_popover(popover)
        return menu_btn

    # ── Settings and filters ──────────────────────────────────────────────────
    def _apply_saved_settings(self):
        self._syncing = True
        self._refresh_filter_combos()
        self.view_stack.set_visible_child_name(self.settings.get("view", "board"))
        self.status_combo.set_active_id(self._filter_status)
        self.sort_combo.set_active_id(self._sort_mode)
        self._syncing = False

    def _refresh_filter_combos(self):
        was_syncing = self._syncing
        self._syncing = True
        try:
            self.list_combo.remove_all()
            self.list_combo.append("All", "All lists")
            for name in self.lists:
                self.list_combo.append(name, name)
            if self._filter_list != "All" and self._filter_list not in self.lists:
                self._filter_list = "All"
            self.list_combo.set_active_id(self._filter_list)
        finally:
            self._syncing = was_syncing

    def _on_view_changed(self, stack, _param):
        if not self._ui_ready or self._syncing:
            return
        name = stack.get_visible_child_name()
        if name in ("board", "list"):
            self.settings["view"] = name
            self._save_settings()

    def _on_category_changed(self, combo):
        if not self._ui_ready or self._syncing:
            return
        name = combo.get_active_id() or "All"
        if name != "All" and name not in self.lists:
            name = "All"
        self._filter_list = name
        self._refresh_content()
        self._save_settings()

    def _on_status_changed(self, combo):
        if not self._ui_ready or self._syncing:
            return
        status = combo.get_active_id() or "all"
        if status not in ("all", "open", "done"):
            status = "all"
        self._filter_status = status
        self._refresh_content()
        self._save_settings()

    def _on_sort_changed(self, combo):
        if not self._ui_ready or self._syncing:
            return
        mode = combo.get_active_id() or "smart"
        if mode not in SORT_LABELS:
            mode = "smart"
        self._sort_mode = mode
        self._refresh_content()
        self._save_settings()

    def _on_search_changed(self, entry):
        self._search_text = entry.get_text().strip().casefold()
        self._search_terms = self._search_text.split()
        self._refresh_content()

    def _save_settings(self):
        if self._syncing:
            return False
        self.settings["category"] = self._filter_list
        self.settings["status"] = self._filter_status
        self.settings["sort"] = self._sort_mode
        self.settings["view"] = self.view_stack.get_visible_child_name() or self.settings.get("view", "board")
        return save_state(self.tasks, self.lists, self.settings)

    def _on_close_request(self, *_args):
        self.settings["window_width"] = self.get_width()
        self.settings["window_height"] = self.get_height()
        self._syncing = False
        self._save_settings()
        return False

    # ── Rendering ─────────────────────────────────────────────────────────────
    def _refresh_all(self):
        self._refresh_filter_combos()
        self._refresh_content()

    def _refresh_content(self):
        if not hasattr(self, "board_box"):
            return
        self._refresh_board()
        self._refresh_list_view()
        self._update_summary()

    def _visible_tasks(self):
        return [
            task for task in self.tasks
            if task_matches(task, self._filter_list, self._filter_status, self._search_terms)
        ]

    def _refresh_board(self):
        child = self.board_box.get_first_child()
        while child is not None:
            following = child.get_next_sibling()
            self.board_box.remove(child)
            child = following
        for list_name in self.lists:
            if self._filter_list != "All" and list_name != self._filter_list:
                continue
            self.board_box.append(self._build_column(list_name))
        self.board_box.append(self._build_new_list_column())

    def _build_column(self, list_name):
        column = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        column.add_css_class("board-column")
        column.set_size_request(310, -1)
        column.set_vexpand(True)
        column.set_valign(Gtk.Align.FILL)

        in_list = [task for task in self.tasks if task.category == list_name]
        visible = sort_tasks([
            task for task in in_list
            if task_matches(task, "All", self._filter_status, self._search_terms)
        ], self._sort_mode)

        header = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        title = Gtk.Label(label=list_name, xalign=0, wrap=True)
        title.add_css_class("column-title")
        title.set_hexpand(True)
        title.set_halign(Gtk.Align.START)
        title.set_tooltip_text(list_name)
        header.append(title)
        count = Gtk.Label(label=str(len(visible)))
        count.add_css_class("caption")
        count.add_css_class("list-count")
        count.set_valign(Gtk.Align.CENTER)
        header.append(count)
        header.append(self._list_menu_button(list_name))
        column.append(header)

        cards_scroll = Gtk.ScrolledWindow()
        cards_scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        cards_scroll.set_vexpand(True)
        cards_scroll.set_min_content_height(90)
        cards = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        cards.set_valign(Gtk.Align.START)
        if visible:
            for task in visible:
                cards.append(TaskCard(task, self))
        else:
            if in_list and (self._search_terms or self._filter_status != "all"):
                empty_text = "No matching cards"
            else:
                empty_text = "No cards yet"
            empty_label = Gtk.Label(label=empty_text)
            empty_label.add_css_class("caption")
            empty_label.add_css_class("dim-label")
            empty_label.set_margin_top(14)
            empty_label.set_margin_bottom(14)
            cards.append(empty_label)
        cards_scroll.set_child(cards)
        column.append(cards_scroll)

        quick = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        entry = Gtk.Entry()
        entry.set_placeholder_text("New card")
        entry.set_hexpand(True)
        entry.set_tooltip_text(f"Add a task to {list_name}")
        add_btn = Gtk.Button(icon_name="list-add-symbolic")
        add_btn.add_css_class("suggested-action")
        add_btn.set_tooltip_text(f"Add a task to {list_name}")
        entry.connect("activate", lambda *_args, e=entry, name=list_name: self._quick_add_task(name, e))
        add_btn.connect("clicked", lambda *_args, e=entry, name=list_name: self._quick_add_task(name, e))
        quick.append(entry)
        quick.append(add_btn)
        column.append(quick)
        return column

    def _build_new_list_column(self):
        column = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        column.add_css_class("board-column")
        column.set_size_request(270, -1)
        column.set_vexpand(True)
        column.set_valign(Gtk.Align.FILL)

        title = Gtk.Label(label="New list", xalign=0)
        title.add_css_class("column-title")
        title.set_halign(Gtk.Align.START)
        column.append(title)
        hint = Gtk.Label(label="Create another column for your tasks.", xalign=0, wrap=True)
        hint.add_css_class("caption")
        hint.add_css_class("dim-label")
        column.append(hint)

        quick = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        entry = Gtk.Entry()
        entry.set_placeholder_text("New list")
        entry.set_hexpand(True)
        add_btn = Gtk.Button(icon_name="list-add-symbolic")
        add_btn.add_css_class("suggested-action")
        add_btn.set_tooltip_text("Create list")
        entry.connect("activate", lambda *_args, e=entry: self._quick_add_list(e))
        add_btn.connect("clicked", lambda *_args, e=entry: self._quick_add_list(e))
        quick.append(entry)
        quick.append(add_btn)
        column.append(quick)
        return column

    def _refresh_list_view(self):
        child = self.list_box.get_first_child()
        while child is not None:
            following = child.get_next_sibling()
            self.list_box.remove(child)
            child = following
        visible = sort_tasks(self._visible_tasks(), self._sort_mode)
        if not self.tasks:
            self.list_empty.set_title("No tasks yet")
            self.list_empty.set_description("Add a task to start organizing your day.")
        elif not visible:
            self.list_empty.set_title("No matching tasks")
            self.list_empty.set_description("Try another search or change the list or status filters.")
        for task in visible:
            self.list_box.append(TaskListRow(task, self))

    def _update_summary(self):
        total = len(self.tasks)
        completed = sum(1 for task in self.tasks if task.done)
        open_count = total - completed
        overdue = sum(1 for task in self.tasks if not task.done and due_state(task) == "overdue")
        due_today = sum(1 for task in self.tasks if not task.done and due_state(task) == "today")
        parts = [f"{open_count} open", f"{completed} completed", f"{total} total"]
        if overdue:
            parts.append(f"{overdue} overdue")
        if due_today:
            parts.append(f"{due_today} due today")
        filtered = bool(self._search_terms) or self._filter_list != "All" or self._filter_status != "all"
        if filtered:
            parts.append(f"{len(self._visible_tasks())} shown")
        self.summary_label.set_text("  •  ".join(parts))
        self.progress_bar.set_fraction(completed / total if total else 0.0)

    # ── Row menus ─────────────────────────────────────────────────────────────
    def _task_menu_button(self, task):
        menu_btn = Gtk.MenuButton()
        menu_btn.set_icon_name("view-more-symbolic")
        menu_btn.add_css_class("flat")
        menu_btn.set_valign(Gtk.Align.CENTER)
        menu_btn.set_tooltip_text("Task actions")
        popover = Gtk.Popover()
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
        for side in ("top", "bottom", "start", "end"):
            getattr(box, f"set_margin_{side}")(6)

        def add_item(label, callback, destructive=False):
            button = Gtk.Button(label=label)
            button.add_css_class("flat")
            button.set_halign(Gtk.Align.FILL)
            if destructive:
                button.add_css_class("destructive-action")
            button.connect("clicked", lambda _b, p=popover, cb=callback: (p.popdown(), cb()))
            box.append(button)

        add_item("Edit", lambda: self._edit_task(task.id))
        add_item("Duplicate", lambda: self._duplicate_task(task.id))
        for list_name in self.lists:
            if list_name != task.category:
                add_item(
                    f"Move to {list_name}",
                    lambda target=list_name: self._move_task_to_list(task.id, target),
                )
        add_item("Delete", lambda: self._delete_task(task.id), destructive=True)
        popover.set_child(box)
        menu_btn.set_popover(popover)
        return menu_btn

    def _list_menu_button(self, list_name):
        menu_btn = Gtk.MenuButton()
        menu_btn.set_icon_name("view-more-symbolic")
        menu_btn.add_css_class("flat")
        menu_btn.set_valign(Gtk.Align.CENTER)
        menu_btn.set_tooltip_text(f"Actions for {list_name}")
        popover = Gtk.Popover()
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
        for side in ("top", "bottom", "start", "end"):
            getattr(box, f"set_margin_{side}")(6)

        def add_item(label, callback, sensitive=True, destructive=False):
            button = Gtk.Button(label=label)
            button.add_css_class("flat")
            button.set_halign(Gtk.Align.FILL)
            button.set_sensitive(sensitive)
            if destructive:
                button.add_css_class("destructive-action")
            button.connect("clicked", lambda _b, p=popover, cb=callback: (p.popdown(), cb()))
            box.append(button)

        index = self.lists.index(list_name) if list_name in self.lists else 0
        add_item("Rename list…", lambda: self._prompt_rename_list(list_name))
        add_item("Move left", lambda: self._move_list(list_name, -1), sensitive=index > 0)
        add_item("Move right", lambda: self._move_list(list_name, 1), sensitive=index < len(self.lists) - 1)
        add_item("Delete list…", lambda: self._confirm_delete_list(list_name), destructive=True)
        popover.set_child(box)
        menu_btn.set_popover(popover)
        return menu_btn

    # ── Task actions ──────────────────────────────────────────────────────────
    def _find_task(self, task_id):
        return next((task for task in self.tasks if task.id == task_id), None)

    def _on_add_clicked(self, *_args):
        default_list = self._filter_list if self._filter_list in self.lists else self.lists[0]
        dialog = TaskEditDialog(self, None, self.lists, default_list, self._on_task_saved)
        dialog.present()

    def _edit_task(self, task_id):
        task = self._find_task(task_id)
        if task is None:
            return
        dialog = TaskEditDialog(self, task, self.lists, task.category, self._on_task_saved)
        dialog.present()

    def _on_task_saved(self, task):
        updated = list(self.tasks)
        existing = next((index for index, item in enumerate(updated) if item.id == task.id), None)
        if existing is not None:
            updated[existing] = task
        else:
            updated.append(task)
        if not save_state(updated, self.lists, self.settings):
            self._toast("Couldn't save task, check file permissions")
            return False
        self.tasks = updated
        self._refresh_all()
        self._toast("Task updated" if existing is not None else "Task added")
        return True

    def _toggle_task(self, task_id):
        task = self._find_task(task_id)
        if task is None:
            return
        previous = (task.done, task.updated, task.completed_at)
        task.done = not task.done
        task.updated = int(time.time())
        task.completed_at = task.updated if task.done else 0
        if not save_state(self.tasks, self.lists, self.settings):
            task.done, task.updated, task.completed_at = previous
            self._refresh_content()
            self._toast("Couldn't save changes, check file permissions")
            return
        self._refresh_content()
        self._toast("Task completed" if task.done else "Task reopened")

    def _move_task_to_list(self, task_id, list_name):
        task = self._find_task(task_id)
        if task is None or list_name not in self.lists or task.category == list_name:
            return
        previous = (task.category, task.updated)
        task.category = list_name
        task.updated = int(time.time())
        if not save_state(self.tasks, self.lists, self.settings):
            task.category, task.updated = previous
            self._refresh_content()
            self._toast("Couldn't move the task, check file permissions")
            return
        self._refresh_content()
        self._toast(f"Moved to {list_name}")

    def _duplicate_task(self, task_id):
        task = self._find_task(task_id)
        if task is None:
            return
        copy = task.clone()
        copy.id = uuid.uuid4().hex
        copy.text = task.text + " (copy)"
        copy.done = False
        copy.completed_at = 0
        copy.created = int(time.time())
        copy.updated = copy.created
        self.tasks.append(copy)
        if not save_state(self.tasks, self.lists, self.settings):
            self.tasks.pop()
            self._toast("Couldn't duplicate the task, check file permissions")
            return
        self._refresh_content()
        self._toast("Task duplicated")

    def _delete_task(self, task_id):
        index = next((i for i, task in enumerate(self.tasks) if task.id == task_id), None)
        if index is None:
            return
        deleted = self.tasks[index]
        previous = list(self.tasks)
        self.tasks = [task for task in self.tasks if task.id != task_id]
        if not save_state(self.tasks, self.lists, self.settings):
            self.tasks = previous
            self._refresh_content()
            self._toast("Couldn't save changes, task was not deleted")
            return
        self._refresh_content()

        def undo_delete():
            restored = list(self.tasks)
            restored.insert(min(index, len(restored)), deleted)
            if not save_state(restored, self.lists, self.settings):
                self._toast("Couldn't restore the task, check file permissions")
                return
            self.tasks = restored
            self._refresh_content()
            self._toast("Task restored")

        self._toast("Task deleted", button_label="Undo", on_button=undo_delete)

    def _on_clear_completed(self, *_args):
        completed = [task for task in self.tasks if task.done]
        if not completed:
            self._toast("No completed tasks to clear")
            return
        count = len(completed)
        word = "task" if count == 1 else "tasks"

        def accept():
            cleared = [task for task in self.tasks if task.done]
            remaining = [task for task in self.tasks if not task.done]
            if not cleared:
                self._toast("No completed tasks to clear")
                return
            if not save_state(remaining, self.lists, self.settings):
                self._toast("Couldn't save changes, nothing was cleared")
                return
            self.tasks = remaining
            self._refresh_content()

            def undo_clear():
                # Put the cleared tasks back without reverting edits or new
                # tasks added after the clear.
                existing = {task.id for task in self.tasks}
                restored = list(self.tasks)
                for task in cleared:
                    if task.id not in existing:
                        restored.append(task)
                if not save_state(restored, self.lists, self.settings):
                    self._toast("Couldn't restore the tasks, check file permissions")
                    return
                self.tasks = restored
                self._refresh_content()
                self._toast("Completed tasks restored")

            self._toast(f"Cleared {len(cleared)} completed {word}", button_label="Undo", on_button=undo_clear)

        ConfirmDialog(
            self,
            "Clear completed tasks?",
            f"Remove {count} completed {word}? You can undo this right away.",
            "Clear",
            accept,
        ).present()

    # ── List actions ──────────────────────────────────────────────────────────
    def _quick_add_task(self, list_name, entry):
        text = entry.get_text().strip()
        if not text:
            return
        task = Task(text, list_name)
        self.tasks.append(task)
        if not save_state(self.tasks, self.lists, self.settings):
            self.tasks.pop()
            self._toast("Couldn't save the task, check file permissions")
            return
        self._refresh_content()

    def _quick_add_list(self, entry):
        error = self._create_list(entry.get_text())
        if error:
            self._toast(error)

    def _create_list(self, name, notify=True):
        clean = _clean_name(name)
        if not clean:
            return "Write a list name first."
        if any(existing.casefold() == clean.casefold() for existing in self.lists):
            return "That list already exists."
        previous = list(self.lists)
        self.lists.append(clean)
        if not save_state(self.tasks, self.lists, self.settings):
            self.lists = previous
            return "Couldn't save the list, check file permissions."
        self._refresh_all()
        if notify:
            self._toast(f"List '{clean}' added")
        return None

    def _rename_list(self, current, new_name, notify=True):
        clean = _clean_name(new_name)
        if not clean:
            return "Write a list name first."
        if current not in self.lists:
            return "That list no longer exists."
        if any(name.casefold() == clean.casefold() and name != current for name in self.lists):
            return "That list name is already used."
        if clean == current:
            return None
        index = self.lists.index(current)
        previous_lists = list(self.lists)
        previous_categories = {task.id: task.category for task in self.tasks}
        previous_filter = self._filter_list
        previous_setting = self.settings.get("category")
        self.lists[index] = clean
        for task in self.tasks:
            if task.category == current:
                task.category = clean
        if self._filter_list == current:
            self._filter_list = clean
        self.settings["category"] = self._filter_list
        if not save_state(self.tasks, self.lists, self.settings):
            self.lists = previous_lists
            for task in self.tasks:
                task.category = previous_categories.get(task.id, task.category)
            self._filter_list = previous_filter
            self.settings["category"] = previous_setting
            return "Couldn't save the list, check file permissions."
        self._refresh_all()
        if notify:
            self._toast(f"List renamed to '{clean}'")
        return None

    def _delete_list(self, current, notify=True):
        if current not in self.lists:
            return "That list no longer exists."
        if len(self.lists) <= 1:
            return "Keep at least one list."
        index = self.lists.index(current)
        fallback = self.lists[index - 1] if index > 0 else self.lists[1]
        moved = sum(1 for task in self.tasks if task.category == current)
        previous_lists = list(self.lists)
        previous_categories = {task.id: task.category for task in self.tasks}
        previous_filter = self._filter_list
        previous_setting = self.settings.get("category")
        self.lists = [name for name in self.lists if name != current]
        for task in self.tasks:
            if task.category == current:
                task.category = fallback
        if self._filter_list == current:
            self._filter_list = "All"
        self.settings["category"] = self._filter_list
        if not save_state(self.tasks, self.lists, self.settings):
            self.lists = previous_lists
            for task in self.tasks:
                task.category = previous_categories.get(task.id, task.category)
            self._filter_list = previous_filter
            self.settings["category"] = previous_setting
            return "Couldn't save the list, check file permissions."
        self._refresh_all()
        if notify:
            if moved:
                word = "task" if moved == 1 else "tasks"
                self._toast(f"List '{current}' deleted; {moved} {word} moved to '{fallback}'")
            else:
                self._toast(f"List '{current}' deleted")
        return None

    def _delete_list_checked(self, current):
        error = self._delete_list(current)
        if error:
            self._toast(error)

    def _move_list(self, current, delta):
        if current not in self.lists:
            return
        index = self.lists.index(current)
        new_index = index + delta
        if new_index < 0 or new_index >= len(self.lists):
            return
        previous = list(self.lists)
        self.lists[index], self.lists[new_index] = self.lists[new_index], self.lists[index]
        if not save_state(self.tasks, self.lists, self.settings):
            self.lists = previous
            self._toast("Couldn't save the list order, check file permissions")
            return
        self._refresh_all()

    def _on_new_list_dialog(self, *_args):
        NameDialog(self, "New list", "Create", "", self._create_list).present()

    def _prompt_rename_list(self, current):
        NameDialog(
            self, "Rename list", "Rename", current,
            lambda new_name: self._rename_list(current, new_name),
        ).present()

    def _confirm_delete_list(self, current):
        if current not in self.lists:
            return
        if len(self.lists) <= 1:
            self._toast("Keep at least one list.")
            return
        index = self.lists.index(current)
        fallback = self.lists[index - 1] if index > 0 else self.lists[1]
        count = sum(1 for task in self.tasks if task.category == current)
        if count:
            word = "task" if count == 1 else "tasks"
            detail = f"Delete '{current}'? {count} {word} will move to '{fallback}'."
        else:
            detail = f"Delete the empty list '{current}'?"
        ConfirmDialog(
            self, "Delete list?", detail, "Delete",
            lambda: self._delete_list_checked(current),
        ).present()

    def _on_manage_lists(self, *_args):
        ListsDialog(self).present()

    def _open_data_folder(self, *_args):
        try:
            CONFIG_FILE.parent.mkdir(parents=True, exist_ok=True)
            Gio.AppInfo.launch_default_for_uri(CONFIG_FILE.parent.as_uri(), None)
        except (OSError, ValueError, GLib.Error) as exc:
            self._toast(f"Couldn't open the data folder: {exc}")

    # ── Keyboard shortcuts ────────────────────────────────────────────────────
    def _shortcut_new_task(self, *_args):
        self._on_add_clicked()
        return True

    def _shortcut_focus_search(self, *_args):
        self.search_entry.grab_focus()
        return True

    def _shortcut_board(self, *_args):
        self.view_stack.set_visible_child_name("board")
        return True

    def _shortcut_list(self, *_args):
        self.view_stack.set_visible_child_name("list")
        return True

    def _toast(self, message, button_label=None, on_button=None):
        toast = Adw.Toast.new(message)
        toast.set_timeout(5 if button_label else 2)
        if button_label:
            toast.set_button_label(button_label)
            if on_button is not None:
                toast.connect("button-clicked", lambda *_args: on_button())
        self.toast_overlay.add_toast(toast)


class TaskEditDialog(Adw.Window):
    def __init__(self, parent, task, lists, default_list, on_save):
        super().__init__(transient_for=parent, modal=True)
        self._on_save = on_save
        self._editing = task is not None
        self._lists = list(lists) or ["Personal"]
        if task is not None:
            self._task = task.clone()
        else:
            initial_list = default_list if default_list in self._lists else self._lists[0]
            self._task = Task("", initial_list)
        self.set_title("Edit task" if self._editing else "New task")
        self.set_default_size(500, 640)
        self._build_ui()

    def _build_ui(self):
        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.set_content(root)

        header = Adw.HeaderBar()
        heading = Gtk.Label(label="Edit task" if self._editing else "New task")
        heading.add_css_class("heading")
        header.set_title_widget(heading)
        root.append(header)

        scroll = Gtk.ScrolledWindow()
        scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        scroll.set_vexpand(True)
        root.append(scroll)

        content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
        content.set_margin_top(16)
        content.set_margin_bottom(18)
        content.set_margin_start(18)
        content.set_margin_end(18)
        scroll.set_child(content)

        group = Adw.PreferencesGroup()
        content.append(group)

        self.text_row = Adw.EntryRow(title="Task")
        self.text_row.set_text(self._task.text)
        self.text_row.connect("entry-activated", self._on_save_clicked)
        self.text_row.connect("changed", self._on_field_changed)
        group.add(self.text_row)

        self.list_row = Adw.ComboRow(title="List")
        self.list_row.set_model(Gtk.StringList.new(self._lists))
        current_list = self._task.category if self._task.category in self._lists else self._lists[0]
        self.list_row.set_selected(self._lists.index(current_list))
        group.add(self.list_row)

        self.priority_row = Adw.ComboRow(title="Priority")
        self.priority_row.set_model(Gtk.StringList.new([label for _key, label in PRIORITIES]))
        priority_keys = [key for key, _label in PRIORITIES]
        self.priority_row.set_selected(
            priority_keys.index(self._task.priority) if self._task.priority in priority_keys else 1
        )
        group.add(self.priority_row)

        self.due_row = Adw.EntryRow(title="Due date")
        self.due_row.set_text(self._task.due)
        self.due_row.set_tooltip_text("Due date as YYYY-MM-DD; leave empty for no date")
        self.due_row.connect("changed", self._on_field_changed)
        today_btn = Gtk.Button(label="Today")
        today_btn.add_css_class("flat")
        today_btn.set_valign(Gtk.Align.CENTER)
        today_btn.set_tooltip_text("Set due date to today")
        today_btn.connect("clicked", lambda *_args: self.due_row.set_text(date.today().isoformat()))
        self.due_row.add_suffix(today_btn)
        clear_btn = Gtk.Button(icon_name="edit-clear-symbolic")
        clear_btn.add_css_class("flat")
        clear_btn.set_valign(Gtk.Align.CENTER)
        clear_btn.set_tooltip_text("Clear due date")
        clear_btn.connect("clicked", lambda *_args: self.due_row.set_text(""))
        self.due_row.add_suffix(clear_btn)
        group.add(self.due_row)

        self.tags_row = Adw.EntryRow(title="Tags")
        self.tags_row.set_text(", ".join(self._task.tags))
        self.tags_row.set_tooltip_text("Separate tags with commas")
        group.add(self.tags_row)

        notes_label = Gtk.Label(label="Notes", xalign=0)
        notes_label.add_css_class("heading")
        content.append(notes_label)

        notes_frame = Gtk.Frame()
        notes_scroll = Gtk.ScrolledWindow()
        notes_scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        notes_scroll.set_min_content_height(120)
        self.notes_view = Gtk.TextView()
        self.notes_view.set_wrap_mode(Gtk.WrapMode.WORD_CHAR)
        self.notes_view.set_top_margin(10)
        self.notes_view.set_bottom_margin(10)
        self.notes_view.set_left_margin(10)
        self.notes_view.set_right_margin(10)
        self.notes_view.get_buffer().set_text(self._task.notes or "")
        notes_scroll.set_child(self.notes_view)
        notes_frame.set_child(notes_scroll)
        content.append(notes_frame)

        self.error_label = Gtk.Label(label="", xalign=0, wrap=True)
        self.error_label.add_css_class("error")
        self.error_label.set_visible(False)
        content.append(self.error_label)

        button_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        button_box.set_halign(Gtk.Align.END)
        content.append(button_box)
        cancel_btn = Gtk.Button(label="Cancel")
        cancel_btn.connect("clicked", lambda *_args: self.close())
        button_box.append(cancel_btn)
        save_btn = Gtk.Button(label="Save")
        save_btn.add_css_class("suggested-action")
        save_btn.connect("clicked", self._on_save_clicked)
        button_box.append(save_btn)

        self.connect("map", lambda *_args: self.text_row.grab_focus())
        controller = Gtk.ShortcutController()
        controller.set_scope(Gtk.ShortcutScope.LOCAL)
        for trigger, callback in (
            ("Escape", self._on_escape_pressed),
            ("<Ctrl>s", self._on_save_shortcut),
        ):
            controller.add_shortcut(Gtk.Shortcut.new(
                Gtk.ShortcutTrigger.parse_string(trigger),
                Gtk.CallbackAction.new(callback, None),
            ))
        self.add_controller(controller)

    def _on_escape_pressed(self, *_args):
        self.close()
        return True

    def _on_save_shortcut(self, *_args):
        self._on_save_clicked()
        return True

    def _on_field_changed(self, *_args):
        self.error_label.set_visible(False)
        self.text_row.remove_css_class("error")
        self.due_row.remove_css_class("error")

    def _show_error(self, message, row=None):
        self.error_label.set_text(message)
        self.error_label.set_visible(True)
        if row is not None:
            row.add_css_class("error")
            row.grab_focus()

    def _on_save_clicked(self, *_args):
        text = self.text_row.get_text().strip()
        if not text:
            self._show_error("Write something first, a task needs text.", self.text_row)
            return
        due_text = self.due_row.get_text().strip()
        due = valid_due(due_text)
        if due_text and not due:
            self._show_error("Use YYYY-MM-DD for the due date, or leave it empty.", self.due_row)
            return

        list_index = self.list_row.get_selected()
        list_name = self._lists[list_index] if 0 <= list_index < len(self._lists) else self._lists[0]
        priority_keys = [key for key, _label in PRIORITIES]
        priority_index = self.priority_row.get_selected()
        priority = priority_keys[priority_index] if 0 <= priority_index < len(priority_keys) else "normal"
        buffer = self.notes_view.get_buffer()
        notes = buffer.get_text(buffer.get_start_iter(), buffer.get_end_iter(), False).strip()
        tags = _normalize_tags(self.tags_row.get_text())

        if self._editing:
            self._task.text = text
            self._task.category = list_name
            self._task.priority = priority
            self._task.due = due
            self._task.notes = notes
            self._task.tags = tags
            self._task.updated = int(time.time())
            saved = self._task
        else:
            saved = Task(
                text, list_name, priority=priority, due=due,
                notes=notes, tags=tags,
            )
        if self._on_save(saved) is not False:
            self.close()


class NameDialog(Adw.Window):
    def __init__(self, parent, title, action_label, initial, on_accept):
        super().__init__(transient_for=parent, modal=True)
        self._on_accept = on_accept
        self.set_title(title)
        self.set_default_size(420, 240)

        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.set_content(root)
        header = Adw.HeaderBar()
        heading = Gtk.Label(label=title)
        heading.add_css_class("heading")
        header.set_title_widget(heading)
        root.append(header)

        content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
        content.set_margin_top(18)
        content.set_margin_bottom(18)
        content.set_margin_start(18)
        content.set_margin_end(18)
        root.append(content)

        group = Adw.PreferencesGroup()
        content.append(group)
        self.entry = Adw.EntryRow(title="Name")
        self.entry.set_text(initial)
        self.entry.connect("entry-activated", self._submit)
        self.entry.connect("changed", self._on_changed)
        group.add(self.entry)

        self.error_label = Gtk.Label(label="", xalign=0, wrap=True)
        self.error_label.add_css_class("error")
        self.error_label.set_visible(False)
        content.append(self.error_label)

        button_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        button_box.set_halign(Gtk.Align.END)
        content.append(button_box)
        cancel_btn = Gtk.Button(label="Cancel")
        cancel_btn.connect("clicked", lambda *_args: self.close())
        button_box.append(cancel_btn)
        accept_btn = Gtk.Button(label=action_label)
        accept_btn.add_css_class("suggested-action")
        accept_btn.connect("clicked", self._submit)
        button_box.append(accept_btn)

        self.connect("map", lambda *_args: self.entry.grab_focus())
        controller = Gtk.ShortcutController()
        controller.set_scope(Gtk.ShortcutScope.LOCAL)
        controller.add_shortcut(Gtk.Shortcut.new(
            Gtk.ShortcutTrigger.parse_string("Escape"),
            Gtk.CallbackAction.new(self._on_escape_pressed, None),
        ))
        self.add_controller(controller)

    def _on_escape_pressed(self, *_args):
        self.close()
        return True

    def _on_changed(self, *_args):
        self.error_label.set_visible(False)
        self.entry.remove_css_class("error")

    def _submit(self, *_args):
        name = _clean_name(self.entry.get_text())
        if not name:
            self.error_label.set_text("Write a name first.")
            self.error_label.set_visible(True)
            self.entry.add_css_class("error")
            self.entry.grab_focus()
            return
        result = self._on_accept(name)
        if isinstance(result, str) and result:
            self.error_label.set_text(result)
            self.error_label.set_visible(True)
            self.entry.add_css_class("error")
            self.entry.grab_focus()
            return
        self.close()


class ConfirmDialog(Adw.Window):
    def __init__(self, parent, title, detail, action_label, on_accept, destructive=True):
        super().__init__(transient_for=parent, modal=True)
        self._on_accept = on_accept
        self.set_title(title)
        self.set_default_size(450, 230)

        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.set_content(root)
        header = Adw.HeaderBar()
        heading = Gtk.Label(label=title)
        heading.add_css_class("heading")
        header.set_title_widget(heading)
        root.append(header)

        content = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16)
        content.set_margin_top(18)
        content.set_margin_bottom(18)
        content.set_margin_start(20)
        content.set_margin_end(20)
        root.append(content)

        message = Gtk.Label(label=detail, xalign=0, wrap=True)
        content.append(message)

        button_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        button_box.set_halign(Gtk.Align.END)
        content.append(button_box)
        cancel_btn = Gtk.Button(label="Cancel")
        cancel_btn.connect("clicked", lambda *_args: self.close())
        button_box.append(cancel_btn)
        accept_btn = Gtk.Button(label=action_label)
        accept_btn.add_css_class("destructive-action" if destructive else "suggested-action")
        accept_btn.connect("clicked", self._accept)
        button_box.append(accept_btn)

        controller = Gtk.ShortcutController()
        controller.set_scope(Gtk.ShortcutScope.LOCAL)
        controller.add_shortcut(Gtk.Shortcut.new(
            Gtk.ShortcutTrigger.parse_string("Escape"),
            Gtk.CallbackAction.new(self._on_escape_pressed, None),
        ))
        self.add_controller(controller)

    def _on_escape_pressed(self, *_args):
        self.close()
        return True

    def _accept(self, *_args):
        self.close()
        self._on_accept()


class ListsDialog(Adw.Window):
    def __init__(self, main_window):
        super().__init__(transient_for=main_window, modal=True)
        self._main = main_window
        self.set_title("Manage lists")
        self.set_default_size(500, 540)

        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.set_content(root)
        header = Adw.HeaderBar()
        heading = Gtk.Label(label="Manage lists")
        heading.add_css_class("heading")
        header.set_title_widget(heading)
        root.append(header)

        self.toast_overlay = Adw.ToastOverlay()
        self.toast_overlay.set_vexpand(True)
        root.append(self.toast_overlay)

        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        self.toast_overlay.set_child(outer)
        scroll = Gtk.ScrolledWindow()
        scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        scroll.set_vexpand(True)
        outer.append(scroll)

        self.rows_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
        self.rows_box.set_margin_top(16)
        self.rows_box.set_margin_bottom(18)
        self.rows_box.set_margin_start(18)
        self.rows_box.set_margin_end(18)
        scroll.set_child(self.rows_box)
        self.lists_group = None

        add_group = Adw.PreferencesGroup(title="Add a list")
        self.rows_box.append(add_group)
        self.new_row = Adw.EntryRow(title="List name")
        self.new_row.connect("entry-activated", self._on_add_clicked)
        add_btn = Gtk.Button(label="Add")
        add_btn.add_css_class("suggested-action")
        add_btn.set_valign(Gtk.Align.CENTER)
        add_btn.connect("clicked", self._on_add_clicked)
        self.new_row.add_suffix(add_btn)
        add_group.add(self.new_row)

        controller = Gtk.ShortcutController()
        controller.set_scope(Gtk.ShortcutScope.LOCAL)
        controller.add_shortcut(Gtk.Shortcut.new(
            Gtk.ShortcutTrigger.parse_string("Escape"),
            Gtk.CallbackAction.new(self._on_escape_pressed, None),
        ))
        self.add_controller(controller)
        self._populate()

    def _on_escape_pressed(self, *_args):
        self.close()
        return True

    def _toast(self, message):
        toast = Adw.Toast.new(message)
        toast.set_timeout(2)
        self.toast_overlay.add_toast(toast)

    def _populate(self):
        if self.lists_group is not None:
            self.rows_box.remove(self.lists_group)
        group = Adw.PreferencesGroup(title="Your lists")
        for name in self._main.lists:
            count = sum(1 for task in self._main.tasks if task.category == name)
            word = "task" if count == 1 else "tasks"
            row = Adw.ActionRow(
                title=GLib.markup_escape_text(name),
                subtitle=f"{count} {word}",
            )
            rename_btn = Gtk.Button(label="Rename")
            rename_btn.add_css_class("flat")
            rename_btn.set_valign(Gtk.Align.CENTER)
            rename_btn.connect("clicked", lambda _b, item=name: self._rename(item))
            row.add_suffix(rename_btn)
            delete_btn = Gtk.Button(label="Delete")
            delete_btn.add_css_class("flat")
            delete_btn.add_css_class("destructive-action")
            delete_btn.set_valign(Gtk.Align.CENTER)
            delete_btn.connect("clicked", lambda _b, item=name: self._confirm_delete(item))
            row.add_suffix(delete_btn)
            group.add(row)
        self.rows_box.prepend(group)
        self.lists_group = group

    def _on_add_clicked(self, *_args):
        error = self._main._create_list(self.new_row.get_text(), notify=False)
        if error:
            self._toast(error)
            return
        self.new_row.set_text("")
        self._toast("List added")
        self._populate()

    def _rename(self, name):
        def accept(new_name):
            error = self._main._rename_list(name, new_name, notify=False)
            if error:
                return error
            self._toast("List renamed")
            self._populate()
            return None

        NameDialog(self, "Rename list", "Rename", name, accept).present()

    def _confirm_delete(self, name):
        if len(self._main.lists) <= 1:
            self._toast("Keep at least one list.")
            return
        index = self._main.lists.index(name)
        fallback = self._main.lists[index - 1] if index > 0 else self._main.lists[1]
        count = sum(1 for task in self._main.tasks if task.category == name)
        if count:
            word = "task" if count == 1 else "tasks"
            detail = f"Delete '{name}'? {count} {word} will move to '{fallback}'."
        else:
            detail = f"Delete the empty list '{name}'?"

        def accept():
            error = self._main._delete_list(name, notify=False)
            if error:
                self._toast(error)
                return
            self._toast("List deleted")
            self._populate()

        ConfirmDialog(self, "Delete list?", detail, "Delete", accept).present()


class RaptorTasksApp(Adw.Application):
    def __init__(self):
        super().__init__(application_id="io.github.cerberus9dev.RaptorTasks")
        self.win = None
        self.connect("activate", self.on_activate)

    def on_activate(self, app):
        # A second launch raises the window we already have instead of opening
        # another copy with its own in-memory task list.
        if self.win is None:
            self.win = RaptorTasksWindow(app)
            self.win.connect("destroy", self._on_window_destroyed)
        self.win.present()

    def _on_window_destroyed(self, *_args):
        self.win = None


def main():
    app = RaptorTasksApp()
    return app.run(sys.argv)


if __name__ == "__main__":
    sys.exit(main())
PYEOF
chmod +x /usr/bin/raptor-tasks

# ── .desktop ──────────────────────────────────────────────────────────────────
cat << 'EOF' > /usr/share/applications/io.github.cerberus9dev.RaptorTasks.desktop
[Desktop Entry]
Version=1.1
Type=Application
Name=Raptor Tasks
GenericName=Task Manager
Comment=Board and list task manager with lists, priorities, due dates and notes
Exec=/usr/bin/raptor-tasks
TryExec=/usr/bin/raptor-tasks
Icon=raptor-tasks
Terminal=false
Categories=X-RaptorOS;Utility;
Keywords=tasks;todo;notes;reminders;board;planner;
StartupNotify=true
StartupWMClass=io.github.cerberus9dev.RaptorTasks
X-KDE-SubstituteUID=false
EOF

# ── Icon ──────────────────────────────────────────────────────────────────────
cat << 'SVGEOF' > /usr/share/icons/hicolor/scalable/apps/raptor-tasks.svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <defs>
    <radialGradient id="bg" cx="50%" cy="50%" r="50%">
      <stop offset="0%" stop-color="#203d52"/>
      <stop offset="100%" stop-color="#0b1118"/>
    </radialGradient>
  </defs>
  <circle cx="32" cy="32" r="30" fill="url(#bg)"/>
  <circle cx="32" cy="32" r="24" fill="none" stroke="#8bd4f1" stroke-width="1.5"
          stroke-dasharray="12 4" stroke-linecap="round"/>
  <rect x="16" y="18" width="32" height="28" rx="2" fill="none" stroke="#8bd4f1" stroke-width="2"/>
  <line x1="20" y1="28" x2="44" y2="28" stroke="#8bd4f1" stroke-width="2" stroke-linecap="round"/>
  <line x1="20" y1="34" x2="36" y2="34" stroke="#8bd4f1" stroke-width="2" stroke-linecap="round"/>
  <line x1="20" y1="40" x2="32" y2="40" stroke="#8bd4f1" stroke-width="2" stroke-linecap="round"/>
  <circle cx="48" cy="16" r="8" fill="#f5b85c"/>
  <line x1="48" y1="12" x2="48" y2="20" stroke="white" stroke-width="2" stroke-linecap="round"/>
  <line x1="44" y1="16" x2="52" y2="16" stroke="white" stroke-width="2" stroke-linecap="round"/>
</svg>
SVGEOF

gtk-update-icon-cache -f /usr/share/icons/hicolor/ 2>/dev/null || true
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database /usr/share/applications 2>/dev/null || true

# ── Self-check ────────────────────────────────────────────────────────────────
RAPTOR_EXPECTED_PAYLOAD="
/usr/bin/raptor-tasks
/usr/share/applications/io.github.cerberus9dev.RaptorTasks.desktop
"
raptor_missing=""
for raptor_f in $RAPTOR_EXPECTED_PAYLOAD; do
    [ -s "$raptor_f" ] || raptor_missing="$raptor_missing $raptor_f"
done
if [ -n "$raptor_missing" ]; then
    echo "RAPTOR_TASKS_PAYLOAD_MISSING:$raptor_missing" >&2
    exit 1
fi
# Syntax-check the generated GUI, and make sure the GTK/Adwaita bindings it
# needs are actually installed, a missing python3-gi used to crash at launch
# with a bare traceback instead of failing the install with a clear message.
python3 - <<'PY'
import ast
with open("/usr/bin/raptor-tasks", encoding="utf-8") as source:
    ast.parse(source.read(), filename="/usr/bin/raptor-tasks")
PY
if ! python3 -c "import gi; gi.require_version('Gtk', '4.0'); gi.require_version('Adw', '1'); from gi.repository import Gtk, Adw" 2>/dev/null; then
    echo "RAPTOR_TASKS_MISSING_DEPS: python3-gi / libadwaita bindings not found, install python3-gi and gir1.2-adw-1" >&2
    exit 1
fi
echo "RAPTOR_TASKS_READY payload=$(echo $RAPTOR_EXPECTED_PAYLOAD | wc -w | tr -d ' ') files verified"
echo "Raptor Tasks installed successfully."
