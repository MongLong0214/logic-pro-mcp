"""Reconcile the package with the files that were actually installed on its channel strips."""
import os
from pathlib import Path
import stat

from . import instruments, runner
from .storage import check_dir, digest, key, reading, require, stamp


def expected(folder, score):
    result = {}
    for line in score.lines:
        _, record = instruments.load(*runner.program_files(folder, line))
        require(record["title"] == line.name and line.region not in result, "unbound_instrument")
        inventory = {a["name"]: a["sha"] for a in record["samples"]}
        inventory[record["patch"]] = record["sha"]
        result[line.region] = inventory
    return result


def package(path, score, hashes):
    root = check_dir(path)
    require(root.suffix == ".logicx" and os.path.isdir(root / "Alternatives"), "not_a_project")
    media = {}
    require(set(hashes) == {row.region for row in score.lines}, "partial_asset_inventory")
    for row in score.lines:
        lookup = hashes[row.region]
        for filename, sha in lookup.items():
            if filename == row.name + ".exs":
                continue
            require(Path(filename).name == filename and filename.endswith(".wav"), "unsafe_reference")
            rel = "Media/Samples/" + row.name + "/" + filename
            require(rel not in media, "duplicate_reference")
            media[rel] = sha
    require(media, "empty_sample_inventory")
    files = {}
    seen = set()

    def walk(folder):
        before = stamp(folder.lstat())
        for f in sorted(folder.iterdir()):
            info = f.lstat()
            rel = f.relative_to(root).as_posix()
            require(not stat.S_ISLNK(info.st_mode), "external_link")
            if stat.S_ISDIR(info.st_mode):
                walk(f)
                continue
            require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "aliased_asset")
            h = digest(f)
            preview = False
            if rel in media:
                require(h == media[rel], "sample_changed")
                seen.add(rel)
            else:
                with reading(f) as fp:
                    header = fp.read(16)
                preview = rel.startswith("Alternatives/") and f.name == "PreviewMovie.mp4"  # Logic's own save preview, not media
                require(preview or not rel.lower().startswith("media/") and f.suffix.lower() not in
                        {".wav", ".wave", ".mp3", ".aif", ".aiff", ".caf", ".flac", ".mp4", ".mov",
                         ".m4a", ".ogg", ".aac", ".aifc", ".opus", ".alac", ".ac3", ".exs"}
                        and header[:4] not in (b"RIFF", b"RF64", b"BW64", b"FORM", b"fLaC", b"caff", b"OggS")
                        and header[:3] != b"ID3" and header[4:8] != b"ftyp", "unaccounted_media")
            # Save As moves Logic's own save preview from the source package to the new one (12-20, LB-29), so it
            # is no part of the project's identity; every other file still is.
            if not preview:
                files[rel] = h
            require(stamp(f.lstat()) == stamp(info), "package_changed")
        require(stamp(folder.lstat()) == before, "package_changed")

    walk(root)
    require(seen == set(media), "missing_samples")
    require("Alternatives/000/ProjectData" in files, "missing_project_data")
    return dict(files=len(files), samples=len(media), mediaDigest=key(media),
                projectData=files["Alternatives/000/ProjectData"], digest=key(files))
