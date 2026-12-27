"""Shared sudo/pkexec launcher handling for Raptor Update Manager and Cortex."""

import io
import shutil
import subprocess

_REFUSAL_MARKERS = (
    "a password is required",
    "no password was provided",
    "may not run sudo",
    "not in the sudoers",
    "is not allowed to",
    "no tty present",
    "a terminal is required",
)


def launcher_commands(helper_path, args=None):
    """Return privilege-launcher commands for a helper, in fallback order."""
    extra_args = [str(item) for item in (args or [])]
    commands = []
    if shutil.which("sudo"):
        commands.append(["sudo", "-n", helper_path] + extra_args)
    if shutil.which("pkexec"):
        # pkexec selects the action from the installed polkit policy path
        # (org.freedesktop.policykit.exec.path), which maps each helper.
        commands.append(["pkexec", helper_path] + extra_args)
    return commands


def _is_refusal(text):
    lowered = (text or "").lower()
    return any(marker in lowered for marker in _REFUSAL_MARKERS)


def run_privileged_stream(helper_path, args=None):
    """Start a privileged helper and return the running process."""
    last_error = ""
    for command in launcher_commands(helper_path, args):
        try:
            proc = subprocess.Popen(
                command,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                bufsize=1,
                start_new_session=True,
            )
        except OSError:
            continue
        try:
            proc.wait(timeout=0.5)
        except subprocess.TimeoutExpired:
            return proc
        out = proc.stdout.read() if proc.stdout else ""
        if _is_refusal(out):
            last_error = out.strip()
            continue
        proc.stdout = io.StringIO(out)
        return proc
    raise RuntimeError(
        "Could not get administrator permission to run "
        f"{helper_path}. {last_error or 'No way to ask for permission is available on this system.'} "
        "Try again, if it keeps failing, the system setup may need attention."
    )


def run_privileged_wait(helper_path, args=None, timeout=120):
    """Run a privileged helper to completion; return (ok, output_or_error)."""
    commands = launcher_commands(helper_path, args)
    if not commands:
        return False, "No permission tool is available."
    last_error = ""
    for command in commands:
        try:
            proc = subprocess.run(
                command, check=False, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            return False, "Backup helper timed out."
        except OSError as exc:
            last_error = str(exc)
            continue
        output = ((proc.stdout or "") + "\n" + (proc.stderr or "")).strip()
        if proc.returncode == 0:
            return True, output
        last_error = output or f"exit {proc.returncode}"
        if not _is_refusal(last_error):
            break
    return False, last_error
