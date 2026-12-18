"""Keep host-only preset settings distinct from renderable sampler instruments."""
from pathlib import Path

from rank_stock import family, sha


def settings(library, app):
    seen = {}
    roots = [library, app/'Contents/Resources/Library.bundle',
             Path('/Library/Application Support/Logic'), app/'Contents/Resources']
    for index,base in enumerate(roots):
        root = base/'Plug-In Settings'
        for p in sorted(root.rglob('*')):
            if not p.is_file() or p.is_symlink() or p.name.startswith('.'):
                continue
            rel = p.relative_to(root)
            if p.suffix.lower() not in ('.pst','.acp','.aupreset','.exs','.cst','.smp','.qsm'):
                continue
            if rel.parts[0]=='Sampler' and p.suffix.lower()=='.exs' and index in (0,1):
                continue
            name = f'{index}/{rel.as_posix()}'
            h = sha(p.read_bytes())
            yield dict(id=name,hash=h,duplicate=seen.get(h),family=family(rel),
                       exclusion='host plug-in setting outside standalone sampler bank')
            seen.setdefault(h,name)
