"""Re-sync this directory from the working copy the pipeline was developed in.

Every ported file is the working-copy file with a fixed list of exact text substitutions that replace machine paths
with the repo layout and environment variables (see SUBS). Nothing else changes, so the behaviour is the working copy's.

  python3 Scripts/song_rebuild/sync.py --pipeline DIR --scorer DIR --norms DIR [--write] [--hashes]

  --pipeline  the working Pipeline/ folder        --scorer  the folder holding dv11.py
  --norms     the folder holding norms.json and check_midi.py
  --score-rebuild  optional working copy of Scripts/score_rebuild: diff only (the repo copy is authoritative)
Without --write: prints one line per file (same | differs | missing-substitution) and a unified diff for each
difference; exit 1 if anything differs. --write rewrites the repo copies. --hashes prints the source sha256s.
A substitution whose pattern no longer matches the source is reported, never skipped silently: port that file by hand.
"""
import argparse, difflib, hashlib, re, sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
HEAVY = "HEAVY=os.environ.get('LPM_HEAVY','').split()\n"
SCORER_DIR = "str(Path(__file__).resolve().parent)"

# (root, source path, repo path, [(regex, replacement), ...]); every regex must match at least once and is replaced
# everywhere. Patterns match the source's machine paths by shape, so no private folder name is written here.
FILES = [
    ('pipeline', 'run.sh', 'run.sh', [
        (r'exec "\$HOME/[^"]*/bin/python"', 'exec "${LPM_PYTHON:-python3}"')]),
    ('pipeline', 'run.py', 'run.py', [
        (r"P=Path\(__file__\)\.resolve\(\)\.parent;V=P\.parent/'[^']*';L=P\.parents\[1\]\nPY=[^\n]*\nC=Path\.home\(\)/'[^']*'\n",
         "P=Path(__file__).resolve().parent;V=P.parents[1]\n"
         "PY=os.environ.get('LPM_PYTHON',sys.executable);SPY=os.environ.get('LPM_SCORER_PYTHON',PY)\n"
         "C=Path(os.environ['LPM_COORD_DIR'])\n" + HEAVY),
        (r'PYTHONPATH=f"\{V\}:\{P\}:[^"]*",LPM_MODEL_DIR=str\(L/\'models\'\),', 'PYTHONPATH=f"{V}:{P}:{V}/Scripts",LPM_LOGIC_LANE=\'lane-1749\','),
        (r"sh\('heavy',", 'sh(*HEAVY,'),
        (r"subprocess\.run\(\['heavy',SPY,'-B',str\(P/'golden\.py'\)\],cwd=P\.parent/'[^']*',",
         "subprocess.run([*HEAVY,SPY,'-B',str(P/'golden.py')],cwd=P,")]),
    ('pipeline', 'common.py', 'common.py', []),
    ('pipeline', 'front.py', 'front.py', []),
    ('pipeline', 'stage_fit.py', 'stage_fit.py', []),
    ('pipeline', 'stage_level.py', 'stage_level.py', []),
    ('pipeline', 'stage_score.py', 'stage_score.py', []),
    ('pipeline', 'stage_midi.py', 'stage_midi.py', []),
    ('pipeline', 'basic_pitch_notes.py', 'basic_pitch_notes.py', []),
    ('pipeline', 'd11.py', 'd11.py', []),
    ('pipeline', 'live_fx.py', 'live_fx.py', []),
    ('pipeline', 'lane_wait.py', 'lane_wait.py', []),
    ('pipeline', 'owner_away.py', 'owner_away.py', []),
    ('pipeline', 'snapshot.py', 'snapshot.py', []),
    ('pipeline', 'ownercheck.py', 'ownercheck.py', []),
    ('pipeline', 'frontwatch.py', 'frontwatch.py', []),
    ('pipeline', 'diag_at.py', 'diag_at.py', []),
    ('pipeline', 'templates_live.py', 'templates_live.py', []),
    ('pipeline', 'live_op.py', 'live_op.py', [
        (r"LOG=Path\.home\(\)/'[^']*/logic-run\.log'", "LOG=Path(os.environ.get('LPM_COORD_DIR','.'))/'logic-run.log'"),
        (r"a=\['heavy',str\(Path\.home\(\)/'[^']*/logic-run\.sh'\),", "a=[*os.environ.get('LPM_HEAVY','').split(),os.environ['LPM_LOGIC_RUN'],")]),
    ('pipeline', 'precheck.py', 'precheck.py', [
        (r"W=P\.parent;V=W/'[^']*'", 'V=P.parents[1]')]),
    ('pipeline', 'freeze.py', 'freeze.py', [
        (r"V=P\.parent/'[^']*/Scripts/score_rebuild';S=Path\.home\(\)/'[^']*'", "V=P.parent/'score_rebuild';S=P.parent")]),
    ('pipeline', 'stage_notefit.py', 'stage_notefit.py', [
        (r"sys\.path\.insert\(0,str\(Path\(__file__\)\.resolve\(\)\.parents\[1\]/'[^']*'\)\)", f"sys.path.insert(0,{SCORER_DIR})"),
        (r"CHECK=Path\.home\(\)/'[^']*/check_midi\.py'", "CHECK=Path(__file__).resolve().parent/'norms/check_midi.py'"),
        (r"\(Path\(__file__\)\.resolve\(\)\.parents\[1\]/'[^']*/dv11\.py'\)", "(Path(__file__).resolve().parent/'dv11.py')")]),
    ('pipeline', 'notefit/core.py', 'notefit/core.py', [
        (r"\(Path\.home\(\)/'[^']*/norms\.json'\)", "(Path(__file__).resolve().parents[1]/'norms/norms.json')")]),
    ('pipeline', 'notefit/templates.py', 'notefit/templates.py', []),
    ('pipeline', 'notefit/limiter.py', 'notefit/limiter.py', []),
    ('pipeline', 'notefit/template_request.py', 'notefit/template_request.py', []),
    ('pipeline', 'notefit/calib_r0.py', 'notefit/calib_r0.py', []),
    ('pipeline', 'notefit/test_core.py', 'notefit/test_core.py', []),
    ('scorer', 'dv11.py', 'dv11.py', []),
    ('norms', 'norms.json', 'norms/norms.json', []),
    ('norms', 'physical_ranges.json', 'norms/physical_ranges.json', []),
    ('norms', 'check_midi.py', 'norms/check_midi.py', [
        (r'\| [A-Z_]+ A\.5; CC numbers', '| editable-MIDI rule: only these controllers; CC numbers')]),
]
# Written for the repo, not synced: golden.py (re-scores fixtures/golden), selfcheck.sh, sync.py, README in docs.
# Left in the working copy on purpose: per-song diagnostics (notefit/rerank.py, notefit/golden.py, notefit/diag_mask.py,
# notefit/budget.py, notefit/calibrate_*.py, notefit/validate_templates.py), test_pipeline.py, templates_run.sh, pending/.


