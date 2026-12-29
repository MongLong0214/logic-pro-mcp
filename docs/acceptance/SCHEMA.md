# Acceptance documents — `lpm-acceptance/1`

An acceptance document holds the rows that decide whether one issue is done. They are written
before the code and never by the implementer. The fixed verifier in `Scripts/verify/`
reads one and is the only place a verdict is computed.

- Shape: `Scripts/verify/acceptance_schema.json`.
- Every rule that relates fields to one another: `Scripts/verify/engine.py` `validate_spec`.

This file explains both. Where it and the code disagree, the code is what runs.

```
python3 Scripts/verify/verify.py check-spec docs/acceptance/<issue>.json   # admissible?
python3 Scripts/verify/verify.py recheck <evidence.json> [--spec <doc>]    # recompute every verdict
python3 Scripts/verify/verify.py record <evidence.json> --out docs/observations   # refused, exit 2: `run --record` produces records
python3 Scripts/verify/verify.py self-test                                 # fixtures + mutants
python3 Scripts/verify/verify.py run docs/acceptance/<issue>.json --head <40-hex> --out <evidence.json> [--locales ko,de] [--record docs/observations]
python3 Scripts/verify/verify.py batch --queue <queue.json> --out-dir <dir> [--record docs/observations]
```

`verify.py run` and `verify.py batch` drive the live lifecycle (P0b-2): they build `head` from a
clean detached checkout, hold the live lock, switch each locale, gate the fixture before each row
(resetting it once when the gate misses), run every row, and restore Korean. `batch` runs a queue
(`lpm-queue/1`) of specs and heads with one switch per locale. They are the only commands that can
certify clean or write a record.

## Exit codes

| exit | word | check-spec | recheck |
|---|---|---|---|
| 0 | clean | admissible, and every quote is verbatim in its source | never. Evidence read from a file cannot attest to how it was made (below); only `verify.py run` certifies clean |
| 1 | failed | — | a row FAILS, or a stored verdict differs from the recomputed one |
| 2 | refused | shape, a refusal rule, a key given twice in one object, or a quote that is not in its source | the evidence is malformed (an observation entry included, or a key given twice in one object), its `spec_sha256` is not the digest of its spec, `--spec` names a different document, or a run's locale reading names another locale |
| 3 | incomplete | a source could not be fetched, so its quote is unchecked | the best a file can reach. Also: a row is UNREADABLE, a required locale was not run or carries no readable locale reading, the binary is `unbound`, or this host disagrees with the binary block |

`record` of a file is refused with exit 2 (below). Records are written only by `run --record` and
`batch --record`, from the evidence they produced.

A failure outranks incompleteness: evidence with one FAIL and nine missing locales exits 1.

The exit code is the verdict even when the reader stops reading early (`verify.py recheck x | head -1`):
once the pipe is closed, the rest of the output goes to `/dev/null` and the command exits with the
code it computed, not with Python's 120 or a traceback.

Every spec and evidence document is parsed refusing a key given twice in one object. JSON keeps
the last of two equal keys silently, so a document could say `"locales": "all"` to a reader of its
text and something else to the engine. Such a document is refused (exit 2), naming the key. A raw
reading with a key given twice is UNREADABLE, for the same reason.

The same parse refuses `NaN`, `Infinity` and `-Infinity`. They are not JSON, but Python's `json`
reads them as numbers, and a NaN equals nothing, itself included: a reading of NaN would pass
`changed`, `ne` and `not_in` without being a reading at all. It refuses a number that overflows a
float, such as `1e999` or `-1e999`, the same way: those are JSON, but Python's `json` reads them as
infinity. A document that holds any of these is refused (exit 2), and a raw reading that holds one
is UNREADABLE. A large finite number such as `1e308` is read. The writer refuses NaN and infinity
too.

### Only `run` certifies clean

