#!/usr/bin/env python3
"""End-to-end tests for the Raptor OS backup helper.

The system image tests use a fake rpm-ostree/ostree pair backed by a JSON state
file. They exercise real manifest creation, pin/unpin calls, retention,
deletion, validation, and the rpm-ostree deploy command. Steam and application
tests use real temporary folders and real copy/restore operations.
"""

import ast
import hashlib
import json
import os
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import traceback
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / "files" / "scripts" / "raptor-update" / "backup-helper.py"

FAKE_RPM_OSTREE = r'''#!/usr/bin/env python3
import json
import os
import sys
from pathlib import Path

state_path = Path(os.environ["FAKE_OSTREE_STATE"])
log_path = Path(os.environ["FAKE_OSTREE_LOG"])
args = sys.argv[1:]
with log_path.open("a", encoding="utf-8") as log:
    log.write(" ".join(args) + "\n")
state = json.loads(state_path.read_text(encoding="utf-8"))
deployments = state["deployments"]

if args == ["status", "--json"]:
    print(json.dumps({"deployments": deployments}))
    sys.exit(0)

if len(args) == 2 and args[0] == "deploy":
    if os.environ.get("FAKE_DEPLOY_FAIL") == "1":
        print("fake deploy failure", file=sys.stderr)
        sys.exit(23)
    if os.environ.get("FAKE_DEPLOY_NOOP") == "1":
        print("No deployment change.")
        sys.exit(0)
    checksum = args[1]
    template = next((item for item in deployments if item.get("checksum") == checksum), None)
    if template is None:
        print("unknown image", file=sys.stderr)
        sys.exit(4)
    for item in deployments:
        item["staged"] = False
    clone = dict(template)
    clone["booted"] = False
    clone["staged"] = True
    clone["pinned"] = False
    deployments.insert(0, clone)
    state_path.write_text(json.dumps(state), encoding="utf-8")
    print("Staging deployment " + checksum)
    sys.exit(0)

print("unexpected rpm-ostree command: " + " ".join(args), file=sys.stderr)
sys.exit(99)
'''

FAKE_OSTREE = r'''#!/usr/bin/env python3
import json
import os
import sys
from pathlib import Path

state_path = Path(os.environ["FAKE_OSTREE_STATE"])
log_path = Path(os.environ["FAKE_OSTREE_LOG"])
args = sys.argv[1:]
with log_path.open("a", encoding="utf-8") as log:
    log.write("ostree " + " ".join(args) + "\n")
state = json.loads(state_path.read_text(encoding="utf-8"))
deployments = state["deployments"]

if len(args) == 3 and args[:2] == ["admin", "pin"] and args[2].isdigit():
    index = int(args[2])
    deployments[index]["pinned"] = True
    state_path.write_text(json.dumps(state), encoding="utf-8")
    sys.exit(0)
if len(args) == 4 and args[:3] == ["admin", "pin", "--unpin"] and args[3].isdigit():
    index = int(args[3])
    deployments[index]["pinned"] = False
    state_path.write_text(json.dumps(state), encoding="utf-8")
    sys.exit(0)
print("unexpected ostree command: " + " ".join(args), file=sys.stderr)
sys.exit(98)
'''


def make_deployment(checksum_hex, version, stamp, booted=False, staged=False, pinned=False):
    return {
        "checksum": checksum_hex if len(checksum_hex) == 64 else checksum_hex * 64,
        "version": version,
        "timestamp": stamp,
        "booted": booted,
        "staged": staged,
        "pinned": pinned,
        "osname": "bazzite",
        "origin": "ostree-image-signed:docker://ghcr.io/cerberus9-dev/raptor-os:latest",
        "container-image-reference": (
            "ostree-image-signed:docker://ghcr.io/cerberus9-dev/raptor-os:latest"
        ),
    }


def load_manifest(directory):
    return json.loads((Path(directory) / "manifest.json").read_text(encoding="utf-8"))


def set_created(directory, created_at):
    directory = Path(directory)
    manifest = load_manifest(directory)
    manifest["created_at"] = created_at
    manifest.pop("integrity", None)
    body = json.dumps(manifest, sort_keys=True, separators=(",", ":"))
    manifest["integrity"] = hashlib.sha256(body.encode("utf-8")).hexdigest()
    (directory / "manifest.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")


