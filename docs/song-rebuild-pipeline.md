# Rebuild a song as a scored Logic project

`Scripts/song_rebuild/run.sh` turns a generated song with stems and MIDI into an editable Logic project that is
measured against the original. One command, no per-song settings: song folder in; reopened Logic project, bounce,
A–C checks and the D-v1.1 sound-match report out. It builds on the score front end in
[score-rebuild.md](score-rebuild.md) and the stock-sound scorer modules (`Scripts/stock_*.py`).

The run drives Logic. It needs exclusive use of the machine's Logic lane (see [Live lane](#live-lane)).

## Input

```
song/
  Mix.wav            the full mix
  stems/*.wav        one stem per part, same length as the mix (vocal stems are excluded automatically)
  assisted/*.mid     optional: MIDI supplied with the song, matched to stems by name
```

A part with supplied MIDI uses it. Every other audible part is transcribed by the front end's own engines
(`stage_midi.py`). A part whose stem RMS is below 0.001 gets no MIDI and is muted.

An optional third argument is a finished MIDI folder (for example note-fit output from `stage_notefit.py`). It is
imported unchanged (`LPM_MIDI_ASIS=1`): no refine, regularise or expression rewrite. A `release.json` in that folder
(`{"<role>": seconds}`) sets each part's Sampler amp Release.

## Command

```sh
python3 -m venv .venv && .venv/bin/pip install -r Scripts/score_rebuild/requirements.txt
export LPM_PYTHON="$PWD/.venv/bin/python"   # front end; LPM_SCORER_PYTHON defaults to the same
export LPM_MODEL_DIR=/path/to/models        # see score-rebuild.md
export LPM_COORD_DIR=/path/to/coordinator   # holds logic.lock, lpm-live.lock, logic-run.sh
Scripts/song_rebuild/selfcheck.sh           # offline tests + golden scorer check; stamps the code for precheck
Scripts/song_rebuild/run.sh song/ out/ [as_is_midi/]
```

| Variable | Meaning | Default |
|---|---|---|
| `LPM_PYTHON` | interpreter for the front end and live stages | `python3` / the running interpreter |
| `LPM_SCORER_PYTHON` | interpreter for the scoring stages | `LPM_PYTHON` |
| `LPM_COORD_DIR` | coordinator folder: `logic.lock`, `lpm-live.lock`, `logic-run.sh`, `logic-run.log` | required |
| `LPM_HEAVY` | command prefix for heavy stages (a local resource limiter), split on spaces | none |
| `LPM_OWNER_AWAY` | `1` treats the 122 s keyboard/mouse idle requirement as met | `1` |

Every stage writes its result to `out/` and is skipped when the result exists, so a stopped run resumes where it
stopped.

## Stages

| Stage | File | Live | Output |
|---|---|---|---|
| MIDI | `stage_midi.py` | no | `out/MIDI/<Part>.mid` |
| Front end: score, banks, arrangement, edit study, A–C audit | `front.py` → `Scripts/score_rebuild` | yes | `out/Build/<song>/<digest>/audit.json` |
| Fit | `stage_fit.py` | no | `out/plan-0.json`, `out/baseline.json` |
| Stock FX on a private project copy, save, reopen, read back, bounce | `live_fx.py` | yes | `<build>/Host/arrangement/<attempt>/` |
| Score | `stage_score.py` | no | `<attempt>/score.json`, `out/score-N.json` |
| Level and headroom | `stage_level.py` | no | `out/plan-N+1.json` |
| D11 mix check | `d11.py` | no | `<attempt>/d11.json` |
| Report | `run.py` | no | `out/report.json` |

**Fit.** Each part's search bars are 4 bars evenly spaced over the bars where its stem is audible (above −50 LUFS);
every other bar is held out and only used for the D verdict. On search bars only, a high shelf of −6, 0 or +6 dB at
3.2 kHz is chosen by the D-v1.1 bar error. A part with fewer than 8 audible bars is not fitted. A part whose stem
peaks at −8 dBFS or louder gets a Limiter that only catches peaks (Output −1 dB, Gain 0).

**Live FX and levels.** The plan is applied with stock Logic plug-ins (Channel EQ, Limiter, Gain, Sampler Release),
the project is saved, reopened, read back and bounced. Each part's bounce level is compared with its stem RMS. Up to
8 attempts: `stage_level.py` sets levels only with the Gain plug-in after the Limiter, which is linear, so
the next bounce is predicted exactly: every part goes to the highest common level in −0.45…−0.15 dB of its stem
level whose summed peak stays at or below 0.995. If none fits, parts stay at −0.15 dB and ONE peak-only stock
Limiter (Output −1 dB, Gain 0) goes on the output. Part solos, the pre-master `Mix` and `Silence` are bounced as
32-bit float with no master plug-in, so levels and additivity are measured before the master; then the master Limiter
is inserted, the project saved and `Mix Master` bounced (24-bit) for headroom and gain reduction (max dB and % of
10 ms frames above 0.5 dB; the run fails above 3 dB or 2 %). No Limiter is ever driven harder to gain level. Plug-in values always stay inside the ranges Logic accepts (Limiter Output −10…0 dB, Limiter Gain and
Gain ±20 dB, Channel EQ gain ±20 dB).

## Criteria

**A–C** (`report.result.AC.passes`): the front end's audit has no failures (normal MIDI, standard Sampler
instruments, readable names, identical after save and reopen, no external references), every edit-study render
passes, the final bounce has no mix failures, and every part's level is within ±0.5 dB of its stem RMS.

