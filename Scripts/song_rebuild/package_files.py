"""Every file of a .logicx package by digest, except Logic's own save preview (12-20 LB-29: Save As moves
Alternatives/<n>/PreviewMovie.mp4 from the source package into the new one; every other file stays)."""
import stat
from pathlib import Path
from Scripts.score_rebuild.storage import digest


def preview(rel):
    p = rel.split('/')
    return len(p) == 3 and p[0] == 'Alternatives' and p[2] == 'PreviewMovie.mp4'


def files(pkg):
    root = Path(pkg).resolve()
    out = {}
    for f in sorted(root.rglob('*')):
        info = f.lstat()
        if stat.S_ISDIR(info.st_mode):
            continue
        rel = f.relative_to(root).as_posix()
        if not preview(rel):
            out[rel] = 'link' if stat.S_ISLNK(info.st_mode) else digest(f)
    return out