def port(text, subs):
    missing = [pat for pat, _ in subs if not re.search(pat, text)]
    for pat, new in subs:
        text = re.sub(pat, lambda _: new, text)
    return text, missing


def main(argv=None):
    a = argparse.ArgumentParser()
    a.add_argument('--pipeline', type=Path, required=True)
    a.add_argument('--scorer', type=Path, required=True)
    a.add_argument('--norms', type=Path, required=True)
    a.add_argument('--score-rebuild', type=Path, help='a Scripts/score_rebuild copy to compare (report only)')
    a.add_argument('--write', action='store_true')
    a.add_argument('--hashes', action='store_true')
    args = a.parse_args(argv)
    roots = dict(pipeline=args.pipeline, scorer=args.scorer, norms=args.norms)
    bad = 0
    for root, src, dst, subs in FILES:
        source = roots[root] / src
        raw = source.read_bytes()
        if args.hashes:
            print(hashlib.sha256(raw).hexdigest(), f'{root}/{src}')
            continue
        want, missing = port(raw.decode(), subs)
        target = HERE / dst
        have = target.read_text() if target.exists() else ''
        if missing:
            bad += 1
            print('missing-substitution', dst, *[m.splitlines()[0][:60] for m in missing])
        elif want == have:
            print('same', dst)
            continue
        else:
            bad += 1
            print('differs', dst)
            sys.stdout.writelines(difflib.unified_diff(have.splitlines(True), want.splitlines(True), f'repo/{dst}', f'source/{src}'))
        if args.write and not missing:
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(want)
            if src.endswith('.sh'):
                target.chmod(0o755)
    if args.score_rebuild:
        # The repo's Scripts/score_rebuild is the source of truth: report how a working copy differs, never write.
        repo = HERE.parent / 'score_rebuild'
        for f in sorted({p.name for p in repo.glob('*.py')} | {p.name for p in args.score_rebuild.glob('*.py')}):
            a, b = repo / f, args.score_rebuild / f
            have = a.read_text() if a.exists() else ''
            want = b.read_text() if b.exists() else ''
            if have == want:
                print('same', f'score_rebuild/{f}'); continue
            bad += 1; print('differs', f'score_rebuild/{f}')
            sys.stdout.writelines(difflib.unified_diff(have.splitlines(True), want.splitlines(True), f'repo/score_rebuild/{f}', f'source/{f}'))
    return 1 if bad and not args.write else 0


if __name__ == '__main__':
    sys.exit(main())