class Harness:
    def __init__(self):
        self.temp = Path(tempfile.mkdtemp(prefix="raptor-backup-tests-"))
        self.fakebin = self.temp / "fakebin"
        self.fakebin.mkdir()
        for name, text in (("rpm-ostree", FAKE_RPM_OSTREE), ("ostree", FAKE_OSTREE)):
            path = self.fakebin / name
            path.write_text(text, encoding="utf-8")
            path.chmod(0o755)
        self.sys_root = self.temp / "system-root"
        self.sys_dest = self.sys_root / "backups" / "system-images"
        self.sys_state = self.temp / "ostree-state.json"
        self.sys_log = self.temp / "ostree.log"
        self.home = self.temp / "home"
        self.home.mkdir()
        self.user_root = self.home / "Raptor-Backups"
        self.state_home = self.home / ".local" / "state"
        self.settings_file = self.state_home / "raptor-update" / "settings.json"
        self.steam_root = self.temp / "steam"
        self.library_two = self.temp / "library-two"
        self.base_env = os.environ.copy()
        for key in list(self.base_env):
            if key.startswith(("RAPTOR_", "FAKE_")):
                self.base_env.pop(key)
        self.base_env.update(
            {
                "HOME": str(self.home),
                "XDG_STATE_HOME": str(self.state_home),
                "RAPTOR_BACKUP_SYSTEM_ROOT": str(self.sys_root),
                "RAPTOR_BACKUP_SETTINGS_FILE": str(self.settings_file),
                "RAPTOR_BACKUP_USER_ROOT": str(self.user_root),
                "RAPTOR_STEAM_ROOT": str(self.steam_root),
                "RAPTOR_RPM_OSTREE_BIN": str(self.fakebin / "rpm-ostree"),
                "RAPTOR_OSTREE_BIN": str(self.fakebin / "ostree"),
                "FAKE_OSTREE_STATE": str(self.sys_state),
                "FAKE_OSTREE_LOG": str(self.sys_log),
                "PATH": str(self.fakebin) + os.pathsep + os.environ.get("PATH", ""),
            }
        )
        self.checks = 0

    def write_state(self, deployments):
        self.sys_state.write_text(json.dumps({"deployments": deployments}), encoding="utf-8")

    def state(self):
        return json.loads(self.sys_state.read_text(encoding="utf-8"))["deployments"]

    def log_text(self):
        return self.sys_log.read_text(encoding="utf-8") if self.sys_log.exists() else ""

    def clear_log(self):
        if self.sys_log.exists():
            self.sys_log.unlink()

    def env(self, extra=None):
        result = dict(self.base_env)
        if extra:
            result.update({key: str(value) for key, value in extra.items()})
        return result

    def run(self, args, extra_env=None, expect=0, timeout=120, input_text=None):
        result = subprocess.run(
            [str(HELPER)] + list(args),
            check=False,
            env=self.env(extra_env),
            input=input_text,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        if expect is not None:
            self.expect(
                result.returncode == expect,
                f"{' '.join(args[:2])}: expected exit {expect}, got {result.returncode}. "
                f"stdout={result.stdout[-600:]!r} stderr={result.stderr[-600:]!r}",
            )
        return result

    def run_json(self, args, extra_env=None, expect=0, timeout=120, input_text=None):
        result = self.run(
            args, extra_env=extra_env, expect=expect, timeout=timeout, input_text=input_text)
        try:
            return json.loads(result.stdout)
        except ValueError as exc:
            raise AssertionError(
                f"{' '.join(args)} did not return JSON: {exc}; stdout={result.stdout[:400]!r}"
            ) from exc

    def expect(self, condition, message):
        if not condition:
            raise AssertionError(message)
        self.checks += 1

    def write_settings(self, **changes):
        data = {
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
        data.update(changes)
        self.settings_file.parent.mkdir(parents=True, exist_ok=True)
        self.settings_file.write_text(json.dumps(data, indent=2), encoding="utf-8")
        self.settings_file.chmod(0o600)

    def cleanup(self):
        shutil.rmtree(self.temp, ignore_errors=True)


def run_parallel(harness, commands):
    with ThreadPoolExecutor(max_workers=len(commands)) as pool:
        return list(pool.map(
            lambda args: subprocess.run(
                [str(HELPER)] + list(args),
                check=False,
                env=harness.env(),
                capture_output=True,
                text=True,
                timeout=30,
            ),
            commands,
        ))


def test_system_images(h):
    print("PASS: system image backups")
    a = "a" * 64
    b = "b" * 64
    c = "c" * 64
    d = "d" * 64
    h.write_state([make_deployment(a, "Raptor 1", "2026-12-01T10:00:00Z", booted=True)])
    config = h.run_json(["set-system-config"])
    h.expect(config["enabled"] is False, "system backups must be disabled by default")
    h.expect(config["retention"] == 3, "default system retention should be 3")
    h.expect(not h.sys_dest.exists(), "disabled config must not create the destination")
    state = h.run_json(["path-state"])
    h.expect(state["system_destination_exists"] is False, "destination should not exist")
    h.expect(state["system_manifest_count"] == 0, "destination should have no manifests")
    status = h.run_json(["status"])
    h.expect(status["system"]["enabled"] is False, "status should report system backups off")
    h.expect(status["total_bytes"] == 0, "fresh install should have zero backup usage")
    h.expect(status["steam_games"]["destination_exists"] is False, "Steam games dir absent")
    h.expect(status["steam_config"]["destination_exists"] is False, "Steam saves dir absent")
    h.expect(status["apps"]["destination_exists"] is False, "apps dir absent")
    # A disabled system backup does nothing and never creates a directory.
    result = h.run(["system-backup", "--reason", "manual", "--confirm"])
    h.expect("disabled" in result.stdout.lower(), "disabled backup should say so")
    h.expect(not h.sys_dest.exists(), "disabled backup must not create a directory")
    h.expect(not h.sys_state.exists() or "pin" not in h.log_text(), "disabled backup must not pin")

    # Enable the category; enabling alone still does not create storage.
    config = h.run_json(["set-system-config", "--enabled", "on"])
    h.expect(config["enabled"] is True, "system config should be enabled")
    h.expect(not h.sys_dest.exists(), "enabling must not create the backup directory")
    # Confirmation is required.
    h.run(["system-backup", "--reason", "manual"], expect=1)
    h.expect(not h.sys_dest.exists(), "unconfirmed backup must not create storage")

    # Successful backup: pin the deployment and write a validated manifest.
    h.run(["system-backup", "--reason", "manual", "--confirm"])
    backup_dirs = sorted(p for p in h.sys_dest.iterdir() if p.is_dir())
    h.expect(len(backup_dirs) == 1, f"expected one backup dir, got {backup_dirs}")
    manifest = load_manifest(backup_dirs[0])
    h.expect(manifest["category"] == "system-image", "manifest should be a system image")
    h.expect(manifest["checksum"] == a, "manifest should record the image checksum")
    h.expect(manifest["version"] == "Raptor 1", "manifest should record the version")
    h.expect(manifest["created_at"].endswith("Z"), "manifest should record a UTC date")
    h.expect("admin pin 0" in h.log_text(), "backup should pin the deployment with ostree")
    h.expect(
        stat.S_IMODE(backup_dirs[0].stat().st_mode) & 0o005 == 0o005,
        "system backup dir must be readable by the desktop user",
    )
    h.expect(
        stat.S_IMODE((backup_dirs[0] / "manifest.json").stat().st_mode) & 0o004 == 0o004,
        "system manifest must be readable by the desktop user",
    )
    status = h.run_json(["status"])
    h.expect(len(status["system"]["backups"]) == 1, "status should report the valid backup")
    h.expect(status["system"]["backups"][0]["active"] is True, "active image flagged")
    h.expect(status["system"]["bytes"] > 0, "manifest storage should be counted")
    h.expect(status["system"]["pinned_count"] == 1, "pinned image count should be reported")
    state = h.run_json(["path-state"])
    h.expect(state["system_destination_exists"] is True, "destination should now exist")
    h.expect(state["system_manifest_count"] == 1, "path-state should count the manifest")
    # Duplicate backup does not create another copy.
    result = h.run(["system-backup", "--reason", "manual", "--confirm"])
    h.expect("already backed up" in result.stdout.lower(), "duplicate should be reported")
    h.expect(len([p for p in h.sys_dest.iterdir() if p.is_dir()]) == 1, "no duplicate backup")
    # Active backup cannot be deleted or switched to.
    h.run(["system-delete", "--id", a, "--confirm"], expect=1)
    h.run(["system-switch", "--id", a, "--confirm"], expect=1)

    # Simulate an update staging B; back it up and check duplicate avoidance.
    h.write_state(
        [
            make_deployment(b, "Raptor 2", "2026-12-10T10:00:00Z", booted=True),
            make_deployment(a, "Raptor 1", "2026-12-01T10:00:00Z", pinned=True),
        ]
    )
    h.clear_log()
    h.run(["system-backup", "--reason", "update", "--confirm"])
    h.expect("admin pin 0" in h.log_text(), "new booted deployment should be pinned by index")
    set_created(h.sys_dest / f"image-{a[:16]}", "2026-01-01T00:00:00Z")
    set_created(h.sys_dest / f"image-{b[:16]}", "2026-01-02T00:00:00Z")
    status = h.run_json(["status"])
    h.expect(len(status["system"]["backups"]) == 2, "two valid image backups expected")
    active = next(item for item in status["system"]["backups"] if item["active"])
    h.expect(active["checksum"] == b, "B should be the active image")

    # A metadata-only / incomplete directory is not a backup.
    partial = h.sys_dest / ".partial-image-interrupted"
    partial.mkdir()
    (partial / "manifest.json").write_text('{"status": "incomplete"}', encoding="utf-8")
    incomplete = h.sys_dest / "image-incomplete"
    incomplete.mkdir()
    incomplete_manifest = {
        "format": 1,
        "category": "system-image",
        "status": "incomplete",
        "id": c,
        "checksum": c,
        "osname": "bazzite",
        "version": "Partial",
        "created_at": "2026-12-11T00:00:00Z",
    }
    body = json.dumps(incomplete_manifest, sort_keys=True, separators=(",", ":"))
    incomplete_manifest["integrity"] = hashlib.sha256(body.encode()).hexdigest()
    (incomplete / "manifest.json").write_text(json.dumps(incomplete_manifest), encoding="utf-8")
    status = h.run_json(["status"])
    h.expect(len(status["system"]["backups"]) == 2, "partial/incomplete dirs must not be valid")
    h.expect(
        any(item["name"] == "image-incomplete" for item in status["system"]["invalid"]),
        "incomplete backup should be listed invalid",
    )
    shutil.rmtree(partial)
    shutil.rmtree(incomplete)
    # Empty existing directory: directory presence is true, but no switch target.
    h.run(["set-system-config", "--destination", str(h.temp / "empty-system-dir")])
    (h.temp / "empty-system-dir").mkdir()
    state = h.run_json(["path-state"])
    h.expect(state["system_destination_exists"] is True, "empty dir still exists")
    h.expect(state["system_manifest_count"] == 0, "empty dir has no manifests")
    status = h.run_json(["status"])
    h.expect(status["system"]["destination_exists"] is True, "status shows existing empty dir")
    h.expect(status["system"]["backups"] == [], "empty dir must have no valid switching targets")
    h.run(["system-switch", "--id", a, "--confirm"], expect=1)
    h.run(["set-system-config", "--destination", str(h.sys_dest)])

    # Low disk space refuses a new image backup before pinning or writing.
    h.run(["set-system-config", "--retention", "2"])
    h.write_state(
        [
            make_deployment(c, "Raptor 3", "2026-12-20T10:00:00Z", booted=True),
            make_deployment(a, "Raptor 1", "2026-12-01T10:00:00Z", pinned=True),
            make_deployment(b, "Raptor 2", "2026-12-10T10:00:00Z", pinned=True),
        ]
    )
    h.clear_log()
    result = h.run(
        ["system-backup", "--reason", "manual", "--confirm"],
        extra_env={"RAPTOR_BACKUP_MIN_FREE_BYTES": "999999999999999"},
        expect=1,
    )
    h.expect("not enough free space" in result.stderr.lower(), "low space error expected")
    h.expect(not (h.sys_dest / f"image-{c[:16]}").exists(), "low-space backup left a record")
    h.expect("admin pin" not in h.log_text(), "low-space attempt must not pin anything")
    h.expect(not any(p.name.startswith(".partial-") for p in h.sys_dest.iterdir()), "no staging")

    # A configured custom destination that disappears must not be recreated on
    # the parent filesystem (for example under an unmounted external drive path).
    missing_mount = h.temp / "custom-system-mount"
    custom_sys = missing_mount / "Raptor-Backups" / "system-images"
    missing_mount.mkdir(parents=True)
    h.run(["set-system-config", "--destination", str(custom_sys)])
    shutil.rmtree(missing_mount)
    h.clear_log()
    result = h.run(["system-backup", "--reason", "manual", "--confirm"], expect=1)
    h.expect("unavailable" in result.stderr.lower(), "missing system destination must be reported")
    h.expect(not missing_mount.exists(), "missing system destination must not be recreated")
    h.expect("admin pin" not in h.log_text(), "missing destination must not pin anything")
    h.expect(not (h.sys_dest / f"image-{c[:16]}").exists(), "missing dest left a system record")
    h.run(["set-system-config", "--destination", str(h.sys_dest)])

    # Normal backup of C triggers retention 2: A is removed, B and C remain.
    h.clear_log()
    h.run(["system-backup", "--reason", "manual", "--confirm"])
    remaining = sorted(p.name for p in h.sys_dest.iterdir() if p.is_dir())
    h.expect(
        remaining == sorted([f"image-{b[:16]}", f"image-{c[:16]}"]),
        f"retention should keep the active image and the newest recovery image: {remaining}",
    )
    h.expect("--unpin" in h.log_text(), "retention should unpin the removed deployment")
    status = h.run_json(["status"])
    h.expect(len(status["system"]["backups"]) == 2, "retention kept two valid backups")
    h.expect(
        not any(item["checksum"] == a for item in status["system"]["backups"]),
        "oldest backup A should be gone",
    )
    # Active backup is protected from manual delete.
    h.run(["system-delete", "--id", c, "--confirm"], expect=1)
    # The only recovery backup requires a second explicit confirmation.
    result = h.run(["system-delete", "--id", b, "--confirm"], expect=1)
    h.expect("only recovery" in result.stderr.lower(), "last-recovery protection expected")
    h.run(["system-delete", "--id", b, "--confirm", "--force-last-recovery"])
    h.expect(not (h.sys_dest / f"image-{b[:16]}").exists(), "forced deletion should remove B")
    status = h.run_json(["status"])
    h.expect(len(status["system"]["backups"]) == 1, "only active C should remain")
    h.expect("--unpin" in h.log_text(), "manual deletion should unpin the deployment")

    # Corrupt and incompatible backups cannot be switched to.
    corrupt_dir = h.sys_dest / "image-corrupt"
    shutil.copytree(h.sys_dest / f"image-{c[:16]}", corrupt_dir)
    bad_manifest = load_manifest(corrupt_dir)
    bad_manifest["integrity"] = "0" * 64
    (corrupt_dir / "manifest.json").write_text(json.dumps(bad_manifest), encoding="utf-8")
    incompatible_dir = h.sys_dest / "image-incompatible"
    shutil.copytree(h.sys_dest / f"image-{c[:16]}", incompatible_dir)
    incompatible = load_manifest(incompatible_dir)
    incompatible["osname"] = "some-other-os"
    incompatible["integrity"] = None
    incompatible.pop("integrity")
    body = json.dumps(incompatible, sort_keys=True, separators=(",", ":"))
    incompatible["integrity"] = hashlib.sha256(body.encode()).hexdigest()
    (incompatible_dir / "manifest.json").write_text(json.dumps(incompatible), encoding="utf-8")
    missing_dir = h.sys_dest / "image-missing"
    shutil.copytree(h.sys_dest / f"image-{c[:16]}", missing_dir)
    missing = load_manifest(missing_dir)
    missing["checksum"] = d
    missing["id"] = d
    missing.pop("integrity")
    body = json.dumps(missing, sort_keys=True, separators=(",", ":"))
    missing["integrity"] = hashlib.sha256(body.encode()).hexdigest()
    (missing_dir / "manifest.json").write_text(json.dumps(missing), encoding="utf-8")
    status = h.run_json(["status"])
    invalid_reasons = {item["name"]: item["reason"] for item in status["system"]["invalid"]}
    h.expect("image-corrupt" in invalid_reasons, "corrupt manifest should be invalid")
    h.expect("image-incompatible" in invalid_reasons, "other OS should be incompatible")
    h.expect("image-missing" in invalid_reasons, "missing deployment should be invalid")
    h.run(["system-switch", "--id", c, "--confirm"], expect=1)  # active
    h.run(["system-switch", "--id", "image-corrupt", "--confirm"], expect=1)
    h.run(["system-switch", "--id", b, "--confirm"], expect=1)  # deleted backup
    h.expect(
        not any(p.name.startswith("image-") and p.name not in (
            f"image-{c[:16]}", "image-corrupt", "image-incompatible", "image-missing"
        ) for p in h.sys_dest.iterdir()),
        "invalid backups must not be copied",
    )
    for bad in (corrupt_dir, incompatible_dir, missing_dir, incomplete):
        if bad.exists():
            shutil.rmtree(bad)

    # Switch and delete/backup tests with a clean C + D pair.
    h.run(["set-system-config", "--retention", "0"])
    h.write_state(
        [
            make_deployment(d, "Raptor 4", "2026-12-22T10:00:00Z", booted=True),
            make_deployment(c, "Raptor 3", "2026-12-20T10:00:00Z", pinned=True),
        ]
    )
    h.run(["system-backup", "--reason", "manual", "--confirm"])
    h.expect((h.sys_dest / f"image-{d[:16]}").is_dir(), "D backup should exist")
    # Deploy failure must leave the active deployment untouched.
    h.write_state(
        [
            make_deployment(d, "Raptor 4", "2026-12-22T10:00:00Z", booted=True),
            make_deployment(c, "Raptor 3", "2026-12-20T10:00:00Z", pinned=True),
        ]
    )
    h.clear_log()
    result = h.run(
        ["system-switch", "--id", c, "--confirm"],
        extra_env={"FAKE_DEPLOY_FAIL": "1"},
        expect=1,
    )
    h.expect("failed" in result.stderr.lower(), "deploy failure should be reported")
    h.expect(h.state()[0]["booted"] is True, "failed deploy must keep active D booted")
    h.expect(not any(item.get("staged") for item in h.state()), "no staged deployment on failure")
    # A no-op deploy that exits 0 must not be reported as a successful switch,
    # even though the pinned target already exists in the deployment list.
    h.clear_log()
    result = h.run(
        ["system-switch", "--id", c, "--confirm"],
        extra_env={"FAKE_DEPLOY_NOOP": "1"},
        expect=1,
    )
    h.expect("did not stage" in result.stderr.lower(), "no-op deploy must fail validation")
    h.expect(h.state()[0]["booted"] is True, "no-op deploy must keep active D booted")
    h.expect(not any(item.get("staged") for item in h.state()), "no-op deploy staged nothing")
    # Successful switch stages the target checksum through rpm-ostree deploy.
    h.clear_log()
    result = h.run(["system-switch", "--id", c, "--confirm"])
    h.expect("deploy " + c in h.log_text(), "switch must call rpm-ostree deploy with checksum")
    h.expect("switch staged" in result.stdout.lower(), "switch should explain the reboot stage")
    state = h.state()
    h.expect(state[0]["booted"] is False and state[0]["staged"] is True, "C should be staged")
    h.expect(state[0]["checksum"] == c, "the staged deployment should be C")
    h.expect(
        any(item["booted"] and item["checksum"] == d for item in state),
        "the active image must stay D until reboot",
    )
    status = h.run_json(["status"])
    h.expect(status["system"]["active_checksum"] == d, "status active checksum remains D")
    h.run(["system-delete", "--id", c, "--confirm", "--force-last-recovery"])
    # Missing destination directory is reported and cannot be switched to.
    shutil.rmtree(h.sys_dest)
    state = h.run_json(["path-state"])
    h.expect(state["system_destination_exists"] is False, "removed dir should be absent")
    h.expect(state["system_manifest_count"] == 0, "removed dir has no manifests")
    status = h.run_json(["status"])
    h.expect(status["system"]["destination_exists"] is False, "status sees missing directory")
    h.expect(status["system"]["backups"] == [], "removed directory has no valid backups")
    h.run(["system-switch", "--id", c, "--confirm"], expect=1)


def make_steam(h):
    def write_manifest(path, appid, name, install_dir):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(
            '"AppState"\n{\n'
            f'  "appid" "{appid}"\n'
            f'  "name" "{name}"\n'
            f'  "installdir" "{install_dir}"\n'
            "}\n",
            encoding="utf-8",
        )

    root_apps = h.steam_root / "steamapps"
    lib2_apps = h.library_two / "steamapps"
    root_apps.mkdir(parents=True, exist_ok=True)
    (h.steam_root / "config").mkdir(parents=True, exist_ok=True)
    (h.steam_root / "config" / "libraryfolders.vdf").write_text(
        '"libraryfolders"\n{\n'
        '  "0"\n  {\n'
        f'    "path" "{h.steam_root}"\n'
        "  }\n"
        '  "1"\n  {\n'
        f'    "path" "{h.library_two}"\n'
        "  }\n"
        "}\n",
        encoding="utf-8",
    )
    write_manifest(root_apps / "appmanifest_730.acf", "730", "Counter-Strike 2", "Counter-Strike 2")
    cs_dir = root_apps / "common" / "Counter-Strike 2"
    (cs_dir / "bin").mkdir(parents=True, exist_ok=True)
    (cs_dir / "bin" / "game.bin").write_bytes(b"cs-original-data-" * 400)
    (cs_dir / "config.txt").write_text("cs config v1\n", encoding="utf-8")
    write_manifest(lib2_apps / "appmanifest_440.acf", "440", "Team Fortress 2", "Team Fortress 2")
    tf_dir = lib2_apps / "common" / "Team Fortress 2"
    (tf_dir / "tf").mkdir(parents=True, exist_ok=True)
    (tf_dir / "tf" / "tf2.bin").write_bytes(b"tf2-original-data-" * 300)
    (tf_dir / "readme.txt").write_text("tf2 readme\n", encoding="utf-8")
    # Metadata-only manifest without game data must not be offered as a game.
    write_manifest(lib2_apps / "appmanifest_999.acf", "999", "Metadata Only", "Missing Game")
    # Saves, configuration, and caches that must be excluded.
    remote = h.steam_root / "userdata" / "12345" / "730" / "remote"
    remote.mkdir(parents=True, exist_ok=True)
    (remote / "savegame.sav").write_bytes(b"save-v1-" * 200)
    (h.steam_root / "userdata" / "12345" / "config").mkdir(parents=True, exist_ok=True)
    (h.steam_root / "userdata" / "12345" / "config" / "localconfig.vdf").write_text(
        '"UserLocalConfigStore" { "friends" "1" }\n', encoding="utf-8"
    )
    (h.steam_root / "config" / "config.vdf").write_text(
        '"InstallConfigStore" { "Software" "1" }\n', encoding="utf-8"
    )
    tf_remote = h.steam_root / "userdata" / "12345" / "440" / "remote"
    tf_remote.mkdir(parents=True, exist_ok=True)
    (tf_remote / "tf2.cfg").write_text("tf2 cfg v1\n", encoding="utf-8")
    cache_dir = h.steam_root / "config" / "htmlcache"
    cache_dir.mkdir(parents=True, exist_ok=True)
    (cache_dir / "cache.tmp").write_bytes(b"cache-data-" * 100)
    screenshot = h.steam_root / "userdata" / "12345" / "760" / "remote"
    screenshot.mkdir(parents=True, exist_ok=True)
    (screenshot / "screenshot.jpg").write_bytes(b"jpg-data-" * 100)
    return cs_dir, tf_dir


def test_steam(h, cs_dir, tf_dir):
    print("PASS: Steam backups")
    h.run(["steam-backup-games", "--appids", "730", "--confirm"], expect=1)
    h.expect(not (h.user_root / "steam-games").exists(), "disabled Steam must create no folder")
    scan = h.run_json(["steam-scan"])
    h.expect(scan["steam_found"] is True, "Steam root should be detected")
    h.expect(len(scan["libraries"]) == 2, f"two libraries expected, got {scan['libraries']}")
    game_ids = sorted(game["appid"] for game in scan["games"])
    h.expect(game_ids == ["440", "730"], f"installed games should be 440 and 730: {game_ids}")
    h.expect(
        all(game["appid"] != "999" for game in scan["games"]),
        "metadata-only game manifest must not be listed as an installed game",
    )
    h.expect(scan["saves"]["available"] is True, "saves should be detected")
    h.expect(scan["saves"]["file_count"] >= 4, "saves/config files should be detected")
    h.expect(scan["enabled"] is False and scan["saves_enabled"] is False, "Steam flags off")
    h.expect(scan["free_bytes"] > 0, "game destination free space should be reported")
    h.expect(scan["saves_free_bytes"] > 0, "saves destination free space should be reported")

    # Independent settings: Steam games only.
    h.write_settings(backup_steam_games_enabled=True)
    status = h.run_json(["status"])
    h.expect(status["steam_games"]["enabled"] is True, "Steam games should be on")
    h.expect(status["steam_config"]["enabled"] is False, "Steam saves should stay off")
    h.expect(status["apps"]["enabled"] is False, "apps should stay off")
    h.expect(not (h.user_root / "steam-games").exists(), "enabling alone creates no folder")
    h.run(["steam-backup-saves", "--confirm"], expect=1)
    h.expect(not (h.user_root / "steam-config").exists(), "disabled saves creates no folder")
    # Back up one individual game.
    h.run(["steam-backup-games", "--appids", "730", "--confirm"])
    backups_dir = h.user_root / "steam-games"
    h.expect((backups_dir / "game-730" / "data" / "bin" / "game.bin").is_file(), "730 data")
    manifest = load_manifest(backups_dir / "game-730")
    h.expect(manifest["category"] == "steam-game", "game manifest category")
    h.expect(manifest["appid"] == "730", "game manifest appid")
    h.expect(manifest["file_count"] == 2, "730 should have two files")
    h.expect(
        (backups_dir / "game-730" / "data" / "bin" / "game.bin").read_bytes()
        == (cs_dir / "bin" / "game.bin").read_bytes(),
        "backed up game bytes should match the source",
    )
    status = h.run_json(["status"])
    h.expect(
        [item["id"] for item in status["steam_games"]["backups"]] == ["game-730"],
        "status lists game-730",
    )
    h.expect(not status["steam_games"]["invalid"], "no invalid game backups")
    h.expect(status["steam_config"]["backups"] == [], "no saves backup yet")
    # Metadata-only game cannot be backed up even if selected explicitly.
    h.run(["steam-backup-games", "--appids", "999", "--confirm"], expect=1)
    # Complete selection across both libraries.
    h.run(["steam-backup-games", "--appids", "730,440", "--confirm"])
    h.expect((backups_dir / "game-440").is_dir(), "second-library game 440 backed up")
    h.expect((backups_dir / "game-730").is_dir(), "730 re-backed up")
    status = h.run_json(["status"])
    h.expect(len(status["steam_games"]["backups"]) == 2, "both games reported")
    h.expect(
        {item["id"] for item in status["steam_games"]["backups"]} == {"game-730", "game-440"},
        "backup ids should be game-730 and game-440",
    )
    h.expect(status["steam_games"]["bytes"] > 0, "game usage should be reported")
    h.expect(not (h.user_root / "steam-config").exists(), "game backups must not create saves dir")

    # Insufficient storage leaves existing backups unchanged and leaves no partials.
    tf_backup_before = {
        path.relative_to(backups_dir / "game-440"): path.read_bytes()
        for path in (backups_dir / "game-440").rglob("*")
        if path.is_file()
    }
    (tf_dir / "readme.txt").write_text("tf2 changed\n", encoding="utf-8")
    result = h.run(
        ["steam-backup-games", "--appids", "440", "--confirm"],
        extra_env={"RAPTOR_BACKUP_MIN_FREE_BYTES": "999999999999999"},
        expect=1,
    )
    h.expect("not enough free space" in result.stderr.lower(), "Steam low-space error")
    tf_backup_after = {
        path.relative_to(backups_dir / "game-440"): path.read_bytes()
        for path in (backups_dir / "game-440").rglob("*")
        if path.is_file()
    }
    h.expect(tf_backup_before == tf_backup_after, "low-space backup must not alter old backup")
    h.expect(not any(p.name.startswith(".partial-") for p in backups_dir.iterdir()), "no partials")

    # Restoration: conflicts with newer data require overwrite confirmation.
    newer_bytes = b"newer-local-install-" * 50
    cs_file = cs_dir / "bin" / "game.bin"
    cs_file.write_bytes(newer_bytes)
    future = time.time_ns() + 60_000_000_000
    os.utime(cs_file, ns=(future, future))
    dry = h.run_json(["steam-restore-game", "--id", "game-730", "--dry-run"])
    h.expect(dry["exists"] is True, "game restore target should exist")
    h.expect(dry["needs_overwrite"] is True, "existing game should need overwrite")
    h.expect(dry["newer_count"] >= 1, "newer local game file should be reported")
    result = h.run(["steam-restore-game", "--id", "game-730", "--confirm"], expect=1)
    h.expect("already exists" in result.stderr.lower(), "restore without overwrite must refuse")
    h.expect(cs_file.read_bytes() == newer_bytes, "refused restore must not overwrite newer data")
    h.run(["steam-restore-game", "--id", "game-730", "--overwrite", "--confirm"])
    h.expect(
        cs_file.read_bytes() == (backups_dir / "game-730" / "data" / "bin" / "game.bin").read_bytes(),
        "confirmed restore should restore original game data",
    )
    h.expect("tf2-original-data" in (tf_dir / "tf" / "tf2.bin").read_text(encoding="utf-8", errors="ignore") or
             (tf_dir / "tf" / "tf2.bin").read_bytes().startswith(b"tf2-original-data-"),
             "restoring 730 must not modify game 440")
    # Missing game is recreated from the backup.
    shutil.rmtree(cs_dir)
    dry = h.run_json(["steam-restore-game", "--id", "game-730", "--dry-run"])
    h.expect(dry["exists"] is False, "missing game should report no existing target")
    h.expect(dry["needs_overwrite"] is False, "missing game needs no overwrite")
    h.run(["steam-restore-game", "--id", "game-730", "--confirm"])
    h.expect((cs_dir / "bin" / "game.bin").is_file(), "restore should recreate missing game")
    h.expect((cs_dir / "config.txt").is_file(), "restore should recreate all game files")
    h.expect(
        (cs_dir / "bin" / "game.bin").read_bytes()
        == (backups_dir / "game-730" / "data" / "bin" / "game.bin").read_bytes(),
        "recreated game content should match the backup",
    )
    # A missing game from a secondary library is restored to that library,
    # using its remaining Steam manifest, not to the first library.
    shutil.rmtree(tf_dir)
    dry = h.run_json(["steam-restore-game", "--id", "game-440", "--dry-run"])
    expected_tf_dir = h.library_two / "steamapps" / "common" / "Team Fortress 2"
    h.expect(Path(dry["target"]) == expected_tf_dir,
             "missing second-library game should restore to its own library")
    h.expect(dry["exists"] is False, "missing second-library game has no target folder")
    h.run(["steam-restore-game", "--id", "game-440", "--confirm"])
    h.expect((expected_tf_dir / "tf" / "tf2.bin").is_file(),
             "second-library game should be recreated in its own library")
    h.expect((expected_tf_dir / "readme.txt").is_file(),
             "second-library game should restore all files")
    h.expect(not (h.steam_root / "steamapps" / "common" / "Team Fortress 2").exists(),
             "restore must not create the game in the first library")
    # Backup validation: identical-size corruption is caught before restore.
    (backups_dir / "game-730" / "data" / "bin" / "game.bin").write_bytes(b"X" * len(
        (backups_dir / "game-730" / "data" / "bin" / "game.bin").read_bytes()
    ))
    result = h.run(["steam-restore-game", "--id", "game-730", "--dry-run"], expect=1)
    h.expect("integrity" in result.stderr.lower(), "bit corruption should fail integrity check")
    # Restore the valid backup for 730 so later tests still have valid data.
    (backups_dir / "game-730" / "data" / "bin" / "game.bin").write_bytes(
        (cs_dir / "bin" / "game.bin").read_bytes()
    )

    # Interrupted backup: start a many-file game, send SIGTERM, check cleanup.
    lib2_apps = h.library_two / "steamapps"
    manifest_620 = lib2_apps / "appmanifest_620.acf"
    manifest_620.write_text(
        '"AppState"\n{\n  "appid" "620"\n  "name" "Portal 2"\n  "installdir" "Portal 2"\n}\n',
        encoding="utf-8",
    )
    portal_dir = lib2_apps / "common" / "Portal 2"
    portal_dir.mkdir(parents=True, exist_ok=True)
    for index in range(3000):
        (portal_dir / f"file-{index:04d}.dat").write_text(str(index), encoding="utf-8")
    proc = subprocess.Popen(
        [str(HELPER), "steam-backup-games", "--appids", "620", "--confirm"],
        env=h.env(),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
    )
    saw_copy_progress = False
    deadline = time.time() + 30
    assert proc.stdout is not None
    while time.time() < deadline:
        line = proc.stdout.readline()
        if not line:
            break
        if "copied 3/" in line:
            saw_copy_progress = True
            proc.send_signal(signal.SIGTERM)
            break
    if not saw_copy_progress:
        proc.kill()
    _, stderr = proc.communicate(timeout=30)
    h.expect(saw_copy_progress, "cancellation test should reach copy progress")
    h.expect(proc.returncode == 130, f"cancelled backup should exit 130, got {proc.returncode}")
    h.expect("cancelled" in stderr.lower(), "cancellation message expected")
    h.expect(not (backups_dir / "game-620").exists(), "cancelled game must not be published")
    h.expect(not any(p.name.startswith(".partial-") for p in backups_dir.iterdir()), "no partials")
    status = h.run_json(["status"])
    h.expect(len(status["steam_games"]["backups"]) == 2, "existing backups survive cancellation")

    # Saves and configuration are a separate category.
    h.write_settings(backup_steam_games_enabled=False, backup_steam_config_enabled=True)
    h.run(["steam-backup-games", "--appids", "730", "--confirm"], expect=1)
    status = h.run_json(["status"])
    h.expect(status["steam_games"]["enabled"] is False, "games disabled")
    h.expect(status["steam_config"]["enabled"] is True, "saves enabled")
    h.expect(len(status["steam_games"]["backups"]) == 2, "disabled category keeps old backups")
    h.run(["steam-backup-saves", "--confirm"])
    saves_dir = h.user_root / "steam-config" / "saves-config"
    saves_manifest = load_manifest(saves_dir)
    saved_paths = {item["path"] for item in saves_manifest["files"]}
    h.expect("userdata/12345/730/remote/savegame.sav" in saved_paths, "save file backed up")
    h.expect("userdata/12345/440/remote/tf2.cfg" in saved_paths, "second app save backed up")
    h.expect("userdata/12345/config/localconfig.vdf" in saved_paths, "localconfig backed up")
    h.expect("config/config.vdf" in saved_paths, "Steam config backed up")
    h.expect(
        not any("htmlcache" in path for path in saved_paths),
        "Steam cache must not be backed up",
    )
    h.expect(
        not any("/760/" in path or path.startswith("userdata/12345/760") for path in saved_paths),
        "Steam screenshots app id 760 must not be backed up",
    )
    h.expect(
        not (saves_dir / "data" / "config" / "htmlcache").exists(),
        "cache folder must not exist in saves backup data",
    )
    status = h.run_json(["status"])
    h.expect(
        [item["id"] for item in status["steam_config"]["backups"]] == ["saves-config"],
        "status lists saves backup",
    )
    h.expect(status["steam_config"]["enabled"] is True, "status saves flag true")
    h.expect(status["steam_games"]["enabled"] is False, "status games flag false")
    # Restore saves without overwriting newer data until confirmed.
    save_path = h.steam_root / "userdata" / "12345" / "730" / "remote" / "savegame.sav"
    save_path.write_bytes(b"newer-save-data")
    os.utime(save_path, ns=(future, future))
    dry = h.run_json(["steam-restore-saves", "--dry-run"])
    h.expect(dry["needs_overwrite"] is True, "newer save should need overwrite")
    h.expect(dry["newer_count"] >= 1, "newer save should be reported")
    result = h.run(["steam-restore-saves", "--confirm"], expect=1)
    h.expect("confirm the overwrite" in result.stderr.lower() or "overwrite" in result.stderr.lower(),
             "restore must refuse overwriting newer data without overwrite flag")
    h.expect(save_path.read_bytes() == b"newer-save-data", "refused restore leaves newer save")
    h.run(["steam-restore-saves", "--overwrite", "--confirm"])
    expected_save = (saves_dir / "data" / "userdata" / "12345" / "730" / "remote" / "savegame.sav").read_bytes()
    h.expect(save_path.read_bytes() == expected_save, "confirmed restore resets save file")
    # Missing saves and config are recreated.
    (h.steam_root / "config" / "config.vdf").unlink()
    h.run(["steam-restore-saves", "--overwrite", "--confirm"])
    h.expect((h.steam_root / "config" / "config.vdf").is_file(), "deleted config restored")
    # Corrupt saves backup fails validation and is shown invalid.
    manifest = load_manifest(saves_dir)
    manifest["integrity"] = "f" * 64
    (saves_dir / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
    h.run(["steam-restore-saves", "--dry-run"], expect=1)
    status = h.run_json(["status"])
    h.expect(status["steam_config"]["backups"] == [], "tampered saves manifest must be invalid")
    h.expect(
        any(item["name"] == "saves-config" for item in status["steam_config"]["invalid"]),
        "tampered saves backup should be listed invalid",
    )
    # Restore a valid saves manifest by re-running backup for cleanup tests.
    (saves_dir / "manifest.json").write_text(json.dumps(saves_manifest), encoding="utf-8")
    # Delete backups requires confirmation.
    h.run(["steam-delete", "--id", "game-440"], expect=1)
    h.expect((backups_dir / "game-440").exists(), "unconfirmed delete must keep backup")
    h.run(["steam-delete", "--id", "game-440", "--confirm"])
    h.expect(not (backups_dir / "game-440").exists(), "confirmed delete removes game backup")
    h.expect((backups_dir / "game-730").exists(), "selective delete leaves other game backup")
    h.run(["steam-delete", "--id", "saves-config", "--confirm"])
    h.expect(not (h.user_root / "steam-config" / "saves-config").exists(), "saves backup deleted")
    # Removing a backup destination is handled without deleting other data.
    shutil.rmtree(h.user_root / "steam-games")
    status = h.run_json(["status"])
    h.expect(status["steam_games"]["destination_exists"] is False, "missing game dest reported")
    h.expect(status["steam_games"]["backups"] == [], "missing dest has no backups")
    h.expect(status["steam_games"]["bytes"] == 0, "missing dest reports zero usage")


def test_apps(h):
    print("PASS: application backups")
    system_config = h.sys_root / "backup-config.json"
    if system_config.exists():
        system_config.unlink()
    config = h.home / ".config"
    config.mkdir(parents=True, exist_ok=True)
    cortex = config / "raptor-cortex-settings.json"
    cortex.write_text('{"theme": "dark"}\n', encoding="utf-8")
    mode = config / "raptor-cortex-mode"
    mode.write_text("balanced\n", encoding="utf-8")
    tasks = config / "raptor-tasks.json"
    tasks.write_text('{"tasks": []}\n', encoding="utf-8")
    music_dir = h.home / ".local" / "share" / "raptor-music"
    music_dir.mkdir(parents=True, exist_ok=True)
    (music_dir / "catalog.db").write_bytes(b"music-db-" * 300)
    (music_dir / "playlists.json").write_text('["favorites"]\n', encoding="utf-8")
    firefox = h.home / ".mozilla" / "firefox" / "profile.default"
    firefox.mkdir(parents=True, exist_ok=True)
    (firefox / "bookmarks.sqlite").write_bytes(b"bookmarks-" * 100)
    (firefox / "cache2").mkdir()
    (firefox / "cache2" / "cachefile").write_bytes(b"cache-" * 500)
    chromium = config / "chromium" / "Default"
    chromium.mkdir(parents=True, exist_ok=True)
    (chromium / "Bookmarks").write_text('{"roots": {}}\n', encoding="utf-8")
    (chromium / "Cache").mkdir()
    (chromium / "Cache" / "entry.bin").write_bytes(b"browser-cache-" * 500)

    h.write_settings()
    h.run(["apps-backup", "--app-ids", "raptor-cortex", "--confirm"], expect=1)
    h.expect(not (h.user_root / "apps").exists(), "disabled apps create no folder")
    scan = h.run_json(["apps-scan"])
    h.expect(scan["enabled"] is False, "apps must be disabled by default")
    by_id = {item["id"]: item for item in scan["apps"]}
    h.expect(by_id["raptor-cortex"]["exists"] is True, "cortex data detected")
    h.expect(by_id["raptor-cortex"]["file_count"] == 2, "cortex has two files")
    h.expect(by_id["firefox"]["exists"] is True, "Firefox profile detected")
    h.expect(by_id["firefox"]["file_count"] == 1, "Firefox cache must be excluded")
    h.expect(by_id["raptor-tasks"]["file_count"] == 1, "tasks data detected")
    h.expect(by_id["raptor-cortex"]["paths"][0] == ".config/raptor-cortex-settings.json",
             "rule paths should be application-specific")

    h.write_settings(backup_apps_enabled=True)
    status = h.run_json(["status"])
    h.expect(status["apps"]["enabled"] is True, "apps enabled")
    h.expect(status["steam_games"]["enabled"] is False, "games remain off")
    h.expect(status["system"]["enabled"] is False, "system remains off (fresh settings)")
    h.expect(not (h.user_root / "apps").exists(), "enabling apps creates no folder")
    h.run(["apps-backup", "--app-ids", "raptor-cortex,raptor-tasks", "--confirm"])
    apps_dir = h.user_root / "apps"
    h.expect((apps_dir / "app-raptor-cortex" / "manifest.json").is_file(), "cortex backup saved")
    h.expect((apps_dir / "app-raptor-tasks" / "manifest.json").is_file(), "tasks backup saved")
    manifest = load_manifest(apps_dir / "app-raptor-cortex")
    h.expect(
        {item["path"] for item in manifest["files"]}
        == {".config/raptor-cortex-settings.json", ".config/raptor-cortex-mode"},
        "cortex backup should include only its app-specific files",
    )
    h.expect(
        (apps_dir / "app-raptor-cortex" / "data" / ".config" / "raptor-cortex-settings.json").is_file(),
        "app backup data should be stored",
    )
    # Firefox backup excludes regenerable caches.
    h.run(["apps-backup", "--app-ids", "firefox", "--confirm"])
    firefox_manifest = load_manifest(apps_dir / "app-firefox")
    firefox_paths = {item["path"] for item in firefox_manifest["files"]}
    h.expect(all("cache2" not in path for path in firefox_paths), "Firefox cache excluded")
    h.expect(
        not any("Cache" in path for path in firefox_paths),
        "browser caches must not be copied",
    )
    status = h.run_json(["status"])
    h.expect(len(status["apps"]["backups"]) == 3, "three app backups reported")
    h.expect(status["apps"]["bytes"] > 0, "app storage reported")

    # Restore selected app data; newer data needs confirmation.
    original_cortex = cortex.read_text(encoding="utf-8")
    newer_cortex = '{"theme": "light-newer"}\n'
    cortex.write_text(newer_cortex, encoding="utf-8")
    future = time.time_ns() + 60_000_000_000
    os.utime(cortex, ns=(future, future))
    tasks_before = tasks.read_text(encoding="utf-8")
    dry = h.run_json(["apps-restore", "--id", "app-raptor-cortex", "--dry-run"])
    h.expect(dry["newer_count"] >= 1, "newer app file should be reported")
    h.expect(dry["needs_overwrite"] is True, "app restore needs overwrite")
    h.run(["apps-restore", "--id", "app-raptor-cortex", "--confirm"], expect=1)
    h.expect(cortex.read_text(encoding="utf-8") == newer_cortex, "newer app data preserved")
    h.run(["apps-restore", "--id", "app-raptor-cortex", "--overwrite", "--confirm"])
    h.expect(cortex.read_text(encoding="utf-8") == original_cortex, "app data restored")
    h.expect(tasks.read_text(encoding="utf-8") == tasks_before, "unrelated app data untouched")
    # Missing application files are restored from the backup.
    cortex.unlink()
    mode.unlink()
    scan = h.run_json(["apps-scan"])
    by_id = {item["id"]: item for item in scan["apps"]}
    h.expect(by_id["raptor-cortex"]["exists"] is False, "missing app data detected")
    h.run(["apps-backup", "--app-ids", "raptor-cortex", "--confirm"], expect=1)
    h.run(["apps-restore", "--id", "app-raptor-cortex", "--overwrite", "--confirm"])
    h.expect(cortex.is_file() and mode.is_file(), "missing app data recreated from backup")
    # Low storage cancels safely and preserves the existing backup.
    wallpaper = config / "raptor-wallpaper.json"
    wallpaper.write_text('{"wallpaper": "blue"}\n', encoding="utf-8")
    result = h.run(
        ["apps-backup", "--app-ids", "raptor-wallpaper", "--confirm"],
        extra_env={"RAPTOR_BACKUP_MIN_FREE_BYTES": "999999999999999"},
        expect=1,
    )
    h.expect("not enough free space" in result.stderr.lower(), "app low-space error")
    h.expect(not (apps_dir / "app-raptor-wallpaper").exists(), "no app backup on low space")
    h.expect(not any(p.name.startswith(".partial-") for p in apps_dir.iterdir()), "no partials")
    # Custom destination is respected, validated, and tracked separately.
    custom_dest = h.temp / "custom-apps-backup"
    custom_dest.mkdir()
    h.write_settings(backup_apps_enabled=True, backup_apps_destination=str(custom_dest))
    h.run(["apps-backup", "--app-ids", "raptor-music", "--confirm"])
    h.expect((custom_dest / "app-raptor-music" / "manifest.json").is_file(), "custom dest used")
    status = h.run_json(["status"])
    h.expect(status["apps"]["destination"] == str(custom_dest), "status uses custom dest")
    h.expect([item["id"] for item in status["apps"]["backups"]] == ["app-raptor-music"],
             "custom dest backup listed")
    h.expect(status["apps"]["bytes"] > 0, "custom dest usage reported")
    h.run(["apps-delete", "--id", "app-raptor-music"], expect=1)
    h.run(["apps-delete", "--id", "app-raptor-music", "--confirm"])
    h.expect(not (custom_dest / "app-raptor-music").exists(), "app backup deleted")
    # Unavailable destination (a file instead of a directory) fails safely.
    bad_dest = h.temp / "not-a-directory"
    bad_dest.write_text("x", encoding="utf-8")
    h.write_settings(backup_apps_enabled=True, backup_apps_destination=str(bad_dest))
    result = h.run(["apps-backup", "--app-ids", "raptor-tasks", "--confirm"], expect=1)
    h.expect("not a directory" in result.stderr.lower() or "not usable" in result.stderr.lower(),
             "invalid destination should be reported")
    # A custom destination under a missing mount path is rejected, never recreated.
    missing_apps_mount = h.temp / "missing-apps-drive"
    missing_apps_dest = missing_apps_mount / "Raptor-Backups" / "apps"
    missing_apps_mount.mkdir()
    h.write_settings(backup_apps_enabled=True, backup_apps_destination=str(missing_apps_dest))
    shutil.rmtree(missing_apps_mount)
    result = h.run(["apps-backup", "--app-ids", "raptor-tasks", "--confirm"], expect=1)
    h.expect("unavailable" in result.stderr.lower() or "does not exist" in result.stderr.lower(),
             "missing custom destination should be reported")
    h.expect(not missing_apps_dest.exists() and not missing_apps_mount.exists(),
             "missing custom destination must not be recreated on the parent filesystem")
    # Disabling a category keeps its existing backups and stops new ones.
    h.write_settings(backup_apps_enabled=False, backup_apps_destination="")
    result = h.run(["apps-backup", "--app-ids", "raptor-tasks", "--confirm"], expect=1)
    h.expect("disabled" in result.stderr.lower(), "disabled app backup should refuse")
    status = h.run_json(["status"])
    h.expect(status["apps"]["enabled"] is False, "apps disabled in status")
    h.expect(len(status["apps"]["backups"]) == 3, "existing app backups remain after disabling")
    h.expect(status["apps"]["bytes"] > 0, "existing app backups still counted")
    total = (
        status["system"]["bytes"] + status["steam_games"]["bytes"]
        + status["steam_config"]["bytes"] + status["apps"]["bytes"]
    )
    h.expect(status["total_bytes"] == total, "combined total must equal category totals")


def test_user_settings_cli(h):
    print("PASS: user backup settings CLI")
    fresh = Harness()
    try:
        fresh.write_settings(show_whats_new_on_boot=False)
        loaded_default = fresh.run_json(["user-settings"])
        h.expect(
            loaded_default["show_whats_new_on_boot"] is False
            and loaded_default["backup_steam_games_enabled"] is False
            and loaded_default["backup_steam_config_enabled"] is False
            and loaded_default["backup_apps_enabled"] is False,
            "user-settings returns the Show on boot preference and default off switches",
        )
        status = fresh.run_json(["status"])
        h.expect(
            status["total_bytes_text"] == "0 B"
            and status["steam_games"]["bytes_text"] == "0 B",
            "status includes formatted sizes",
        )
        saved = fresh.run_json(["set-user-permission", "steam_games", "--enabled", "on"])
        h.expect(
            saved["backup_steam_games_enabled"] is True
            and saved["backup_steam_config_enabled"] is False
            and saved["backup_apps_enabled"] is False,
            "set-user-permission enables one switch",
        )
        raw = json.loads(fresh.settings_file.read_text(encoding="utf-8"))
        h.expect(
            raw["backup_steam_games_enabled"] is True
            and raw.get("show_whats_new_on_boot") is False,
            "permission update keeps other settings",
        )
        h.expect(
            stat.S_IMODE(fresh.settings_file.stat().st_mode) == 0o600,
            "user settings file stays private",
        )
        status = fresh.run_json(["status"])
        h.expect(
            status["steam_games"]["enabled"] is True and status["system"]["enabled"] is False,
            "status follows the user permission",
        )
        fresh.run_json(["set-user-permission", "steam_games", "--enabled", "false"])
        h.expect(
            fresh.run_json(["user-settings"])["backup_steam_games_enabled"] is False,
            "set-user-permission disables a switch",
        )
        fresh.run(["set-user-permission", "unknown", "--enabled", "on"], expect=2)
        fresh.run(["set-user-permission", "apps", "--enabled", "maybe"], expect=2)
        destination = fresh.temp / "custom-games"
        destination.mkdir()
        settings = fresh.run_json(["set-user-destination", "steam_games", str(destination)])
        h.expect(
            settings["backup_steam_games_destination"] == str(destination),
            "set-user-destination saves the path",
        )
        status = fresh.run_json(["status"])
        h.expect(
            status["steam_games"]["destination"] == str(destination),
            "status uses the saved destination",
        )
        fresh.run(["set-user-destination", "apps", "   "], expect=1)
        selections = {
            "backup_steam_selected_games": ["730", "440"],
            "backup_steam_selected_libraries": [str(destination)],
            "backup_apps_selected": ["raptor-music"],
        }
        updated = fresh.run_json(
            ["update-user-settings"], input_text=json.dumps(selections))
        h.expect(
            updated["backup_steam_selected_games"] == ["730", "440"]
            and updated["backup_steam_selected_libraries"] == [str(destination)]
            and updated["backup_apps_selected"] == ["raptor-music"]
            and updated["backup_steam_games_destination"] == str(destination)
            and updated["backup_steam_games_enabled"] is False,
            "update-user-settings merges selections and keeps other backup settings",
        )
        raw = json.loads(fresh.settings_file.read_text(encoding="utf-8"))
        h.expect(
            raw.get("show_whats_new_on_boot") is False,
            "selection update keeps unrelated settings",
        )
        loaded = fresh.run_json(["user-settings"])
        h.expect(
            loaded["backup_steam_selected_games"] == ["730", "440"]
            and loaded["backup_apps_selected"] == ["raptor-music"],
            "user-settings returns saved selections",
        )
        toggled = fresh.run_json(
            ["update-user-settings"],
            input_text=json.dumps({"show_whats_new_on_boot": True}),
        )
        h.expect(
            toggled["show_whats_new_on_boot"] is True
            and toggled["backup_steam_selected_games"] == ["730", "440"],
            "update-user-settings saves Show on boot without touching selections",
        )
        raw = json.loads(fresh.settings_file.read_text(encoding="utf-8"))
        h.expect(
            raw.get("show_whats_new_on_boot") is True,
            "Show on boot preference is stored in settings.json",
        )
        before = fresh.settings_file.read_text(encoding="utf-8")
        fresh.run(
            ["update-user-settings"],
            input_text=json.dumps({"backup_unknown": True}), expect=1)
        fresh.run(["update-user-settings"], input_text="not-json", expect=1)
        fresh.run(
            ["update-user-settings"],
            input_text=json.dumps({"backup_apps_enabled": "yes"}), expect=1)
        fresh.run(
            ["update-user-settings"],
            input_text=json.dumps({"backup_apps_selected": "raptor-music"}), expect=1)
        fresh.run(
            ["update-user-settings"],
            input_text=json.dumps({"show_whats_new_on_boot": "yes"}), expect=1)
        fresh.run(["update-user-settings"], input_text=json.dumps({}), expect=1)
        h.expect(
            fresh.settings_file.read_text(encoding="utf-8") == before,
            "invalid user settings updates do not change the file",
        )
        for _ in range(8):
            fresh.write_settings()
            results = run_parallel(fresh, [
                ["set-user-permission", "steam_games", "--enabled", "on"],
                ["set-user-permission", "steam_config", "--enabled", "on"],
            ])
            settings = fresh.run_json(["user-settings"])
            h.expect(
                all(result.returncode == 0 for result in results)
                and settings["backup_steam_games_enabled"] is True
                and settings["backup_steam_config_enabled"] is True,
                "concurrent user setting writes must not lose updates",
            )
        config_file = fresh.sys_root / "backup-config.json"
        for _ in range(8):
            fresh.run(["set-system-config", "--enabled", "off", "--retention", "3"])
            results = run_parallel(fresh, [
                ["set-system-config", "--enabled", "on"],
                ["set-system-config", "--retention", "7"],
            ])
            config = json.loads(config_file.read_text(encoding="utf-8"))
            h.expect(
                all(result.returncode == 0 for result in results)
                and config["enabled"] is True
                and config["retention"] == 7,
                "concurrent system config writes must not lose updates",
            )
    finally:
        fresh.cleanup()


def test_general_settings(h):
    print("PASS: general settings and storage totals")
    fresh = Harness()
    try:
        fresh.write_state([make_deployment("e" * 64, "Fresh 1", "2026-12-01T00:00:00Z", booted=True)])
        status = fresh.run_json(["status"])
        h.expect(status["system"]["enabled"] is False, "fresh system off")
        h.expect(status["steam_games"]["enabled"] is False, "fresh games off")
        h.expect(status["steam_config"]["enabled"] is False, "fresh saves off")
        h.expect(status["apps"]["enabled"] is False, "fresh apps off")
        h.expect(status["total_bytes"] == 0, "fresh total zero")
        fresh.write_settings(backup_steam_games_enabled=True)
        status = fresh.run_json(["status"])
        h.expect(
            (status["system"]["enabled"], status["steam_games"]["enabled"],
             status["steam_config"]["enabled"], status["apps"]["enabled"])
            == (False, True, False, False),
            "only Steam games enabled independently",
        )
        fresh.write_settings(
            backup_steam_games_enabled=True, backup_steam_config_enabled=True
        )
        status = fresh.run_json(["status"])
        h.expect(
            (status["system"]["enabled"], status["steam_games"]["enabled"],
             status["steam_config"]["enabled"], status["apps"]["enabled"])
            == (False, True, True, False),
            "Steam saves enabled independently",
        )
        fresh.write_settings(
            backup_steam_games_enabled=True,
            backup_steam_config_enabled=True,
            backup_apps_enabled=True,
        )
        status = fresh.run_json(["status"])
        h.expect(status["apps"]["enabled"] is True and status["system"]["enabled"] is False,
                 "apps enabled independently of system")
        fresh.run(["set-system-config", "--enabled", "on"])
        status = fresh.run_json(["status"])
        h.expect(
            (status["system"]["enabled"], status["steam_games"]["enabled"],
             status["steam_config"]["enabled"], status["apps"]["enabled"])
            == (True, True, True, True),
            "all categories enabled independently",
        )
        h.expect(not fresh.sys_dest.exists(), "enabling system still creates no storage")
        h.expect(not any(status[key]["destination_exists"]
                         for key in ("steam_games", "steam_config", "apps")),
                 "enabling user categories creates no storage")
        # Settings persist across separate helper processes.
        check = fresh.run_json(["status"])
        h.expect(check["system"]["enabled"] is True and check["apps"]["enabled"] is True,
                 "settings persist across process restarts")
        # Removing a user destination does not touch saved settings.
        fresh.write_settings(backup_steam_games_enabled=True, backup_apps_enabled=False)
        status = fresh.run_json(["status"])
        h.expect(status["steam_games"]["enabled"] is True, "persisted Steam setting")
        h.expect(status["apps"]["enabled"] is False, "persisted app setting")
    finally:
        fresh.cleanup()


def test_gui_contracts(h):
    print("PASS: Update Manager GUI contracts")
    install = (ROOT / "files" / "scripts" / "raptor-update" / "install.sh").read_text(encoding="utf-8")
    gui_start = install.index("cat << 'PYEOF' > /usr/bin/raptor-update\n") + len(
        "cat << 'PYEOF' > /usr/bin/raptor-update\n"
    )
    gui_end = install.index("\nPYEOF\n", gui_start)
    gui_source = install[gui_start:gui_end]
    ast.parse(gui_source, filename="raptor-update")
    h.expect(
        "SETTINGS_FILE" not in gui_source
        and "def read_settings(" not in gui_source
        and "def write_settings(" not in gui_source
        and "def _default_settings(" not in gui_source,
        "Update Manager must not write settings.json directly",
    )
    h.expect(
        '["user-settings"]' in gui_source
        and '"show_whats_new_on_boot"' in gui_source
        and '["update-user-settings"]' in gui_source,
        "Update Manager must read and save Show on boot through backup-helper",
    )
    h.expect(
        "run_privileged_stream(helper_path, args)" in gui_source
        and "from raptor_privilege import run_privileged_stream" in gui_source,
        "Update Manager must use the shared privilege launcher",
    )
    for command in (
        '"set-user-permission"', '"set-user-destination"',
        '"update-user-settings"', '["user-settings"]',
    ):
        h.expect(command in gui_source, f"Update Manager must call backup-helper {command}")
    h.expect(
        "backup_steam_games_enabled" not in gui_source,
        "Update Manager must not duplicate the backup settings schema",
    )

    # Disabled categories never start backup work when the window launches.
    init_start = gui_source.index("    def __init__(self, **kwargs):")
    init_end = gui_source.index("    def _on_close_request", init_start)
    init_source = gui_source[init_start:init_end]
    h.expect(
        "\"--confirm\"" not in init_source and "system-backup" not in init_source,
        "window startup must not start backup jobs",
    )
    # Recipes ship the helper and the update helper calls it only on staged updates.
    for recipe in ("recipes/recipe.yml", "recipes/recipe-xfce.yml"):
        text = (ROOT / recipe).read_text(encoding="utf-8")
        h.expect(
            "../files/scripts/raptor-update/backup-helper.py" in text
            and "destination: /usr/lib/raptor/backup-helper" in text
            and "../files/scripts/raptor-update/raptor_privilege.py" in text
            and "destination: /usr/lib/raptor/raptor_privilege.py" in text,
            f"{recipe} must install the backup helper and shared privilege module",
        )
    h.expect(
        'io.github.cerberus9dev.raptorupdate.backup' in install
        and '/usr/lib/raptor/backup-helper' in install
        and 'NOPASSWD: /usr/lib/raptor/backup-helper' in install,
        "polkit and sudoers entries must cover the backup helper",
    )
    h.expect(
        'run_system_image_backup' in install
        and '/usr/lib/raptor/backup-helper system-backup --reason update --confirm' in install,
        "update helper must call the optional backup hook",
    )
    h.expect(
        'if ! /usr/lib/raptor/backup-helper system-backup' in install,
        "backup failure must not fail the system update",
    )
    h.expect(
        "only a small manifest is stored" not in install
        and "pinned deployment keeps its existing OSTree data" in install,
        "system backup UI must explain pinned deployment storage instead of implying near-zero use",
    )
    h.expect(
        "_backup_status_refresh_pending" in install,
        "status refresh requests must not be dropped while a status read is running",
    )


def main():
    if not HELPER.is_file():
        print(f"backup helper not found: {HELPER}", file=sys.stderr)
        return 1
    harness = Harness()
    try:
        test_system_images(harness)
        cs_dir, tf_dir = make_steam(harness)
        test_steam(harness, cs_dir, tf_dir)
        test_apps(harness)
        test_user_settings_cli(harness)
        test_general_settings(harness)
        test_gui_contracts(harness)
    except Exception:  # noqa: BLE001
        traceback.print_exc()
        print(f"backup helper tests failed after {harness.checks} checks", file=sys.stderr)
        print(f"temporary test folder kept for inspection: {harness.temp}", file=sys.stderr)
        return 1
    finally:
        if not os.environ.get("RAPTOR_KEEP_BACKUP_TEST_TMP"):
            harness.cleanup()
    print(f"Backup helper tests passed ({harness.checks} checks).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
