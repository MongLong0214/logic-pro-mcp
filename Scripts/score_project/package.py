"""Copy a closed package without allowing the editing path to alias an input."""
from collections.abc import Mapping
from contextlib import contextmanager
from hashlib import sha256
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import tempfile
import unicodedata


class Incomplete(ValueError):
    pass


def require(value, reason="incomplete_observation"):
    if not value:
        raise Incomplete(reason)


def file_hash(path):
    try:
        return _read_hash(Path(path))
    except OSError as error:
        raise Incomplete("asset_unavailable") from error


def _read_hash(path, headers=None):
    before = path.lstat()
    require(stat.S_ISREG(before.st_mode) and before.st_nlink == 1, "invalid_asset")
    digest = sha256()
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as src:
        require(os.path.samestat(before, os.fstat(src.fileno())), "asset_changed")
        first = src.read(12)
        if headers is not None:
            headers[path] = first
        digest.update(first)
        for block in iter(lambda: src.read(262144), b""):
            digest.update(block)
    after = path.lstat()
    require(os.path.samestat(before,after) and before.st_ctime_ns == after.st_ctime_ns
            and before.st_size == after.st_size, "asset_changed")
    return digest.hexdigest()


def _inventory(root, headers=None):
    try:
        return _scan(root, headers)
    except OSError as error:
        raise Incomplete("asset_unavailable") from error


def _scan(root, headers):
    require(root.suffix == ".logicx" and root.is_dir() and not root.is_symlink(), "invalid_package")
    files = {}
    def descend(folder):
        prior = folder.stat()
        for child in sorted(folder.iterdir()):
            key = child.relative_to(root).as_posix()
            require(not child.is_symlink(), "invalid_asset")
            if child.is_dir():
                descend(child)
            else:
                files[key] = _read_hash(child, headers)
        current = folder.lstat()
        require(os.path.samestat(prior, current)
                and prior.st_ctime_ns == current.st_ctime_ns, "package_changed")
    descend(root)
    require(any(re.fullmatch("Alternatives/[0-9]+/ProjectData", name)
                and digest != sha256(b"").hexdigest() for name, digest in files.items()),
            "invalid_package")
    return files


def fingerprint(package):
    files = _inventory(Path(package))
    return sha256(json.dumps(files,sort_keys=True,separators=(",",":")).encode()).hexdigest()


def transient(name):
    return name == "Resources/ProjectInformation.plist" or bool(re.fullmatch(
        r"Alternatives/[0-9]+/(?:(?:Autosave|Project File Backups|Undo Data[.]nosync)/.+|"
        r"DisplayState[.]plist|DisplayStateArchive|WindowImage[.]jpg|MetaData[.]plist|PreviewMovie[.]mp4)", name))


def working_files(path):
    """A rotating autosave may disappear between enumeration and the read. Never follow links."""
    result = {}
    def visit(folder):
        try:
            children = list(folder.iterdir())
        except FileNotFoundError:
            if transient(folder.relative_to(path).as_posix()+"/entry"):
                return
            raise
        for child in children:
            name = child.relative_to(path).as_posix()
            try:
                info = child.lstat()
                if stat.S_ISDIR(info.st_mode):
                    visit(child)
                else:
                    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "invalid_asset")
                    result[name] = _read_hash(child)
            except (FileNotFoundError, Incomplete) as exc:
                if not transient(name+"/entry") and not transient(name):
                    raise
                if isinstance(exc, Incomplete) and str(exc) != "asset_changed":
                    raise
                result[name] = "rotating"
    require(path.resolve(strict=True) == path and path.is_dir(), "copy_changed")
    visit(path)
    return result


@contextmanager
def revision(source, destination, expected):
    """Yield a fresh work package. Never overwrite or clean up another version."""
    source, destination = Path(source), Path(destination)
    try:
        identity = source.lstat()
        base, target = source.resolve(strict=True), destination.resolve()
    except (OSError, RuntimeError) as error:
        raise Incomplete("invalid_package") from error

    def unchanged():
        try:
            require(os.path.samestat(identity, source.lstat()), "source_changed")
            require(fingerprint(source) == expected, "source_changed")
        except OSError as error:
            raise Incomplete("source_changed") from error

    # Reject a destination inside *any* project before creating a directory.
    # Check both the requested location and the location reached through aliases.
    for folder in (destination.absolute(), target):
        require(not any(component.casefold().endswith(".logicx") for component in folder.parts),
                "unsafe_destination")
    require(target != base and base not in target.parents and not destination.is_symlink(),
            "unsafe_destination")
    unchanged()
    try:
        target.mkdir(parents=True, mode=0o700, exist_ok=True)
        require(target.is_dir() and target.resolve(strict=True) == target, "unsafe_destination")
        work = Path(tempfile.mkdtemp(dir=target, prefix="Revision-")) / "Score.logicx"
        require(work.parent.resolve(strict=True) == work.parent, "unsafe_destination")
    except OSError as error:
        raise Incomplete("unsafe_destination") from error
    try:
        # Copy links as links so a concurrent replacement is never followed.
        # Validation refuses any such copy before returning an editing path.
        try:
            shutil.copytree(base, work, symlinks=True, copy_function=shutil.copy2)
        except OSError as error:
            raise Incomplete("copy_failed") from error
        require(fingerprint(work) == expected, "copy_changed")
        unchanged()
        owned, package = work.parent.lstat(), work.lstat()
        try:
            yield work
        finally:
            try:
                require(work.resolve(strict=True) == work and
                        work.is_dir() and os.path.samestat(owned, work.parent.lstat()) and
                        os.path.samestat(package, work.lstat()), "copy_changed")
            except (OSError, RuntimeError) as error:
                raise Incomplete("copy_changed") from error
    finally:
        unchanged()


def check_samples(package, expected):
    """Use hashes supplied by the generator, independently of the package."""
    require(isinstance(expected, Mapping) and expected, "empty_allowlist")
    samples = {}
    identities = set()
    for key, digest in expected.items():
        require(isinstance(key, str) and isinstance(digest, str)
                and re.fullmatch("[0-9a-f]{64}", digest), "invalid_allowlist")
        identity = unicodedata.normalize("NFC", key).casefold()
        require(identity not in identities, "ambiguous_sample")
        identities.add(identity)
        name = PurePosixPath(key)
        require(not name.is_absolute() and len(name.parts) == 2 and ".." not in name.parts
                and name.suffix.lower() == ".wav" and name.as_posix() == key, "invalid_allowlist")
        samples["Media/Samples/"+key] = digest
    headers = {}
    files = _inventory(Path(package), headers)
    for path, digest in files.items():
        if path in samples:
            require(samples[path] == digest, "sample_changed")
            continue
        suffix = Path(path).suffix.lower()
        require(not path.lower().startswith("media/") and suffix not in {
            ".wav",".wave",".mp3",".aif",".aiff",".caf",".flac",".m4a",".ogg",".aac",".mp4",
            ".mov",".mpa",".aifc",".alac",".opus",".m4b",".ac3"
        }, "unexpected_audio")
        header = headers[Path(package) / path]
        require(header[:4] not in (b"RIFF",b"RF64",b"BW64",b"FORM",b"fLaC",b"caff",b"OggS")
                and header[:3] != b"ID3" and header[4:8] != b"ftyp", "unexpected_audio")
    require(samples.keys() <= files.keys(), "missing_media")
    return samples
