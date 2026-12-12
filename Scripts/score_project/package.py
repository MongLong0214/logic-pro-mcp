"""Copy a closed package without allowing the editing path to alias an input."""
from contextlib import contextmanager
from hashlib import sha256
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import stat
import tempfile


class Incomplete(ValueError):
    pass


def require(value, reason="incomplete_observation"):
    if not value:
        raise Incomplete(reason)


def file_hash(path):
    path = Path(path)
    before = path.lstat()
    require(stat.S_ISREG(before.st_mode) and before.st_nlink == 1, "invalid_asset")
    digest = sha256()
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK),"rb") as src:
        require(os.path.samestat(before, os.fstat(src.fileno())), "asset_changed")
        for block in iter(lambda:src.read(262144),b""):
            digest.update(block)
    after = path.lstat()
    require(os.path.samestat(before,after) and before.st_ctime_ns == after.st_ctime_ns
            and before.st_size == after.st_size, "asset_changed")
    return digest.hexdigest()


def _inventory(root):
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
                files[key] = file_hash(child)
        require(folder.stat().st_ctime_ns == prior.st_ctime_ns, "package_changed")
    descend(root)
    require(any(p.startswith("Alternatives/") and p.endswith("/ProjectData") for p in files),
            "invalid_package")
    return files


def fingerprint(package):
    files = _inventory(Path(package))
    return sha256(json.dumps(files,sort_keys=True,separators=(",",":")).encode()).hexdigest()


@contextmanager
def revision(source, destination, expected):
    """Yield a fresh work package. Never overwrite or clean up another version."""
    source, destination = Path(source), Path(destination)
    base, target = source.resolve(strict=True), destination.resolve()
    require(target != base and base not in target.parents and not destination.is_symlink(), "unsafe_destination")
    require(fingerprint(source) == expected, "source_changed")
    target.mkdir(parents=True, mode=0o700, exist_ok=True)
    work = Path(tempfile.mkdtemp(dir=target,prefix="Revision-"))/"Score.logicx"
    try:
        # Copy links as links so a concurrent replacement is never followed.
        # Validation refuses any such copy before returning an editing path.
        shutil.copytree(base,work,symlinks=True,copy_function=shutil.copy2)
        require(fingerprint(work) == expected, "copy_changed")
        require(fingerprint(source) == expected, "source_changed")
        yield work
    finally:
        require(fingerprint(source) == expected, "source_changed")


def check_samples(package, expected):
    """Use hashes supplied by the generator, independently of the package."""
    require(expected, "empty_allowlist")
    samples = {}
    for key,digest in expected.items():
        name = PurePosixPath(key)
        require(not name.is_absolute() and len(name.parts) == 2 and ".." not in name.parts
                and name.suffix.lower() == ".wav" and name.as_posix() == key, "invalid_allowlist")
        samples["Media/Samples/"+key] = digest
    files = _inventory(Path(package))
    for path,digest in files.items():
        if path in samples:
            require(samples[path] == digest, "sample_changed")
            continue
        suffix = Path(path).suffix.lower()
        require(not path.lower().startswith("media/") and suffix not in {
            ".wav",".wave",".mp3",".aif",".aiff",".caf",".flac",".m4a",".ogg",".aac",".mp4"
        }, "unexpected_audio")
        with (Path(package)/path).open("rb") as stream:
            header = stream.read(12)
        require(header[:4] not in (b"RIFF",b"FORM",b"fLaC",b"caff",b"OggS") and
                header[:3] != b"ID3", "unexpected_audio")
    require(samples.keys() <= files.keys(), "missing_media")
    return samples
