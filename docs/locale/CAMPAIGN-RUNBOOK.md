# Locale campaign runbook (one page)

Goal: re-read Logic's UI labels in ONE language and commit the result. One command does all of it.

## Before you start (30 seconds)
1. You are in the repository worktree and `git status` prints nothing (clean). If not, stop and say so.
2. You are in the tmux window that owns Logic (`tmux -L logic-aqua`, window `gate:0`). Logic needs that
   session's Accessibility permission. If you are not in it, send the command there with
   `tmux -L logic-aqua send-keys -t gate:0 '<command>' Enter`.
3. Use the coordinator's absolute `LPM_LIVE_LOCK` path, shared with live verification. A missing path
   or another holder blocks the run. Leave other projects closed. A switch refuses to quit Logic when
   it cannot identify the open document as the campaign fixture.

## The command
```
Scripts/observations/locale-campaign.sh ko-KR --navigate
```
`--navigate` is part of the command: after the menu-bar and window census it opens each surface the plan
names, reads it and puts it back. Leave it out only when the owner says so.
Replace `ko-KR` with one of `en-US ko-KR ja-JP de-DE es-ES fr-FR it-IT pt-BR zh-CN zh-TW`.
Superseded evidence of the same locale, kind and build is pruned and re-pointed by the script itself.
A variant the apply adds to the Swift is classified by the script itself too (`--reclassify`, then the canon
build and `locale_labels.py --write`, in `docs/canon/README.md`'s order); never classify one by hand.
Add `--no-push` to commit without pushing. It takes about 10 minutes. It switches Logic's language,
relaunches Logic on the test project, reads the screen, updates the label ledger, runs every check,
commits and pushes. It never clicks a dialog.

## Reading the answer
The LAST LINE is the answer. Read only that line.

| last line starts with | meaning | you do |
|---|---|---|
| `RESULT: PASS {` | checks passed with no held readings or coverage gaps | check `mode` and `pushed` |
| `RESULT: HOLD {` | readings were held, coverage has gaps, or Logic was busy and nothing ran | copy the line to the report and retry later if Logic was busy |
| `RESULT: FAIL {` | a step failed and the campaign stopped | copy the line and read `failed_step` and `reason` |

Only `live-navigation` can count towards a drift campaign. The agent checks the gate's exit status,
the version and build of the running app, the commit and the observation records before counting a PASS.
Every step in `nav-plan.json` must supply its own rows and leave the window set and the project unchanged.
A missed step appears in `navigation_gaps` and keeps the valid readings as HOLD. The agent checks
the final branch's holds and cell bindings again before publication. It runs Korean last.
The result separates live readings (`cells.current`) from labels supported by Apple's data
(`cells.derived`). With `--no-push` the commit stays local. A dry run only prints the plan.

For a HOLD, check `docs/locale/holds.json` for readings the script declined to apply.
Coverage gaps appear separately in `cells` under `superseded`, `unknown_version`, `unverified`
and `unmeasured`. Leave the evidence intact.

## If it fails
Before a commit, a FAIL restores every tracked file the script changed and removes every untracked file it
wrote. A failed preflight leaves the commit local for inspection. A failed `clean` check leaves existing
work intact. Do not run `git checkout` or `git clean` yourself.

| `failed_step` | usual cause | what to do |
|---|---|---|
| `precheck` | a system dialog or a file crawler is running | wait a minute, run again; never click a system dialog |
| `clean` | uncommitted files in the tree | tell the owner; do not commit or discard them |
| `switch` (exit 4) | Logic would not quit (a dialog is open) | tell the owner; do not click it yourself |
| `census` | wrong language came up, or Logic has no window | run again once; if it repeats, report the line |
| `checks` | a repository check failed | report the line and the first failing check; do not edit the ledger |
| `preflight` / `push` | the public-surface preflight or git refused | report the line; the commit is local only |

## Rules that never change
- Every job that drives Logic (`nav-census.py`, `label-census.py run`, `locale-switch.sh` and the campaign)
  takes the live-run lock and refuses while another holds it. Never work around a refusal.
- One locale at a time. Never run two campaigns, and never touch Logic while one runs.
- Never edit `docs/locale/ui-labels.json`, `docs/locale/holds.json` or anything under `docs/observations/`
  by hand. They are written by the tool.
- Never pass `--no-verify` and never skip a hook.
- When all ten are done, put Logic back in Korean: `Scripts/observations/locale-switch.sh ko-KR`.

## When Logic itself is updated

Declare the release, then close the gap one locale at a time. In order:

```
# 0. what changed, and what installing it costs
python3 Scripts/logic-build-drift.py

# 1. declare it: edit currentLogicVersion / currentLogicBuild in AXLocalePolicy.swift (the only place)
python3 Scripts/locale_labels.py --write          # reclassifies every older reading
python3 Scripts/locale_labels.py --report         # per-locale: current / superseded / derived / ...
python3 Scripts/check-observation-ratchets.py --rebaseline "Logic <v> (<b>) declared"   # review the diff

# 2. per locale, en-US FIRST (it is the base the others are aligned against).
#    Switch Logic's UI language yourself and relaunch it on the disposable fixture, as
#    Scripts/observations/locale-campaign.sh does; the census never switches, quits or presses anything.
python3 Scripts/observations/label-census.py plan <LOCALE>                # what can and cannot be read
python3 Scripts/observations/label-census.py run <LOCALE> --write         # file records naming version+build
python3 Scripts/observations/locale-regenerate.py <LOCALE>                # the diff; writes nothing
python3 Scripts/observations/locale-regenerate.py <LOCALE> --apply [--accept-changed LABEL ...] [--accept-new LABEL ...]

# 3. the ceiling follows the work; then the same checks CI runs
python3 Scripts/check-observation-ratchets.py --rebaseline "<locale> re-read on <v>"
python3 Scripts/locale_labels.py --check
python3 Scripts/check-locale-labels-json.py
python3 Scripts/check-observation-ratchets.py
python3 Scripts/check-observation-records.py

# 3b. which rows of the command table need a live run in which language: one English run of a debug build, then
#     offline. Written to pairs.json.live.json; what stays open and why to pairs.json.open.json.
LPM_LANGUAGE_TRACE=/abs/trace.jsonl python3 Scripts/livekit/recipe_runner.py --binary <debug LogicProMCP> --out <dir>
python3 Scripts/language_pairs.py /abs/trace.jsonl /abs/pairs.json
LPM_LANGUAGE_PAIRS=/abs/pairs.json swift test --filter LanguageLockstepTests

# 4. the derived cells rest on the canon, which is pinned to ITS Logic; re-ingest when you can
python3 Scripts/logic_canon.py build      # needs the new Logic installed
```

`locale-regenerate.py` refuses a record with no version or build, or on any release but the declared one.
A reading whose text changed is shown as `- old / + new` and written only for a label named with
`--accept-changed`; a variant read before and not found now is `UNCONFIRMED` and left on its old release;
a new string aligned from en-US is Swift-bound only with `--accept-new`. A label whose element needs a
sheet, dialog, popup or window (`label-census.py plan` lists them with the reason) has to be read by its
own record; the census does not open anything to reach it.
