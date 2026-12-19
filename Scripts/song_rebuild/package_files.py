"""Every file of a .logicx package by digest, except two entries Logic owns that are no part of the project
(12-20): Alternatives/<n>/PreviewMovie.mp4, the save preview, which Save As moves into the new package (LB-29);
and Alternatives/<n>/Autosave/, crash-recovery files Logic rewrites every 30 s while the project is open and
deletes on save and on Save As (LB-30). Every other file stays."""
import stat
from pathlib import Path
from Scripts.score_rebuild.storage import digest


def logic_owned(rel):
    p = rel.split('/')
    return len(p) >= 3 and p[0] == 'Alternatives' and (p[2] == 'Autosave' or len(p) == 3 and p[2] == 'PreviewMovie.mp4')


def files(pkg):
    root = Path(pkg).resolve()
    out = {}
    for f in sorted(root.rglob('*')):
        info = f.lstat()
        if stat.S_ISDIR(info.st_mode):
            continue
        rel = f.relative_to(root).as_posix()
        if not logic_owned(rel):
            out[rel] = 'link' if stat.S_ISLNK(info.st_mode) else digest(f)
    return out