**D-v1.1** (`report.result.D.passes`), on the reopened bounce, per part and bar against the part's stem:

- Each bar is cut on the score's bar lines, the render is compared from the same start (only its level is matched, on search bars) and
  measured in 40 bands per frame (`dv11.py`).
- Masking floor: per part, band and frame, floor = max(original mix band level − 40 dB, −80 dBFS). Stem and render
  cells are both raised to the floor, then the dB residual is taken. A cell the mix buries by more than 40 dB cannot
  count against or for the render.
- Pass needs all of: median bar error ≤ 6 dB and p95 ≤ 18 dB over all bars; at least 60 % of the active bars (not
  silent on the native render) ≤ 10 dB; on held-out bars, D0 reduced by ≥ 15 % against the native render with the
  95 % lower bound of a 4-bar block bootstrap ≥ 10 %; no part whose whole 95 % paired interval is worse than native.

**D11** (`d11.json`) is reported alongside: the 2 dB mix-window test of the bounce against the vocal-free
accompaniment. It is an upper bound and not part of PASS.

`report.json` holds `PASS = AC.passes and D.passes`, the final plan, the iteration count and the D11 result.

## Checks that run by themselves

- `golden.py` decides whether a bar is quiet on the level-matched render; the live scorer (`common.rows`) on the render as
  bounced. The golden values hold for the first.
- `golden.py` re-scores the committed fixture in `fixtures/golden` and must reproduce `expected.json` exactly; run.py
  runs it before every score, so a changed scorer stops the run. Last-bit float results depend on the numpy/scipy
  build, so values are stored per stack; a scorer interpreter with an unrecorded stack fails until `golden.py --write`.
- Before a freeze, `LPM_GOLDEN_ARCHIVE=<archived run> python -m unittest Scripts.test_song_rebuild_pipeline.ArchiveGolden`
  runs the archive's own golden check against this repo's scorer (skipped when the variable is unset).
- `precheck.py` runs before each live operation, before the lock is taken: the selfcheck stamp matches the code,
  plan values are inside Logic's ranges, the build's settings match the code revision, no competing server or test
  run, Logic is running with no other documents open.

## Compare, edit and improve a finished build

These run offline on a build folder and write new folders only. The exact
Sampler (`docs/logic-sampler-laws.md`) plays the notes, before any effect.

- `renders.py BUILD OUT` writes the mix, each part, the mix without each part, silence and the score without notes,
  with `record.json`: frames, format, bar bounds, digests of score and instruments.
- `edits.py BUILD request.json OUT` makes a revision with changed notes or another instrument for a part. A request
  names one note by region, bar, beat and pitch and gives the wanted values, so making it twice changes nothing the
  second time. It then renders both revisions and fails when anything but the named notes sounds different. It also
  prints the same edits for `offline_edit` on the project file.
- `project_edits.py SONG.logicx request.json NEW.logicx` makes the same kind of request to an existing Logic project,
  through `offline_edit` of the server named in `LPM_SERVER`. It writes a copy, checks that every other note,
  controller, marker, tempo and channel is unchanged, and writes nothing when the project already holds the request.
- `improve.py BUILD SONG OUT [--visits N]` corrects notes bar by bar, worst bar first: pitch, missing and extra
  notes, time, length, force. A second start goes on where the first stopped. The report says `matched` or
  `fidelity_unmet`, with every bar and part that is not right, and never publishes. Its MIDI folder is input for
  `run.py`. `corrected()` and `live_improved.py` put one version into Logic, `follow()` compares Logic's score with
  the offline one; the bars were corrected against their own stems, so neither is held-out evidence. Only `accept()`, given two equal Logic runs that passed, makes a version the current one.
- `live_revisions.py BUILD EDITED OUT` checks a build and its revision in Logic, with a restart of Logic between.
  `live_project_edits.py` does the same for edits of an existing project.

## The parts

| Part | Guide |
| --- | --- |
| Reading the reference WAVs | [score-inputs.md](score-inputs.md) |
| Aligning the exported MIDI with them | [editable-score.md](editable-score.md) |
| Estimating a score from audio | [score-rebuild.md](score-rebuild.md) |
| Sampler voices | [score-voices.md](score-voices.md) |
| Checking a copy of a Logic project | [score-project.md](score-project.md) |
| Bounces | [score-bounces.md](score-bounces.md) |
| Comparing a render with the reference | [score-measure.md](score-measure.md) |
| The live check | [score-live.md](score-live.md) |

## Live lane

Live stages run through `$LPM_COORD_DIR/logic-run.sh <lane> <priority> -- <command…>`, a local wrapper that holds
`logic.lock` while the command runs and writes `<pid> <lane> <priority>` to `logic.lock.owner`. The pipeline uses
lane `lane-1749` and passes it to the front end through `LPM_LOGIC_LANE` (the front end's default lane is
`score-rebuild`). Refusals that are not failures (lane busy, host busy, user input) are retried every 120 s for up to
2 hours.

## Maintenance

- `freeze.py out.json` writes the sha256 of every file the pipeline executes plus its constants.
- `sync.py --pipeline DIR --scorer DIR --norms DIR` diffs this folder against the working copy it was developed in
  (`--write` updates it). Each file is the source with a fixed list of path substitutions; a substitution that no
  longer matches is reported.
- Tests: `python -m unittest Scripts.test_song_rebuild_pipeline Scripts.test_song_rebuild_edits Scripts.test_song_rebuild_improve` (Python 3.10+, `score_rebuild/requirements.txt`).
