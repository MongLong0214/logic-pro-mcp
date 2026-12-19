# UI flow registry

`docs/ui-flows.json` holds one record per Logic control we drive: how to find it, which paths can
drive it and in what order, what to read back, and which of those paths were measured. The Swift
product and the Python pipeline are meant to read the same records (#1921). Structure:
`docs/ui-flows.schema.json`. Evidence: `docs/ui-flows-evidence.jsonl`.

## A flow

| Field | Meaning |
| --- | --- |
| `find` | `scope` (a window or a region of one, from `scopes`) plus `steps` or a `menu` path. A step names a role and a label **key**, an `AXIdentifier`, a `name` parameter or an `index`. Labels are never spelled in a flow. |
| `paths` | Ordered. Kinds: `osc`, `mcu`, `midi_key_command`, `key_command`, `core_midi`, `applescript`, `scripter`, `ax_set_value`, `ax_action`, and `ax_handler` (a Swift handler nobody has split into the two AX kinds yet). Each has `status` (`measured_ok`, `measured_fail`, `unmeasured`) and, when measured, an `evidence` id. |
| `fallback` | A coordinate click, or `null`. It runs last and only with the control fully visible and the hit test returning Logic and this control. |
| `readback` | An attribute and its expected value (a literal, a parameter, or a label key), or whether a scope is present. `null` means a path can be sent but not judged. |
| `preconditions` | `frontmost`, `document_open`. The window state is the flow's scope: it must resolve to exactly one window. |
| `atlas_selector` | The `SelectorID` that finds the same control in Swift, when one exists. |

A label key resolves in `docs/locale/ui-labels.json` (all ten locales). A label the policy does not
have yet sits in `pending_labels` with the locale it was seen in; `registry check` fails once the
same key appears in `ui-labels.json`, so the pending copy gets deleted.

## The executor contract

`Scripts/ui_flows/executor.py` is the reference: `run(registry, flow_id, params, backend)` returns a
`Result` (`outcome`, the path that worked, every attempt, frames). A Swift executor follows the same
steps, which are listed at the top of that file. The ones that matter most:

- Windows are `AXWindows` minus help tags. Frontmost is read from the app, so zero windows is a state.
- A control already at the expected value returns `already` and nothing is sent.
- Each path acts once and is read back. The value is read again before the next path acts.
- Before any AX or click interaction the control is made fully visible inside every enclosing scroll
  area, its window and the screen: `AXScrollToVisible`, else the scroll bars on both axes, re-resolving
  after each move. Fitting the window to the screen is tried only when scrolling cannot help. If the
  control still cannot be shown the outcome is `not_visible` with the frames, and nothing is sent.
- Paths that need no window (`mcu`, `osc`, MIDI) skip the visibility step. `key_command` is skipped
  when Logic is not frontmost.

A backend implements `Scripts/ui_flows/backend.py`. `tree.py` is the in-memory one used by the tests
and for recorded snapshots.

## Add a control

1. Add the flow to `docs/ui-flows.json`: `find`, `paths` in the order you want them tried (all
   `unmeasured`), `readback`, and `fallback` if a click is acceptable.
2. If its label is not in `ui-labels.json`, add it to `AXLocalePolicy.swift` and run
   `Scripts/locale_labels.py --write`. Until then, put it in `pending_labels`.
3. A new role, attribute or action name goes in `ax_vocabulary`.
4. `python3 -m Scripts.ui_flows.registry check`.

A new row in `RoutingTable.swift` needs a flow of the same name with the same channel order:
`python3 -m Scripts.ui_flows.registry sync-routes` adds the stub.

## Measure it

```
python3 -m Scripts.ui_flows.measure --dry-run --flows track.set_mute --params params.json
python3 -m Scripts.ui_flows.measure --backend <module:factory> --params params.json \
    --logic-version 13.0 --logic-build 7801 --locale ko-KR --write
```

`params.json` maps a flow to `{"params": {...}, "cycle": {"value": [1, 0]}}`. Per flow the tool
records the control's AX action names and whether `AXValue` is settable, drives each path alone with
readback, and restores the first value it saw. `--write` appends the records to the evidence file and
sets each path's `status` and `evidence`. The dry run prints what would be driven and why a flow would
be skipped; it needs no Logic. The live backend (an AX bridge implementing `Backend`) is not written
yet.

## After a Logic update

1. Bump `AXLocalePolicy.currentLogicVersion`/`Build`, regenerate `ui-labels.json`, keep the old copy.
2. Recrawl. `python3 -m Scripts.ui_flows.worklist --crawl-plan` lists one capture per scope
   (`LogicProMCP --ax-snapshot --ax-snapshot-scope … --ax-snapshot-locale … --ax-snapshot-version …`,
   saved as `Tests/Fixtures/AX/logic-<version>-desktop-<lang>-<scope>.json`) and names the scopes that
   cannot be captured yet.
3. `python3 -m Scripts.ui_flows.worklist --old <old captures> --new <new captures> --old-labels <old ui-labels.json>`.
   `remeasure` lists flows whose control moved, changed, appeared, went missing or was relabelled.
   `uncovered` lists flows no capture pair looked at; they are not stable. In Swift,
   `FlowWorklist.remeasure(after: AtlasDiff.between(...), in:)` gives the same list for the adopted
   selectors.
4. Run `measure` with `--flows` set to both lists, `--write`, commit.

## What keeps it honest

`Scripts/test_ui_flows_*.py` run in CI (`canon-locales`): schema and references; every routed UI
operation has a flow in the routing table's channel order; no label or AX name in
`Sources/LogicProMCP/Channels` or the pipeline's UI modules that the registry and `ui-labels.json`
do not know; no duplicate method names; the executor against a fake AX tree.

## Migration (each step ships alone)

1. Move `pending_labels` into `AXLocalePolicy` with all locales; the pending list empties.
2. Write the live `Backend` over the pipeline's AX bridge and run `measure` on the pipeline flows.
3. Pipeline, read side: `logic.py` takes label spellings from the registry (`Registry.variants`).
   After it the UI modules hold no label literal.
4. Pipeline, write side: replace `UI.press/set/click/popup/menu` call sites with `executor.run`, one
   flow group at a time (settings, focus/mute/cycle, panels, bounce, plug-ins). Delete `fit_window`,
   `inside` and `reveal` when the last caller is gone.
5. Swift, read side: `ChannelRouter` takes its channel order from the registry; `RoutingTable.swift`
   becomes generated, and the order test becomes a generation check.
6. Swift, write side: split `ax_handler` paths into `ax_set_value`/`ax_action` handler by handler,
   starting with the eight adopted selectors, behind a Swift executor that passes the same fake-tree cases.
7. Extend `--ax-snapshot` to non-main windows and set `snapshot_scope` on the remaining scopes until
   `uncovered` is empty.
