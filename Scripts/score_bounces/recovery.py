"""A single private journal remains until exact readback of the original state."""
from copy import deepcopy
import json
import os
import stat

from .pcm import directory_id, require_file
from .plan import check, digest, RenderError


MARKER = "restore.json"


def owned(state, plan):
    check(isinstance(state, dict) and state.get("project") == plan["project"]
          and state.get("revision") == plan["revision"], "foreign_project")


def begin(directory, plan, state):
    identifier = directory_id(directory)
    record = dict(directory=identifier, plan=digest(plan), state=state, digest=digest(state))
    encoded = json.dumps(record, allow_nan=False).encode()
    check(json.loads(encoded) == record, "unrepresentable_state")
    marker = directory / MARKER
    with marker.open("xb") as stream:
        stream.write(encoded)
        stream.flush()
        os.fsync(stream.fileno())
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)
    return dict(directory=identifier, marker=require_file(marker), seal=digest(record))


def discard_partial(path, baseline):
    if not os.path.lexists(path):
        return
    marker = path.parent / MARKER
    if directory_id(path.parent) != baseline["directory"] or require_file(marker) != baseline["marker"]:
        return
    # Cleanup must remain in the directory we created. A host can return
    # late, after an operator has moved or replaced the chosen destination.
    fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(fd)
        check([info.st_dev, info.st_ino] == baseline["directory"], "changed_inventory")
        entry = os.stat(path.name, dir_fd=fd, follow_symlinks=False)
        if stat.S_ISREG(entry.st_mode) and entry.st_uid == os.getuid() and entry.st_nlink == 1:
            os.unlink(path.name, dir_fd=fd)
    finally:
        os.close(fd)


def _read_journal(directory, plan, expected):
    identifier = directory_id(directory)
    marker = directory / MARKER
    check(directory.stat().st_mode & 0o077 == 0 and directory.stat().st_uid == os.getuid(),
          "invalid_folder")
    check(marker.is_file() and not marker.is_symlink(), "missing_journal")
    stamp = require_file(marker)
    try:
        with os.fdopen(os.open(marker, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
            record = json.load(stream)
    except (OSError, ValueError, UnicodeError):
        raise RenderError("changed_journal") from None
    check(isinstance(record, dict) and set(record) == {"directory", "plan", "state", "digest"}
          and record["directory"] == identifier and record["plan"] == digest(plan)
          and record["digest"] == digest(record["state"]), "changed_journal")
    actual = dict(directory=identifier, marker=stamp, seal=digest(record))
    check(expected is None or expected == actual, "changed_journal")
    owned(record["state"], plan)
    check(directory_id(directory) == identifier and require_file(marker) == stamp, "changed_journal")
    return record["state"], actual


def _apply(host, plan, state):
    owned(state, plan)
    owned(host.snapshot(), plan)
    host.restore(deepcopy(state))
    check(digest(host.snapshot()) == digest(state), "restoration_unverified")


def restore(host, plan, directory, *, expected=None, snapshot=None):
    # A live caller retains the original snapshot in memory. Restore from
    # that copy even if the journal has been lost. A subsequent process
    # must validate the journal and the document before making any change.
    if snapshot is None:
        snapshot, expected = _read_journal(directory, plan, expected)
    _apply(host, plan, snapshot)
    recorded, _ = _read_journal(directory, plan, expected)
    check(digest(snapshot) == digest(recorded), "changed_journal")
    (directory / MARKER).unlink()
