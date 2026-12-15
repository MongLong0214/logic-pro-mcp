#!/usr/bin/env python3
"""Drive `Scripts/ci-coverage-gate.sh` through each state it must refuse, with no Xcode and no tests.

The gate was 90 lines inline in `ci.yml`. Inline, the only way to see it refuse anything was to
push a branch whose coverage had actually dropped, which is why four of the refusals below had
never been observed at all -- including the one that matters most: a report built from a profile
this run did not produce.

`LPM_LLVM_COV` points the report command at a fake that prints whatever the case wants, and
`LPM_COVERAGE_BUILD_DIR` at a tree the case builds. Neither is a convenience: without them a
coverage gate can only be tested by having bad coverage.
"""
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

GATE = Path(__file__).resolve().parent / "ci-coverage-gate.sh"
BIN_REL = ("x86_64-apple-macosx/debug/LogicProMCPPackageTests.xctest/Contents/MacOS/"
           "LogicProMCPPackageTests")
PROF_REL = "x86_64-apple-macosx/debug/codecov/default.profdata"

#: llvm-cov's TOTAL columns: regions, missed, cover%, functions, missed, cover%, lines, missed,
#: cover%. Field 4 is region cover, field 10 is line cover -- which is what the gate extracts.
def total(region="82.50%", line="88.00%", *, files=1):
    return (f"TOTAL {1000 * files} {175 * files} {region} {200 * files} {20 * files} "
            f"90.00% {5000 * files} {600 * files} {line}\n")


def _tree(root, bins=1, profs=1, sources=1):
    for index in range(bins):
        path = Path(root, f"arch{index}", *BIN_REL.split("/")[1:])
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("binary")
    for index in range(profs):
        path = Path(root, f"arch{index}", *PROF_REL.split("/")[1:])
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("profile")
    src = Path(root, "src")
    src.mkdir(parents=True, exist_ok=True)
    for index in range(sources):
        Path(src, f"File{index}.swift").write_text("// swift\n")
    return src


#: The header real llvm-cov writes above the rows. The gate reads the column NAMES from it to
#: check that region and line cover are still the third and ninth data columns, so a fixture
#: without one is testing a report shape the tool does not produce.
HEADER = ("Filename                    Regions    Missed Regions     Cover   Functions"
          "  Missed Functions  Executed       Lines      Missed Lines     Cover"
          "    Branches   Missed Branches     Cover\n"
          "------------------------------------------------------------------------\n")


def run(report_text, bins=1, profs=1, sources=1, header=HEADER,
        filenames=(), linked=None, split_build=False, unmapped=(), extra_map=(), **env_overrides):
    """Run the gate over a fixture tree and a fake `llvm-cov` that prints `report_text`.

    `header` defaults to the real one; a case testing the column names passes its own, and one
    testing a headerless report passes "".
    """
    report_text = header + report_text
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        build = root / "build"
        build.mkdir()
        src = _tree(build, bins=bins, profs=profs, sources=sources)
        if split_build:
            (build / "other" / "debug").mkdir(parents=True)
            (build / "arch0/debug/codecov").rename(build / "other/debug/codecov")
        if linked:
            target = src / "implementation.inc"
            target.write_text("// swift\n")
            (src / linked).symlink_to(target.name)
            external = root / "external"
            external.mkdir()
            (external / "Outside.swift").touch()
            (src / "linked-directory").symlink_to(external, target_is_directory=True)
        if filenames:
            for name in filenames:
                path = src / name
                path.parent.mkdir(exist_ok=True)
                path.touch()
        original = env_overrides.get("LPM_COVERAGE_BUILD_ROOT", "/builder")
        paths = [str(path.relative_to(src)) for path in src.rglob("*.swift")]
        files = [{"filename": f"{original}/build/src/{name}"} for name in paths if name not in unmapped]
        files.extend({"filename": name} for name in extra_map)
        files.append({"filename": f"{original}/Tests/Spec.swift"})
        for entry in files:
            entry["summary"] = {kind: {"count": count} for kind, count in
                                (("regions", 1000), ("functions", 200), ("lines", 5000))}
        profdata = root / "fake-llvm-profdata"
        profdata.write_text("""#!/usr/bin/env bash
[[ $1 == merge && $2 == -sparse && -f $3 && ! -s $3 && $4 == -o ]] || exit 19
echo independent > "$5"
""")
        profdata.chmod(0o755)
        (root / "map.json").write_text(json.dumps({"data": [{"files": files}]}))
        if kind := env_overrides.get("STALE_PROFILE"):
            files[0]["summary"][kind]["count"] -= 1
            (root / "stale.json").write_text(json.dumps({"data": [{"files": files}]}))
        fake = root / "fake-llvm-cov"
        fake.write_text("""#!/usr/bin/env bash
if [[ $1 == export ]]; then
    if [[ -n "$STALE_PROFILE" && $(cat "$5") != independent ]]; then
        cat stale.json
        exit
    fi
    cat map.json
    exit
fi
for arg in "$@"; do
    [[ "$arg" != */linked-directory/Outside.swift ]] || exit 20
done
if [[ -n "$WANT_FILE" ]]; then
    printf '%s\\n' "$@" | grep -Fx -- "$WANT_FILE" >/dev/null || exit 18
fi
if [[ -n "$CHECK_REMAP" ]]; then
    printf '%s\\n' "$@" | grep -Fxq -- "-path-equivalence=$CHECK_REMAP,$PWD" || exit 17
fi
cat <<'REPORT'
""" + report_text + "REPORT\n")
        fake.chmod(0o755)
        env = dict(os.environ,
                   LPM_COVERAGE_BUILD_DIR=str(build),
                   LPM_COVERAGE_SOURCES=str(src),
                   LPM_COVERAGE_REPORT=str(root / "report.txt"),
                   LPM_LLVM_COV=str(fake))
        env.pop("GITHUB_STEP_SUMMARY", None)
        if "WANT_FILE" in env_overrides:
            env_overrides["WANT_FILE"] = src / env_overrides["WANT_FILE"]
        env.update({k: str(v) for k, v in env_overrides.items()})
        proc = subprocess.run(["bash", str(GATE)], capture_output=True, text=True, env=env,
                              cwd=tmp)
        return proc.returncode, proc.stdout + proc.stderr