Every field of an evidence document on disk is written by whoever wrote the file: `binary_path`,
`binary_sha256`, `head`, each `locale_reading` and every observation. Checking that they agree with
each other, or with the host, does not show that the verifier produced them. So:

- `recheck` recomputes every verdict. It can FAIL, REFUSE, or report incomplete. It never reports
  clean: its provenance is `unattested`, with the reason "evidence read from a file cannot attest
  to its own build, locale or observations; only `verify.py run` attests, in the process that
  produced it (P0b-2)".
- Clean needs an in-process attestation (`engine.Attestation`). It holds the binary's sha256 as the
  builder measured it, the head the verifier checked out itself, the locale reading the runner took
  for each locale, and the sha256 of the evidence's canonical bytes when the runner produced them.
  The engine grants clean only when every one of these equals the document it judges.
- Nothing builds an attestation from JSON or from a file. `verify.py run` and `verify.py batch`
  (P0b-2) build one in the process that ran the rows; the self-test builds its own in process.
- A worker cannot hand the verifier a verdict. This is the design, not a gap in it.

The trust boundary, in plain words:

- **Clean is honoured only from `verify.py run` invoked by the gate itself.** A verdict printed by
  any other process is not evidence, including one from a script that imports the engine and calls
  `judge` with an attestation it built.
- **An attestation is a value of the running verifier, not a document.** It exists only inside the
  process that measured what it holds; there is no file form of it to check.
