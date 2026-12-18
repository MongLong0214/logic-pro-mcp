"""Content-address the inputs and keep every write inside a new, private workspace."""
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import stat
import tempfile
import unicodedata


class Refuse(ValueError):
    """Stable, path-free reason for a rejected job."""


def require(ok, reason):
    if not ok:
        raise Refuse(reason)


def encode(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, allow_nan=False,
                      separators=(",", ":")).encode("utf-8")


def key(value):
    return hashlib.sha256(encode(value)).hexdigest()


def stamp(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def regular(path):
    path = Path(path).absolute()
    require(path == path.resolve() and ".." not in path.parts, "unsafe_path")
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode), "unsafe_file")
    return info


@contextmanager
def reading(path):
    before = stamp(regular(path))
    flags = os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW
    with os.fdopen(os.open(path, flags), "rb") as handle:
        require(stamp(os.fstat(handle.fileno())) == before, "input_changed")
        yield handle
        require(stamp(os.fstat(handle.fileno())) == before, "input_changed")
    require(stamp(regular(path)) == before, "input_changed")


def digest(path):
    result = hashlib.sha256()
    with reading(path) as source:
        for block in iter(lambda: source.read(512 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def data(path, maximum=128 << 20):
    with reading(path) as source:
        require(os.fstat(source.fileno()).st_size <= maximum, "oversize_file")
        return source.read()


def single(items):
    found = {}
    for k, v in items:
        require(k not in found, "duplicate_field")
        found[k] = v
    return found


def read_json(path):
    def reject(_):
        raise Refuse("nonfinite_field")
    return json.loads(data(path), object_pairs_hook=single, parse_constant=reject)


def check_dir(folder):
    p = Path(folder).absolute()
    require(p.resolve() == p and p.is_dir() and ".." not in p.parts, "unsafe_directory")
    return p


def private_dir(folder):
    p = Path(folder).absolute()
    require(p.resolve() == p and ".." not in p.parts, "unsafe_directory")
    if not p.parent.exists():
        private_dir(p.parent)
    p.mkdir(mode=0o700, exist_ok=True)
    info = check_dir(p).stat()
    require(info.st_uid == os.getuid() and info.st_mode & 0o077 == 0, "workspace_not_private")
    return p


def prepare(folder, inputs):
    """Refuse a target inside, enclosing or aliasing an input or project."""
    base = Path(folder).absolute()
    require(base.resolve() == base and not any(x.casefold().endswith(".logicx") for x in base.parts),
            "unsafe_workspace")
    for src in inputs:
        real = Path(src).resolve(strict=True)
        require(not (base == real or base in real.parents or real in base.parents), "unsafe_workspace")
    return private_dir(base)


def publish(path, content):
    """Immutable write with same-volume, no-clobber publication and byte-checked resume."""
    p = Path(path).absolute()
    private_dir(p.parent)
    require(p == p.resolve() and isinstance(content, bytes), "unsafe_destination")
    want = hashlib.sha256(content).hexdigest()
    if not os.path.lexists(p):
        fd, tmp = tempfile.mkstemp(prefix=".writing-", dir=p.parent)
        try:
            with os.fdopen(fd, "wb") as f:
                f.write(content)
                f.flush()
                os.fsync(f.fileno())
            try:
                os.link(tmp, p, follow_symlinks=False)
            except FileExistsError:
                pass
        finally:
            os.unlink(tmp)
    found = regular(p)
    require(found.st_nlink == 1 and found.st_uid == os.getuid() and
            not found.st_mode & 0o077 and digest(p) == want, "artifact_conflict")
    return want


def put_json(path, value):
    return publish(path, encode(value) + b"\n")


class Preferences:
    """One recovery file per global preference, shared by runs under an output root."""

    def __init__(self, root):
        self.root = private_dir(root / "Preferences")

    def _path(self, name):
        require(name in ("policy", "collection", "output"), "unknown_setting")
        return self.root / (name + ".json")

    def remember(self, name, current, requested):
        path = self._path(name)
        if not os.path.lexists(path):
            put_json(path, {"value": current, "requested": requested})
        record = read_json(path)
        previous = record["value"]
        require(key(record["requested"]) == key(requested), "settings_version_changed")
        if isinstance(requested, dict):
            require(isinstance(previous, dict) and previous.keys() == current.keys() == requested.keys()
                    and all(isinstance(previous[k], str) and previous[k] and
                            (current[k] == previous[k] or current[k] in
                             (requested[k] if isinstance(requested[k], list) else [requested[k]])) for k in current),
                    "settings_changed_externally")
        else:
            require(type(previous) is type(requested) and current in (previous, requested),
                    "settings_changed_externally")
        return previous

    def clear(self, name, previous):
        path = self._path(name)
        require(key(read_json(path)["value"]) == key(previous), "settings_journal_changed")
        path.unlink()


def display(title, limit=64):
    word = "".join(" " if c in '/\\:,"' or unicodedata.category(c)[0] == "C" else c
                   for c in unicodedata.normalize("NFC", title))
    simple = " ".join(word.split()).strip(". ")[:limit].strip(". ")
    require(simple and simple not in {".", ".."}, "unusable_name")
    return simple