def main():
    failures = []
    checks = 0

    def check(name, condition, detail):
        nonlocal checks
        checks += 1
        if not condition:
            failures.append(f"{name}: {detail}")

    good = "Filename Regions Missed Cover Functions Missed Cover Lines Missed Cover\n" + total()

    rc, out = run(good)
    check("coverage above both floors passes", rc == 0, f"exit {rc}: {out.strip()[:250]}")

    # LLVM falls back to all files (including the tests) when its source filter matches
    # nothing. Even an above-floor TOTAL from such a report must never qualify.
    original = "/Users/builder/checkout with spaces"
    mapped = original + "/build/src/File0.swift " + total()[6:]
    rc, out = run(mapped + total(), LPM_COVERAGE_BUILD_ROOT=original, CHECK_REMAP=original)
    check("single source keeps its producer path", rc == 0, out[:250])

    for name, count, missed in (("regions", 1000, 175), ("functions", 200, 20), ("lines", 5000, 600)):
        def counters(n):
            return f"{n} {missed} {100 * (n - missed) / n:.2f}%"

        reduced = mapped.replace(counters(count), counters(count - 1))
        reduced_total = total().replace(counters(count), counters(count - 1))
        rc, out = run(reduced + reduced_total, LPM_COVERAGE_BUILD_ROOT=original, STALE_PROFILE=name)
        check(f"stale profile drops {name} from a surviving file",
              rc == 1 and f"Coverage {name} count differs from the instrumented binary" in out, out[:250])
        inconsistent = mapped.replace(counters(count), f"{count} {missed} 69.00%")
        rc, out = run(inconsistent + total(), LPM_COVERAGE_BUILD_ROOT=original)
        check(f"file percentage disagrees with {name} counters", rc == 1 and "percentage disagrees" in out, out[:250])
        rc, out = run(mapped + reduced_total, LPM_COVERAGE_BUILD_ROOT=original)
        check(f"TOTAL drops {name} despite complete file rows", rc == 1, out[:250])

    for name, actual, reported in (
            ("regions", "175 82.50%", "174 82.60%"),
            ("functions", "20 90.00%", "19 90.50%"),
            ("lines", "600 88.00%", "599 88.02%")):
        fewer = total().replace(actual, reported)
        rc, out = run(mapped + fewer, LPM_COVERAGE_BUILD_ROOT=original)
        check(f"TOTAL undercounts missed {name}", rc == 1, out[:250])

    # Each report misses one floor even though its TOTAL percentages claim a pass.
    for name, counters, below_floor in (
            ("regions", " 175 82.50%", " 310 69.00%"),
            ("lines", " 600 88.00%", " 1150 77.00%")):
        measured = mapped.replace(counters, below_floor)
        claimed = total().replace(counters.split()[0], below_floor.split()[0])
        rc, out = run(measured + claimed, LPM_COVERAGE_BUILD_ROOT=original)
        check(f"inflated TOTAL percentage hides below-floor {name}", rc == 1, out[:250])

    def row(name):
        return name + " " + total()[6:]

    two = row("File0.swift") + row("File1.swift")
    cold = "Low Coverage/Cold.swift"
    link = "Linked Source.swift"
    for name, report, ok, inputs in (
            ("linked Swift source keeps its path", two + row(link), True, {"linked": link, "WANT_FILE": link}),
            ("complete instrumented set", two, True, {}),
            ("missing product row", row("File0.swift"), False, {}),
            ("duplicate masks absent row", row("File0.swift") * 2, False, {}),
            ("product row in another checkout", two, False, {"extra_map": ["/other/build/src/Cold.swift"]}),
            ("file without regions", two, True, {"filenames": [cold], "unmapped": [cold]}),
            ("partial product set", two, False, {"filenames": [cold]}),
            ("space in a measured path", two + row(cold), True, {"filenames": [cold], "WANT_FILE": cold}),
            ("ambiguous basename", two + row("Cold.swift"), False, {"filenames": [cold]})):
        rc, out = run(report + total(files=report.count("\n")), sources=2,
                      LPM_COVERAGE_BUILD_ROOT=original, **inputs)
        check(name, rc == (0 if ok else 1), out[:250])
    for path in ("", "relative", "/bad,root", "/a\n/b"):
        rc, out = run(mapped + total(), LPM_COVERAGE_BUILD_ROOT=path)
        check(f"invalid coverage checkout {path!r}", rc == 1, out[:250])
    for extra in ("", "Tests/Spec.swift ", ".build/checkouts/Dependency.swift "):
        row = extra + total()[6:] if extra else ""
        rc, out = run(row + total(), LPM_COVERAGE_BUILD_ROOT=original)
        check(f"no product rows or unrelated row {extra!r}", rc == 1, out[:250])
    rc, out = run(mapped + "Tests/Spec.swift " + total()[6:] + total(),
                  LPM_COVERAGE_BUILD_ROOT=original)
    check("one valid source cannot mask test coverage", rc == 1, out[:250])

    # A lone stale profile in another architecture still satisfies both file counts.
    for mode, text, env in (
            ("local", good, {}),
            ("mapped", mapped + total(), {"LPM_COVERAGE_BUILD_ROOT": original})):
        rc, out = run(text, split_build=True, **env)
        check(f"{mode} binary and profile from different builds",
              rc == 1 and "same debug directory" in out, out[:250])

    # A05 -- the shape a stale cached profile takes once the fresh one is also there. The gate
    # cannot tell which is this run's, and picking is what it must not do.
    rc, out = run(good, profs=2)
    check("two profdata files are refused", rc == 1, f"exit {rc}: {out.strip()[:250]}")
    check("two profdata says which", "found 1 and 2" in out, out.strip()[:250])

    rc, out = run(good, bins=2, profs=2)
    check("two test binaries are refused", rc == 1, f"exit {rc}: {out.strip()[:250]}")

    rc, out = run(good, bins=0, profs=0)
    check("no binary and no profile is refused", rc == 1, f"exit {rc}: {out.strip()[:250]}")
    check("an absent profile is not a pass", "found 0 and 0" in out, out.strip()[:250])

    # A06 -- the report itself.
    rc, out = run("", header="")
    check("an empty report is refused", rc == 1, f"exit {rc}: {out.strip()[:250]}")
    check("an empty report says so", "empty" in out, out.strip()[:250])

    rc, out = run("Filename Regions\nsomething else entirely\n")
    check("a report with no TOTAL is refused", rc == 1, f"exit {rc}: {out.strip()[:250]}")
    check("no TOTAL says how many", "has 0 TOTAL lines" in out, out.strip()[:250])

    rc, out = run(total() + total())
    check("two TOTAL lines are refused", rc == 1, f"exit {rc}: {out.strip()[:250]}")
    check("two TOTAL lines says how many", "has 2 TOTAL lines" in out, out.strip()[:250])

    # The column-order guard, three ways, because they are caught by different checks and an
    # outside review found that only one of the three was caught at all. The record for this file
    # said as much in its own Limit: the shape check "has only been driven by a synthetic shifted
    # column".
    #
    # A PREPENDED column pushes an INTEGER into field 4, so the percentage pattern refuses it.
    rc, out = run("TOTAL extra 1000 175 82.50% 200 20 90.00% 5000 600 88.00%\n")
    check("a prepended column is refused", rc == 1, f"exit {rc}: {out.strip()[:250]}")
    check("a prepended column names the pattern", "<float>% pattern" in out, out.strip()[:250])

    # A field SWAPPED in place keeps the count, so the pattern check is what has to catch it.
    rc, out = run("TOTAL 1000 175 82.50% 200 20 90.00% 5000 600 not-a-percent\n")
    check("a field that is not a percentage is refused", rc == 1, f"exit {rc}: {out.strip()[:250]}")
    check("and names the pattern", "<float>% pattern" in out, out.strip()[:250])

    # THIRTEEN FIELDS IS THE NORMAL REPORT, and asserting otherwise broke the gate in CI. Real
    # llvm-cov on the runner appends `Branches Missed-Branches Cover` after the line group:
    #
    #   TOTAL  24107  4929  79.55%  6698  1199  82.10%  74463  9266  87.56%  0  0  -
    #
    # Appending does NOT move fields 4 and 10. The first version of this case demanded ten fields,
    # which is a shape the tool does not produce, and the `test` job went red on a report that was
    # entirely correct. A count cannot tell an append from an insertion; both give thirteen.
    rc, out = run("TOTAL 24107 4929 79.55% 6698 1199 82.10% 74463 9266 87.56% 0 0 -\n")
    check("the real thirteen-column report is accepted", rc == 0, f"exit {rc}: {out.strip()[:250]}")

    # WHAT AN INSERTION LOOKS LIKE, and it is the header that tells them apart. A group ahead of
    # `Lines` that this gate does not account for moves line cover out of field 10 while leaving a
    # percentage sitting there.
    inserted = ("Filename    Regions    Missed Regions     Cover   Functions  Missed Functions"
                "  Executed    Branches   Missed Branches     Cover       Lines      Missed Lines"
                "     Cover\n----\n")
    rc, out = run("TOTAL 1000 175 82.50% 200 20 90.00% 300 30 91.00% 5000 600 88.00%\n",
                  header=inserted)
    check("a group inserted before Lines is refused", rc == 1, f"exit {rc}: {out.strip()[:250]}")
    check("and names the column that moved", "before Lines" in out, out.strip()[:250])

    # A report with no header at all is refused rather than read positionally on faith.
    rc, out = run(total(), header="")
    check("a headerless report is refused", rc == 1, f"exit {rc}: {out.strip()[:250]}")

    # A TRUNCATED line. The percentage pattern would refuse this too -- field 10 is empty and an
    # empty string is not `<float>%` -- so this case exists for the MESSAGE, which is the whole
    # reason the length check is separate: a report that stops early reads as a column-order
    # change otherwise, and the gate's own comment says to say which it is. Without this case the
    # length check could be deleted and every case would stay green, which is the definition of a
    # check nobody has watched fail.
    rc, out = run("TOTAL 1000 175 82.50% 200 20 90.00%\n")
    check("a truncated TOTAL line is refused", rc == 1, f"exit {rc}: {out.strip()[:250]}")
    check("and is refused AS truncation, not as a column-order change",
          "field 10 is the line coverage" in out, out.strip()[:250])

    rc, out = run(total(region="NaN%"))
    check("NaN region coverage is refused", rc == 1, f"exit {rc}: {out.strip()[:250]}")

    rc, out = run(total(line="not-a-number"))
    check("a non-numeric line coverage is refused", rc == 1, f"exit {rc}: {out.strip()[:250]}")

    # The thresholds themselves, in both directions and at the boundary.
    rc, out = run(total(region="69.99%"))
    check("region below the floor fails", rc == 1, f"exit {rc}: {out.strip()[:250]}")
    check("region below the floor says the number", "69.99% below threshold 70%" in out,
          out.strip()[:250])

    rc, out = run(total(line="77.99%"))
    check("line below the floor fails", rc == 1, f"exit {rc}: {out.strip()[:250]}")

    rc, out = run(total(region="70.00%", line="78.00%"))
    check("exactly at both floors passes", rc == 0, f"exit {rc}: {out.strip()[:250]}")

    # Below the 90% TARGET is a notice, not a gate -- raising it silently would make every
    # release red, which is why it is a separate number.
    rc, out = run(total(line="88.00%"))
    check("below the target is not a failure", rc == 0, f"exit {rc}: {out.strip()[:250]}")
    check("below the target says so", "below the 90% target" in out, out.strip()[:250])

    # Measuring nothing is not 100%. Exit 1 alone does not prove this case: on BSD `xargs` an
    # empty file list means llvm-cov is never invoked, so the EMPTY-REPORT refusal below catches it
    # and the case would be green with this check deleted. On GNU `xargs` the command DOES run,
    # with no source arguments, and llvm-cov reports the whole binary -- a different measurement,
    # reported as this one. The message is what separates the two.
    rc, out = run(good, sources=0)
    check("no sources to measure is refused", rc == 1, f"exit {rc}: {out.strip()[:250]}")
    check("no sources is refused AS no sources", "measure nothing" in out,
          f"this must not pass through the empty-report branch: {out.strip()[:250]}")

    # A floor this repository does not use, to prove the thresholds are read rather than baked in.
    rc, out = run(total(region="82.50%"), LPM_COVERAGE_MIN_REGION="90")
    check("a raised floor is honoured", rc == 1, f"exit {rc}: {out.strip()[:250]}")

    if failures:
        for failure in failures:
            print(f"FAIL {failure}")
        return 1
    print(f"{checks} check(s) pass: the coverage gate refuses an ambiguous profile, an unreadable report, "
          "a shifted column and a missed floor")
    return 0


if __name__ == "__main__":
    sys.exit(main())