- **Forging one requires editing code the verifier runs, which review and CI guard.** The self-test
  check `attestation-built-only-in-process` parses every tracked `.py` file of the repository
  (`git ls-files '*.py'`) and fails when anything outside the in-process sites names `Attestation`.
  Inside `Scripts/verify/` it also refuses the routes that build one without naming it (unpickling,
  importlib, `__new__`, a dataclass copy). Code that hides a construction elsewhere is the insider
  class (#816), which this design leaves to review. Runtime secrets or signatures inside one Python
  process would protect nothing against code in that process, so there are none.

## The document

```json
{
 "format": "lpm-acceptance/1",
 "issue": 1020,
 "surface": "system.midi",
 "sources": [{"doc": "issue:1020", "sha": null, "quote": "A toggle must not be presented as a set."}],
 "fixture": {"id": "lpm-locale-campaign-19", "note": "what the project holds and how the server is started"},
 "locales": "all",
 "rows": [ ... ]
}
```

| field | meaning |
|---|---|
| `format` | exactly `lpm-acceptance/1` |
| `issue` | the GitHub issue these rows decide |
| `surface` | a surface id of `docs/observations/SURFACES.md`, carried into generated records |
| `sources` | where the criteria come from, one quote each (below) |
| `fixture` | `id` names a fixture declared in `Scripts/verify/setups.py`, the project state P0b opens or resets to (an undeclared id is refused); `note` says what that state is |
| `locales` | `"all"`, meaning the ten of `Scripts/logic_canon.py` `EXPECTED_LOCALES`, or `{"subset": [...], "reason": "..."}` |
| `rows` | at least one row |

### Sources

`{"doc", "sha", "quote"}`. `quote` has at least 20 characters. `check-spec` fetches the source and
requires the quote to appear in it byte for byte:

- `"doc": "issue:<n>"` with `"sha": null` is read from GitHub with `gh issue view <n> --json body`.
- `"doc": "docs/adr/ADR-<nnn>-....md"` or `"doc": "docs/prd/<name>.md"`, a design record from before 3.24.0 that is read from the history, with `sha` naming the
  40-hex commit it is quoted at, is read with `git show <sha>:<doc>`. The repository squash-merges,
  so pin a commit on `main`; a branch commit disappears when the branch is deleted.

Nothing else is a criterion source. `docs/acceptance/**`, `docs/observations/**`, `Sources/**`,
`Tests/**` and every other path are refused, whatever they say: a criterion comes from an ADR, a
PRD or an issue, never from the rows that judge it, an earlier observation, a test or the product
(ADR-027 D1, D3). Text anywhere in the document that points into product source
(`Sources/`, `AXLocalePolicy`, `AXLocaleValues`) is refused as well.

### Locales

`"all"` is the default scope. A subset needs a non-blank `reason`, and every code in it must be
one of the ten.

## Rows

```json
{
 "id": "arm-unarmed-sets",
 "criterion": 0,
 "steps": [
  {"as": "pre", "probe": {"name": "track_armed", "args": {"index": 0}}},
  {"as": "reply", "call": {"tool": "logic_tracks", "command": "arm", "params": {"index": 0, "enabled": true}}},
  {"as": "post", "probe": {"name": "track_armed", "args": {"index": 0}}}
 ],
 "operation": "reply",
 "expect": [
  {"path": "reply.state", "op": "eq", "value": "A"},
  {"path": "post.armed", "op": "eq", "value": true},
  {"path": "post.armed", "op": "changed", "ref": {"obs": "pre.armed"}}
 ],
 "counterexample": [{"observation": "pre", "replaces": "post", "must_fail": [1, 2]}],
 "restore": [
  {"as": "undo", "call": {"tool": "logic_tracks", "command": "arm", "params": {"index": 0, "enabled": false}}},
  {"as": "restored", "probe": {"name": "track_armed", "args": {"index": 0}}}
 ],
 "restore_expect": [{"path": "restored.armed", "op": "eq", "ref": {"obs": "pre.armed"}}],
 "restore_counterexample": [{"observation": "post", "replaces": "restored", "must_fail": [0]}],
 "independence": ["pre", "post"]
}
```

| field | meaning |
|---|---|
| `id` | unique in the document, `[a-z0-9-]` |
| `criterion` | index into `sources`: the quote this row decides |
| `steps` | what the runner does, in order; each binds its reading to the name in `as` |
| `operation` | the name of the `call` step this row judges; order is measured from it |
| `expect` | expectations over the bound readings; the row PASSES only if every one PASSES. Each is an effect, or an invariant with `"invariant": true` (below) |
| `counterexample` | substitutions that must make named expectations FAIL (below) |
| `restore` | steps that return the fixture to its as-found state (may be empty) |
| `restore_expect` | expectations that prove it was returned; they read only steps after the last call in `restore`, and are empty when `restore` has no call (below) |
| `restore_counterexample` | no-op-restore substitutions that must make named restore expectations FAIL; empty only when `restore_expect` is empty (below) |
| `independence` | the names whose readings do not come from the operation's own reply |

### Steps

Exactly one of:

| step | the reading bound to `as` |
|---|---|
| `{"call": {"tool": "logic_*", "command", "params"}}` | the `tools/call` reply, as the exact JSON text received |
| `{"read": {"uri": "logic://..."}}` | the `resources/read` contents, as the exact JSON text received |
| `{"probe": {"name", "args"}}` | a registered probe's result (`Scripts/verify/probes.py`); unknown names and wrong argument types are refused |
| `{"wait": {"probe", "until": {"path", "op", "value"}, "timeout_ms", "interval_ms"}}` | the probe's last reading, polled until the condition holds or the bounded time runs out (at most 60000 ms) |

A wait condition takes a constant, so `changed`, `unchanged` and `matches_canon` are refused there,
and an `interval_ms` above `timeout_ms` is refused because it would read once and call that waiting.

An operation whose target is an opaque, session-issued string may take that string from one earlier
setup call in the same row. Put this exact object in the operation's top-level `target_ref`
parameter:

```json
{"target_ref": {"$observation": "inventory.plugins[plugin_id=\"logic.stock.effect.compressor\"].plugin_insert_ref"}}
```

The source root must be a `call` bound before the named operation. The runner parses the source's
stored raw JSON with the same duplicate-key and path rules as the judge, requires the selected value
to be a non-empty string, and refuses before sending the operation when the observation or path is unreadable.
The reserved key is not admitted on ordinary setup calls, post-operation calls, probes, reads,
waits or arbitrary nested parameter values. It is also refused on request-semantics parameters such as
`param` and `mode`. This is target transport only: a setup reply remains ineligible as an independent
expected value or effect proof.

The approved session-repair chain has one additional exact allowlist because each public call
issues the opaque strings needed by the next call. `logic_project.plan_session_repair` may bind
only `snapshot_id`, `policy.project_ref`, and the one declared target's
`policy.targets[0].track_ref` from a prior call; `logic_project.apply_session_repair` may bind only
`plan_id` and `digest`. Those exact leaves may also bind a fresh inspect-plan-apply chain inside
`restore`, where every source must still be an earlier call in the same row. Each leaf uses the
same exact `$observation` object, resolves only a non-empty string from an earlier call reply, and
is sent as an ordinary string. All request semantics, including `policy.presentation`, output and
Send intent, remain literal in the acceptance document. No probe, future reading, arbitrary nested
leaf, whole reply or generic restore `target_ref` may steer these calls.

### Paths

A path is a small JSONPath subset. Its first segment is a bound name, and the rest walk into that
reading:

```
reply.state                  key `state`
post.data[0]                 element 0 of the list under `data`
post.data[id=15].isArmed     the ONE element of `data` whose `id` is 15, then its `isArmed`
census.rows[name="Audio 1"]  selector values are JSON scalars, or a bare word read as a string
```

Keys match `[A-Za-z0-9_$-]+`. A key containing `.`, `[`, `]` or `=` cannot be addressed, and the
parser refuses such a path rather than guessing. A path whose root no step binds is refused.

### Outcomes

Every check has one of three outcomes:

- **PASS**: the reading exists and satisfies the operator.
- **FAIL**: the reading exists and does not.
- **UNREADABLE**: the reading does not exist. That covers a missing key, an index past the end, a
  selector matching zero or several elements, an observation the runner could not take, and an
  observation whose stored bytes differ from its recorded `raw_bytes`.

A missing path is never FAIL and never PASS. A reading of the wrong type for its operator is FAIL.

### Operators (closed set)

| op | operand | PASS when |
|---|---|---|
| `eq`, `ne` | `value` or `ref.obs` | strict JSON (in)equality: `true` is not `1`, lists compare in order |
| `in`, `not_in` | a list `value`, or `ref.obs` | the reading is / is not an element |
| `subset`, `superset` | a list `value`, or `ref.obs` | as sets of JSON values |
| `count_eq`, `count_ge` | a non-negative integer `value`, or `ref.obs` | the reading is a list of that length / at least that length |
| `changed`, `unchanged` | `ref.obs` only | the reading differs from / equals another observation |
| `is_null`, `not_null` | none | the path exists and holds / does not hold `null` |
| `matches_canon` | `ref.canon` + `ref.locale` + `ref.quote` only | the reading's canon digest equals the pinned digest of that canon row |

`changed`/`unchanged` compute what `ne`/`eq` compute, apart from the absence rules below. They are
separate names so that a row meaning "this moved relative to the pre-state" cannot be written
against a constant by mistake.

`changed` PASSES on any difference, noise included: an indicator that blinks, a second reading a
character apart. On its own it cannot say that the operation did what the row claims. A `changed`
check is refused unless another check in the same list (`expect` or `restore_expect`) pins the same
path. The pin states what the reading became, and three checks do: `eq` a constant, `in` a listed
set of constants (a `value` list), and `matches_canon` a canon row. Nothing weaker pins. `ne`,
`not_in`, `subset`, `superset`, `count_eq`, `count_ge`, `is_null`, `not_null`, `changed` and
`unchanged` do not, and neither does an `eq` or `in` against another observation (`ref.obs`).
`ne "before"` passes on the same noise `changed` does.

`changed`, `ne` and `not_in` PASS on a difference, and null differs from every reading, so a null
would satisfy them by absence. Under these three a null anywhere in either value, at any depth
(`[null]`, `{"armed": null}`), is UNREADABLE, never PASS. So is a key that one value has and the
other lacks at the same place (for `not_in`, the reading against each element of the list): a
missing key is absence too. Objects are compared key by key and lists index by index; a list element
on one side only is a difference, since a list's length is part of what was read.

`unchanged` PASSES when the two readings are equal, and two nulls are equal. When they are equal and
hold a null, at any depth, it is UNREADABLE: two absences agree without showing that nothing
changed. With a null on one side only it FAILS. The other positive operators fail a null except
against a null operand (`eq` with a null on the other side, `in` a list that holds null) and under
`is_null`.

`matches_canon` references are `logic-canon://strings/<source>/<locale>/<key>#value` with
`"locale": "$locale"` (the run's locale) or one fixed code, and a `quote`: the value the ref text's
own locale pins, checked by `check-spec` against the canon digest. Put `"quote": "..."` on a line of
its own, which is what `check-canon-citations` reads as the citation's value. They are resolved offline against
`docs/canon/index/`, and a row that is not pinned in that locale is UNREADABLE. A value citation
(one with no key) is refused: it says Apple ships the string somewhere, not that this element
shows it. A document gives the pinned locale in the ref text (for example `en`) so
that `check-canon-citations` can resolve it.

### Independence and counterexamples

These are the D4 rules: every row proves, in the same run, that its checks can fail, and that
what it credits to the operation was read after the operation ran.

- `independence` names steps of the row that are not calls. A call's reply is the operation
  reporting on itself, so naming one is refused.
- `operation` names a `call` step. Steps run in the order written, so "before" and "after" are
  positions in `steps` relative to it.
- No call follows the operation in `steps`. A reading taken after a second call cannot be credited
  to the first; calls that put the fixture back belong in `restore`.
- An expectation READS the step its `path` names and, when it has one, the step its `ref.obs`
  names. A `ref.obs` that reads the same step as the path is refused: it compares a reading with
  itself, and a substitution replaces both sides.
- An **invariant** (`"invariant": true`) is a precondition and nothing else ("nothing is armed
  before the operation"). Every step it reads is bound BEFORE the operation. An invariant that
  reads the operation's step or any later step is refused: a reading after the operation is a
  claim about the operation, and so is an effect. An invariant must PASS, is never credited as
  proof, and may not be listed in `must_fail`.
- Every other expectation is an **effect**.
  - Its path may not name a step bound before the operation.
  - Its `ref.obs`, when it has one, names a step bound BEFORE the operation that is not a call:
    the baseline. A claim about the operation is compared with the state before it. A reply (the
    operation's own or a setup call's) or a reading taken after the operation is not an
    independent expected value, so a `ref.obs` to one is refused.
  - An effect that reads any step bound after the operation is listed in some counterexample's
    `must_fail`. No flag exempts one.
  - That includes preservation claims ("the other tracks are unchanged", "the upper row is
    unchanged"). Their witness is a reading taken before the operation that differs from the
    preserved one, so the claim FAILS under substitution. If the fixture has no such reading, the
    spec adds a probe step that takes one.
- A claim about the operation is measured against the state JUST BEFORE it, after every call that
  precedes it; a setup call may be what produced the claimed state.
  - An effect compared with a pre-operation reading (`ref.obs`) names one bound after the last
    call before the operation.
  - An effect compared with a fixed value, or with another post-operation reading, is listed by at
    least one counterexample whose witness is bound after that call.
  - A preservation claim already compares with the reading just before the operation, so its
    witness may be any earlier reading that differs.
- Each `counterexample` names an `observation` bound BEFORE the operation and a step it
  `replaces`, and lists `must_fail` indices into `expect`.
  - The observation is the same kind of reading as the step it replaces: the same probe and args,
    the same resource, or the same tool and command. A witness of another kind fails a check only
    because it is another kind of value.
  - Each listed expectation reads the replaced step; otherwise substituting could not change it.
  - A listed expectation whose `ref.obs` reads the counterexample's own observation is refused.
    With that observation in place of the replaced step, both sides of the check read the same
    reading, so it FAILS whatever was observed and shows nothing about the check.
  - The engine judges those expectations again with the replaced reading swapped for the other
    one. Each must then FAIL. If one PASSES, the row FAILS with `counterexample_accepted`: the
    check cannot tell the two states apart. If one is UNREADABLE, the row is UNREADABLE.
- A row needs at least one effect over an independent step bound after the operation, listed in
  `must_fail`. Otherwise the only falsifiable checks read the operation's own reply or a state
  read before it acted, and the row is refused as self-report.
- Use a pre-state reading as the counterexample of a post-state expectation. It is what the
  reading would be if the operation did nothing.
  - When the expectation itself compares with the pre-state (`changed`, `unchanged` or `ne`, with
    a `ref.obs` to it), the witness must be a different, earlier reading of the same kind. The
    pre-state reading in place of the post-state one compares the baseline with itself.
  - If the fixture has no such reading, the row adds a probe step that takes one. Or, when the
    states are known values, it states the pre-state as an invariant (`pre.armed eq false`) and
    the post-state against a fixed value (`post.armed eq true`), which says the same and whose
    witness is the pre-state reading.

### Restore

A restore check (`restore_expect`) reads only what a restore produced.

- Every step it reads is bound AFTER the last call in `restore`: the restoring action. A call is a
  step with `call`, the same test the order rules use for the operation and the calls before it.
- A probe in `restore` before that call, the call's own reply, and every step of `steps` from the
  operation on are refused. A reading taken after the operation and before a restore is a claim
  about the operation, so it belongs in `expect`, with a counterexample. A reading between two
  calls in `restore` is refused as well: the later call can undo what it read (an undo, the
  reading, then a redo).
- Its path may not name a step bound before the operation either. Its `ref.obs` may: that is the
  as-found state the restore is compared with, the point of a restore check.
- No restore check reads a call's reply, in `steps` or in `restore`, in its path or its `ref.obs`.
  A reply is what a call says it did, not the state it left.
- A `restore` with no call restored nothing, so its `restore_expect` is empty (`[]`).
- A `restore` with a call has at least one restore check. A write is credited only when its
  restore is verified (#984).
- A row with restore checks has at least one `restore_counterexample`. Its `observation` is a
  non-call reading bound after the operation and before restoration; its `replaces` is the same
  kind of reading bound after the final restoring call. Each `must_fail` index names a
  `restore_expect` whose path reads `replaces`.
- The engine substitutes the post-operation observation for the post-restore reading and judges
  each named check again. Each must FAIL. If one PASSES, the row FAILS with
  `restore_counterexample_accepted`: the check would give the restoring call credit if it changed
  nothing. If one is UNREADABLE, the row is UNREADABLE.
- A listed restore check may not compare with the counterexample's own observation. The two sides
  would then become the same reading under substitution and manufacture a failure. Other restore
  checks may retain complete-state or no-collateral-damage assertions; at least one named check
  must distinguish the state before restoration from the state after it.

`restore_expect` is judged like `expect`. If one FAILS, the row FAILS with `restore_failed`: the
fixture was left changed, and the next row's as-found state is not the one it assumes.

## Evidence — `lpm-evidence/1`

`Scripts/verify/evidence_doc.py` holds the full field list. In short:

- `spec` and `spec_sha256`: the document judged and the digest of its canonical JSON.
- `binary`: `{binary_path, binary_sha256, head, binding, note}`, the names
  `Scripts/verify/live/binary.py` returns.
  - `binding` is `built-by-verifier` only when the verifier built the binary from a clean detached
    checkout of `head` and measured its digest (P0b).
  - Anything else is `unbound`, and unbound evidence is never clean: its best exit is 3.
  - The host checks are consistency checks only. The engine checks, on the host judging, that
    `binary_path` is a file, that it re-hashes to `binary_sha256`, and that `head` is a commit of
    this repository (`git cat-file -e <head>^{commit}`). A disagreement makes provenance
    `unverified`, with the reason, and counts against the evidence. Agreement never grants
    `measured`: any file on the host has a real digest, and any commit is a commit. Only the
    in-process attestation grants it (above).
- `runs.<locale>`: `{date, host, locale_reading, rows.<id>.observations.<name>}`.
  - `locale_reading` is what `Scripts/verify/live/locale.py` `reading()` measured when the run
    started: `{lproj, code, expected_title, language_setting, window_names}`. It must name the run
    key: `lproj` equals the key, `code` is that locale's code, the language setting's first entry
    is the code, and the expected title is among the window names. A reading that names another
    locale is refused and the run does not count; a missing or unreadable one leaves the locale
    unverified (exit 3 at best). A reading in a file is a claim: only the attestation's reading
    for that locale counts toward clean.
  - Each observation is `{step, raw, raw_bytes}`, where `raw` is the whole reply text, never
    truncated.
  - An observation the runner could not take is `{step, unreadable: reason}`.
  - An observation whose `step` differs from the spec's step of that name is UNREADABLE.
- `verdicts.<locale>.<row>`: what the engine computed when the evidence was written. `recheck`
  recomputes them and compares `verdict`, `expect`, `counterexample`, `restore` and
  `restore_counterexample`. Historic evidence embeds the exact older spec bytes it ran against;
  unattested command-line recheck accepts their absent field and preserves their older verdict
  shape, but admission of a new or attested spec requires the field on every row.

Every observation entry is shape-checked before anything is judged: an entry that is not an
object, a `step` that is not an object, or a `raw`/`raw_bytes`/`unreadable` of the wrong type is
refused (exit 2), never a crash.

Writes are atomic: a temporary file in the destination directory, `fsync`, then `os.replace`.

`verify.py record <file>` is refused with exit 2, not 3. Exit 3 says the evidence could still
become clean with more observations; no content of a file can make `record` write, so the command
itself is refused. The refusal names the producer of records: `verify.py run` (and `batch`), given
`--record`.

The recording logic is `verify.record_attested(bytes, attestation, out)`, called in process by the
process that produced the bytes (`run` or `batch`; the self-test's own runs). It judges the bytes with
that attestation and writes nothing unless provenance is `measured`. It then publishes the bytes
as `docs/observations/evidence/<sha256>.json`, named by their own digest, before it writes any
record. Every record cites that file, and its reverify command is `verify.py recheck` on it, so a
later run can never overwrite what an earlier record points at. That recheck exits 3 at best: it
reads a file. It skips a locale that is not measured or that stored no host block or date.

A record's `readings` for a row are every step's reading, whole, under the step's name (`post`),
or `{"unreadable": why}`: raw readings, as the observation record schema requires, never only the
fields a check reads. Before anything is published, each record is put to the repository's canon guard
(`Scripts/canon_record_guard.py` runs `check_record` of `Scripts/check-canon-citations.py`, rule 13
among its rules); a record it would refuse is declined: it is not written and not trimmed, the
locale is reported as skipped with the guard's message, and the recording exits 3. A decline
decides publication only; the row verdicts are the engine's either way. A `matches_canon` citation is bound to the record
(`{"kind": "record"}`): the value it cites is the value that check's path reads.

## The pilot

`docs/acceptance/1020.json` holds the #1020 rows. `docs/acceptance/evidence/1020-ko-4b036d93.json`
is the ko run of `live_1020_mcu_set_arm_is_a_set` at 4b036d93, converted by
`Scripts/verify/convert_1020.py`. The converter's docstring states exactly what that conversion
proves and what it cannot.
