"""Ending Logic or closing its projects without saving: only what the run made itself.

On 1 January 2027 a run that ended closed the song its owner was working on, without saving. So no script here ends Logic or closes a project
without naming what is its own. When any other project is open, or the list of projects cannot be read, nothing is ended or closed.
"""
import subprocess

LOGIC = "com.apple.logic10"
RUNNING = f'if not (application id "{LOGIC}" is running) then return'   # asking for its projects would start Logic
OWN_ONLY = f'''on run own
    {RUNNING}
    tell application id "{LOGIC}"
        repeat with opened in (get path of every document)
            set actual to opened as text
            if actual ends with "/" then set actual to text 1 thru -2 of actual
            considering case
                if own does not contain actual then error "a project that is not this run's own is open: " & actual
            end considering
        end repeat
        WHAT
    end tell
end run'''


class SomebodysProject(RuntimeError):
    pass


def _ask(what, own, limit):
    try:
        answer = subprocess.run(["osascript", "-e", OWN_ONLY.replace("WHAT", what), *map(str, own)], capture_output=True, text=True, timeout=limit)
    except subprocess.TimeoutExpired:
        raise SomebodysProject("Logic does not say which projects are open") from None
    if answer.returncode:
        raise SomebodysProject(answer.stderr.strip() or "Logic does not say which projects are open")


def quit_logic(*own, limit=60):
    """Ends Logic without saving. `own`: the paths of the projects this run may lose."""
    _ask("quit saving no", own, limit)


def close_projects(*own, limit=40):
    """Closes the projects of this run without saving."""
    _ask("close every document saving no", own, limit)
