#!/usr/bin/env python3
"""Offline verdict and phase comparison. After release, from this worktree root,
set SERVER to the absolute binary path. Leave QualFixtureR11.logicx unchanged.
Prepare once (the two runners share the same recipe table and label ledger):

    AB=$(mktemp -d "$HOME/Music/recipe-ab.XXXXXX")
    mkdir "$AB/old" "$AB/new"
    git archive 4b1779337 Scripts/livekit | tar -x -C "$AB/old"
    git archive f0d63971e Scripts/livekit Sources/LogicProMCP/Qualification | tar -x -C "$AB/new"
    ln -s "$AB/new/Sources" "$AB/old/Sources"
    ln -s "$PWD/docs" "$AB/old/docs"
    ln -s "$PWD/docs" "$AB/new/docs"

Run the following block with Logic configured for ko-KR, then with de-DE
(change lang accordingly). Start each with no personal documents open.
The runner returns 1 even on a complete run with parser-only verdicts.

    lang=ko-KR
    for version in old new; do
        root=$AB/$version
        "$HOME/.hermes/cache/logic-cto/logic-run.sh" "recipes-$lang-$version" normal -- \
            python3 -B "$root/Scripts/livekit/recipe_runner.py" --binary "$SERVER" \
            --out "$AB/$lang/$version" || [ "$?" = 1 ] || break
    done
    python3 -B "$AB/new/Scripts/livekit/compare_recipe_runs.py" "$AB/$lang"
"""
from collections import Counter
import json
from pathlib import Path
import sys

from recipe_runner import read_result, read_table, row_key, row_locales


def compare(directory):
    old, new = [read_result(directory / version / "results.json")
                for version in ("old", "new")]
    if not old["sha256"] or old["sha256"] != new["sha256"] or old["selected"] != new["selected"]:
        raise ValueError("different binary or recipe selection")
    rows = old["selected"]
    expected = [row_key(row) for row in read_table()["recipes"] if directory.name in row_locales(row)]
    for report in (old, new):
        if (report["complete"] is not True or "error" in report or report["locale"] != directory.name
                or not rows or rows != expected or len(set(rows)) != len(rows) or set(rows) != set(report["results"])
                or set(report["results"].values()) - {"pass", "parser only", "fail"}):
            raise ValueError("incomplete run, wrong locale or unexpected rows")
    changed = [op for op in rows if old["results"][op] != new["results"][op]]
    for op in changed:
        print(op, old["results"][op], "->", new["results"][op])
    print(directory.name, len(changed), "verdict differences in", len(rows), "rows")
    for version in ("old", "new"):
        with (directory / version / "records.jsonl").open() as handle:
            records = [r for r in map(json.loads, handle) if "row" in r]
        report = old if version == "old" else new
        if ([r["row"] for r in records] != rows
                or any(r["verdict"] != report["results"][r["row"]] for r in records)):
            raise ValueError("missing, inconsistent or out-of-order row records")
        print(version, round(sum(r["seconds"] for r in records), 1), "row seconds")
        if version == "new":
            for key in ("phases", "receive_seconds", "functions"):
                totals = Counter()
                for record in records:
                    totals.update(record[key])
                print(key, {k: round(v, 2) for k, v in totals.most_common()})
    return int(bool(changed))


if __name__ == "__main__":
    sys.exit(compare(Path(sys.argv[1])))
