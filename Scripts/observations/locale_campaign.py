#!/usr/bin/env python3
"""One locale, end to end, unattended: the engine behind `Scripts/observations/locale-campaign.sh`.

    locale_campaign.py <locale> [--dry-run] [--no-push] [--branch NAME] [--navigate]
    locale_campaign.py <locale> --from-evidence CENSUS.json

Re-filing uses the original worktree's local capture receipt. It neither launches Logic
nor takes the live lock.

Every step a person used to run by hand, in the order that is safe, and a refusal at every point where
going on would write something false:

    precheck     stop on a system dialog source (UserNotificationCenter) or filesystem crawler
    clean        the working tree is clean: a campaign commits its own files and nobody else's
    lock         the live-run lock (live_lock.py): never start while another run holds Logic
    switch       locale-switch.sh: set the language, quit WITHOUT saving, relaunch on the fixture
    census       label-census.py run --write --confirm: read the menu bar and main window, prove the
                 locale, confirm unplaced strings against the installed Logic, file the records
    navigate     (--navigate) nav-census.py: open each surface the plan names, read it, put it back
    prune        census_pack.py prune --repoint: evidence a newer file of the same locale, kind and build
                 supersedes is deleted, and the readings citing its records are re-pointed (rule R2)
    canon        logic_canon.py build: pin the citations the new records carry
    rebind       locale_labels.py --write [--rebind]: --rebind exactly when a record was REPLACED
    regenerate   locale-regenerate.py --apply --rule-only, until it writes nothing: take a reading only
                 where it equals the label's own canon value; hold and record the rest
    reclassify   check-policy-literals-against-canon.py --reclassify, logic_canon.py build, locale_labels.py
                 --write: the apply can add a variant to the Swift (es-ES `Reproducir`, de-DE `Automation`),
                 and a Swift literal nobody classified fails the policy-literal check. The order is
                 docs/canon/README.md's: reclassify, build again (the ledger is cut from the
                 classification), write
    ratchet      check-observation-ratchets.py --rebaseline: allowed sets follow what is now measured
    checks       locale-checks.sh: every canon-locales check; any failure ends the run before a commit
    commit       one commit of the files the run wrote, no trailers, hooks on
    preflight    the public-surface preflight must PASS before a push
    lfs          git lfs push: raw census evidence is stored in Git LFS and the repository's pre-push hook
                 does not upload it, so the objects go first; a pointer pushed without its object is a
                 checkout that cannot read its own evidence
    push

On any FAIL after `clean` passed, every tracked file the run changed is restored and every untracked file it
wrote is removed (only under COMMIT_PATHS, and only what was not already dirty when the run began, which
`clean` makes nothing), so the tree ends clean and the same command can simply be run again.

The last line printed is always `RESULT: PASS|HOLD|FAIL {json}`:

    PASS  every step ran, every check passed, the work is pushed, and nothing is held
    HOLD  the work is committed and pushed and every check passed, but coverage has gaps or readings were held (a changed
          string that is not the label's canon value, a candidate the canon does not vouch for, a
          reading the census did not reach), OR the run did not start because another live run holds
          Logic (nothing was touched)
    FAIL  a step failed; nothing after it ran, and nothing was pushed unless the step is `push`'s own

Tests drive every guard through `LPM_CAMPAIGN_PLAN`, a JSON object mapping a step name to the shell
command that replaces it, so the ordering, the stop-on-failure and the RESULT line are pinned without
Logic. Unset, the steps below run as written.
"""
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
sys.path.insert(1, os.path.dirname(HERE))
import census_evidence  # noqa: E402
import live_lock  # noqa: E402
import locale_holds  # noqa: E402
from locale_labels import CURRENCY_CLASSES, SUPPORTED_LOCALES as LOCALES  # noqa: E402

PREFLIGHT = os.environ.get("LPM_PREFLIGHT") or os.path.expanduser("~/.claude/scripts/lpm-public-surface-preflight.sh")
STEP_ORDER = ("precheck", "clean", "lock", "switch", "census", "navigate", "prune", "canon", "rebind", "regenerate",
              "reclassify", "ratchet", "checks", "commit", "preflight", "lfs", "push")
#: Files a campaign writes and commits. Nothing else is staged: a campaign must not carry along whatever
#: else was lying in the tree.
COMMIT_PATHS = ("docs", "Scripts/logic_ui_labels.py", "Sources/LogicProMCP/Accessibility")
GAPS = tuple(k for k in CURRENCY_CLASSES if k not in ("current", "derived", "retired"))

# Only exact, fixed diagnostics from label-census.py may enter the public RESULT.
# Other output can contain local paths, project titles or captured UI text.
CENSUS_REFUSALS = {
    f"REFUSED: census failed (2) -- is Logic Pro running? {message}": message
    for message in (
        "Cannot read the accessibility children",
        "Cannot establish the menu inventory",
        "Cannot establish the menu bar inventory",
        "A menu role changed during the census",
        "A new surface appeared inside the project",
        "Expected only the fixture window without a sheet",
        "Cannot inspect the open project",
        "Expected the configured fixture document",
        "Exactly one running Logic Pro is required",
        "The running Logic Pro must be the installed app",
        "Cannot bind this launch of Logic Pro to its version and build",
        "Logic Pro changed during the census",
    )
}


def valid_cells(cells):
    return (isinstance(cells, dict) and set(cells) == {*GAPS, "current", "derived", "retired", "not_measured_on_current"}
            and all(type(n) is int and n >= 0 for n in cells.values())
            and cells["not_measured_on_current"] == cells["derived"] + sum(cells[k] for k in GAPS))


def summary(locale, labels, ledger):
    """Read the projection that locale_labels.py --check just validated, also on a saved commit."""
    release = {key: labels["logic"][key] for key in ("version", "build")}
    if (not all(isinstance(v, str) and v.strip() not in ("", "?", "unknown") for v in release.values())
            or release != labels["canon_logic"]):
        raise ValueError("the declared Logic and the canon must name the same version and build")
    cells = labels["currency"][locale]
    if not valid_cells(cells):
        raise ValueError(f"{locale} has invalid coverage counts")
    section = locale_holds.validate(ledger)["holds"].get(locale, {})
    return {"logic": release, "cells": cells, "holds": {k: len(v) for k, v in section.items()}}


def verify_roles(before, after):
    """Automatic learning may narrow the roles a label accepts, never remove or widen a restriction."""
    for name, entry in before["labels"].items():
        roles = entry.get("roles")
        if not roles:
            continue
        current = after["labels"].get(name, {}).get("roles")
        if (not isinstance(current, list) or not current or not isinstance(roles, list)
                or not set(current).issubset(roles)):
            raise ValueError(f"widened or removed the role restriction for {name}")


def check_pair(repo, readings, locale, logic, plan, labels):
    """A navigation never inherits a different app launch or a different language's menu paths."""
    source = readings["navigation-free"]
    host = source["host"]
    census_evidence.verify_menu_source(source)
    if (not census_evidence.current_process(host)
            or host.get("locale") != locale or any(host.get(k) != v for k, v in logic.items())
            or not {"arrange.menus", "arrange.window"} <= {row["surface"] for row in source["census"]}
            or any(doc["host"] != host or doc["kind"] != kind for kind, doc in readings.items())):
        raise ValueError("mismatched census process, release, locale or surfaces")
    menu, projection, fixture = census_evidence.capture_context(repo, readings["navigation"])
    if menu != source or projection != labels:
        raise ValueError("different source menu or projection from the live navigation")
    return census_evidence.navigation_gaps(readings["navigation"], plan, source, labels, fixture=fixture)


class Refusal(Exception):
    """A step refused. `result` is FAIL unless the refusal is the 'Logic is busy elsewhere' HOLD."""

    def __init__(self, step, reason, result="FAIL"):
        super().__init__(reason)
        self.step, self.reason, self.result = step, reason, result


def sh(command, repo, check_name=None, capture=False):
    """Run a shell command in `repo`; return (exit code, combined output)."""
    done = subprocess.run(command, shell=True, cwd=repo, executable="/bin/bash",
                          stdout=subprocess.PIPE if capture else None,
                          stderr=subprocess.STDOUT if capture else None, text=True)
    return done.returncode, (done.stdout or "") if capture else ""


class Campaign:
    def __init__(self, locale, repo=REPO, plan=None, dry_run=False, push=True, branch=None, navigate=False,
                 out=print, evidence=None):
        self.locale, self.repo, self.dry_run, self.push, self.branch = locale, repo, dry_run, push, branch
        self.navigate = navigate
        self.evidence = evidence
        self.plan = plan if plan is not None else _plan_from_env()
        self.out = out
        mode = "replay" if evidence else "live-navigation" if navigate else "live"
        if self.plan or os.environ.get("LPM_CAMPAIGN_REPO"):
            mode = "substituted"
        self.facts = {"locale": locale, "mode": "dry-run" if dry_run else mode}
        self.locked = False
        self.baseline = None

    # -- plumbing ---------------------------------------------------------------------------------
    def step(self, name, default_command, ok=(0,)):
        """Run step `name`: the plan's command if the plan names one, else `default_command`."""
        command = self.plan.get(name, default_command)
        self.out(f"== {name}: {command if isinstance(command, str) else '(built in)'}")
        if self.dry_run:
            return ""
        if command is None:
            return ""
        code, text = sh(command, self.repo, capture=True)
        if text:
            self.out(text.rstrip())
        if code not in ok:
            reason = f"`{name}` exited {code}"
            if name == "census" and code == 2:
                detail = CENSUS_REFUSALS.get(text.strip())
                if detail:
                    reason += f" ({detail})"
            raise Refusal(name, reason)
        return text

    # -- steps ------------------------------------------------------------------------------------
    def precheck(self):
        if "precheck" in self.plan:
            self.step("precheck", None)
            return
        self.out("== precheck: no notification window, no filesystem crawler")
        if self.dry_run:
            return
        switch = shlex.quote(os.path.join(HERE, "locale-switch.sh"))
        unc = sh(f"/bin/bash {switch} --check-notification-windows", self.repo, capture=True)[0] != 0
        crawler = sh("pgrep -fl '^bfs |^find /'", self.repo, capture=True)[0] != 1
        if not unc and not crawler:
            return
        raise Refusal("precheck", f"could not exclude a system dialog source or filesystem crawler "
                                  f"(UserNotificationCenter={unc}, crawler={crawler})")

    def clean(self):
        text = self.step("clean", "git status --porcelain")
        if "clean" in self.plan:
            return
        if text.strip():
            raise Refusal("clean", "the working tree is not clean; a campaign commits only its own files")

    def lock(self):
        if "lock" in self.plan:
            self.step("lock", None)
            self.locked = True
            return
        self.out("== lock: the live-run lock")
        if self.dry_run:
            return
        inherited = os.environ.get("LPM_LIVE_LOCK_INHERITED", "")
        holder = live_lock.holder()
        if live_lock.inherited() and holder:
            # The drift agent holds the lock for its whole run and hands it down; this run neither takes
            # nor releases it. A lock held by anybody else is still a HOLD.
            self.out(f"   held by {holder.get('owner')} (pid {inherited}), which started this run")
            return
        if not live_lock.acquire(f"locale-campaign {self.locale}"):
            held = live_lock.holder() or {}
            raise Refusal("lock", f"another live run holds Logic ({held.get('owner')}, pid {held.get('pid')}); "
                                  f"nothing was touched", result="HOLD")
        self.locked = True
        # Every child that drives Logic (switch, census, navigate) sees the lock as handed down.
        os.environ["LPM_LIVE_LOCK_INHERITED"] = str(os.getpid())

    def unlock(self):
        if self.locked and "lock" not in self.plan:
            live_lock.release(pid=os.getpid())
            os.environ.pop("LPM_LIVE_LOCK_INHERITED", None)
        self.locked = False

    def dirty(self):
        """{path: porcelain status} of every changed or untracked file under COMMIT_PATHS."""
        _code, text = sh("git status --porcelain -uall -- " + " ".join(shlex.quote(p) for p in COMMIT_PATHS),
                         self.repo, capture=True)
        return {line[3:].strip('"'): line[:2] for line in text.splitlines() if line.strip()}

    def restore(self):
        """Undo what this run wrote: tracked files back to HEAD, untracked ones removed. Never touches a
        file that was already dirty before the run (`self.baseline`), so nobody else's work is lost."""
        if self.baseline is None or self.dry_run:
            return
        removed = []
        for path, status in sorted(self.dirty().items()):
            if path in self.baseline:
                continue
            if status == "??" or status[0] == "A":
                sh(f"git rm -q -f --cached --ignore-unmatch -- {shlex.quote(path)}", self.repo, capture=True)
                try:
                    os.remove(os.path.join(self.repo, path))
                except OSError:
                    pass
            else:
                sh(f"git restore --staged --worktree --source=HEAD -- {shlex.quote(path)}", self.repo, capture=True)
            removed.append(path)
        if removed:
            self.out(f"== restore: {len(removed)} file(s) this run wrote were put back")
        self.facts["restored"] = len(removed)

    def records_replaced(self):
        """Whether the census replaced an observation record that already existed (a rebind is then due)."""
        code, text = sh(f"git status --porcelain -- 'docs/observations/*-{self.locale}-*-census.json'",
                        self.repo, capture=True)
        return any(line[:2].strip() == "M" for line in text.splitlines())

    # -- the run ----------------------------------------------------------------------------------
    def refile(self, command):
        """Ingest the same immutable snapshot whose unresolved steps we report."""
        def ingest(path):
            self.step("census", f"{command} {shlex.quote(path)} --write --confirm")

        if self.dry_run:
            ingest(self.evidence)
            return
        doc = census_evidence.load(os.path.join(self.repo, self.evidence))
        if doc.get("kind") == "navigation":
            with open(os.path.join(self.repo, "Scripts/observations/nav-plan.json"), encoding="utf-8") as handle:
                plan = json.load(handle)
            gaps = census_evidence.verify_capture(self.repo, doc, plan)
            reported = {r["id"] for r in doc["steps"]}
            self.facts["navigation_gaps"] = [s["id"] for s in plan["steps"]
                                             if s["id"] not in reported or s["id"] in gaps]
        with tempfile.NamedTemporaryFile(mode="w", suffix=".json", encoding="utf-8") as snapshot:
            json.dump(doc, snapshot)
            snapshot.flush()
            ingest(snapshot.name)

    def run(self):
        py = shlex.quote(sys.executable)
        loc = shlex.quote(self.locale)
        try:
            if self.evidence and self.navigate:
                raise Refusal("precheck", "--from-evidence cannot drive live navigation")
            self.clean()
            self.baseline = set() if self.dry_run else set(self.dirty())
            if self.evidence:
                # A census already taken: nothing here touches Logic, so no pre-check, lock or switch.
                self.refile(f"{py} Scripts/observations/label-census.py ingest {loc}")
            else:
                self.precheck()
                self.lock()
                if self.branch:
                    self.step("branch", f"git checkout -B {shlex.quote(self.branch)}")
                self.step("switch", f"Scripts/observations/locale-switch.sh {loc}")
                self.step("census", f"{py} Scripts/observations/label-census.py run {loc} --write --confirm")
            # Regeneration may teach the policy a menu title that was missing when
            # the live probe ran. Keep the same inputs for the independent replay.
            navigation_labels = self.projection() if not self.dry_run else None
            if self.navigate:
                self.step("navigate", f"{py} Scripts/observations/nav-census.py {loc} --write --confirm", ok=(0, 10))
            self.step("prune", f"{py} Scripts/observations/census_pack.py prune --repoint")
            self.step("canon", f"{py} Scripts/logic_canon.py build")
            replaced = self.records_replaced() if not self.dry_run and "rebind" not in self.plan else False
            self.step("rebind", f"{py} Scripts/locale_labels.py --write" + (" --rebind" if replaced else ""))
            for _ in range(3):
                text = self.step("regenerate", f"{py} Scripts/observations/locale-regenerate.py {loc} "
                                               f"--apply --rule-only")
                if self.dry_run or "wrote 0 provenance block(s) and 0 coverage citation(s)" in text.splitlines():
                    break
            else:
                raise Refusal("regenerate", "the ledger did not settle after three passes")
            # After the last step that writes Swift literals: classify them against the installed Logic, then
            # the build and the write that read the classification, in docs/canon/README.md's order.
            self.step("reclassify", f"{py} Scripts/check-policy-literals-against-canon.py --reclassify && "
                                    f"{py} Scripts/logic_canon.py build && {py} Scripts/locale_labels.py --write")
            self.step("ratchet", f"{py} Scripts/check-observation-ratchets.py --rebaseline "
                                 + shlex.quote(f"{self.locale} re-read on the declared Logic: readings "
                                               f"measured or held by locale_campaign.py"))
            self.step("checks", "Scripts/observations/locale-checks.sh")
            self.gather(navigation_labels)
            self.step("commit", self.commit_command())
            if not self.dry_run:
                self.facts["commit"] = self.head()
            self.step("preflight", f'{shlex.quote(PREFLIGHT)} "$PWD" $(git merge-base HEAD origin/main) HEAD')
            if self.push:
                self.step("lfs", "git lfs push origin HEAD")
                self.step("push", "git push origin HEAD")
                self.facts["pushed"] = not self.dry_run
            else:
                self.facts["pushed"] = False
        except Refusal as refusal:
            if refusal.result == "FAIL":
                self.restore()
            self.facts.update(reason=refusal.reason, failed_step=refusal.step, pushed=self.facts.get("pushed", False))
            return refusal.result
        except Exception as error:  # a crash is a FAIL too, and leaves the tree as it found it
            self.restore()
            self.facts.update(reason=f"{type(error).__name__}: {error}", failed_step="engine",
                              pushed=self.facts.get("pushed", False))
            return "FAIL"
        finally:
            self.unlock()
        if self.facts.get("navigation_gaps"):
            self.facts["reason"] = "no reading for " + ", ".join(self.facts["navigation_gaps"])
            return "HOLD"
        if self.facts.get("cells", {}).get("current") == 0:
            self.facts["reason"] = "no policy cell has a current live reading"
            return "HOLD"
        held = sum(self.facts.get("holds", {}).values())
        if held:
            self.facts["reason"] = f"{held} reading(s) held; see docs/locale/holds.json"
            return "HOLD"
        gaps = sum(self.facts.get("cells", {}).get(k, 0) for k in GAPS)
        if gaps:
            self.facts["reason"] = f"{gaps} cell(s) lack current measurement or canon coverage"
            return "HOLD"
        return "PASS"

    # -- what the run says about itself ------------------------------------------------------------
    def head(self):
        code, head = sh("git rev-parse HEAD", self.repo, capture=True)
        if code or not re.fullmatch(r"[0-9a-f]{40}", head.strip()):
            raise Refusal("commit", "cannot identify the campaign commit")
        return head.strip()

    def navigation(self, labels):
        """Reread this run's two filed censuses before signing off on a navigated campaign."""
        readings = {}
        dirty = self.dirty()
        for kind in ("navigation-free", "navigation"):
            paths = [p for p in dirty if p.startswith("docs/observations/evidence/")
                     and p.endswith(f"-{self.locale}-{kind}.census.jsonl") and "D" not in dirty[p]]
            if len(paths) != 1:
                raise ValueError(f"expected one new {kind} census")
            readings[kind] = census_evidence.load(os.path.join(self.repo, paths[0]))
        with open(os.path.join(self.repo, "Scripts/observations/nav-plan.json"), encoding="utf-8") as plan:
            return check_pair(self.repo, readings, self.locale, self.facts["logic"], json.load(plan), labels)

    def projection(self):
        with open(os.path.join(self.repo, "docs", "locale", "ui-labels.json"), encoding="utf-8") as labels:
            return json.load(labels, object_pairs_hook=locale_holds.unique_keys)

    def gather(self, navigation_labels):
        """Report the final coverage and the readings the original navigation actually made."""
        if self.dry_run:
            return
        try:
            latest = self.projection()
            verify_roles(navigation_labels, latest)
            self.facts.update(summary(self.locale, latest, locale_holds.load(self.repo)))
            if self.navigate:
                self.facts["navigation_gaps"] = self.navigation(navigation_labels)
        except (OSError, ValueError, KeyError, TypeError) as error:
            raise Refusal("report", f"cannot verify the campaign result: {error}") from error

    def commit_command(self):
        cells = self.facts.get("cells") or {}
        subject = f"feat(locale): {self.locale} re-read on the declared Logic (locale_campaign.py)"
        body = (f"current {cells.get('current', '?')}, derived {cells.get('derived', '?')}, "
                f"held {self.facts.get('holds', {})}. Written by Scripts/observations/locale_campaign.py: "
                f"census, canon build, rule-only apply (exact canon match only), ratchet, every check.")
        paths = " ".join(shlex.quote(p) for p in COMMIT_PATHS)
        return (f"git add -A -- {paths} && git commit -q -m {shlex.quote(subject)} -m {shlex.quote(body)}")


def _plan_from_env():
    raw = os.environ.get("LPM_CAMPAIGN_PLAN")
    if not raw:
        return {}
    with open(raw, encoding="utf-8") as handle:
        return json.load(handle)


def result_line(result, facts):
    """The last line of every run: `RESULT: <PASS|HOLD|FAIL> <one line of JSON>`."""
    payload = dict(facts, result=result)
    return "RESULT: " + result + " " + json.dumps(payload, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def main(argv):
    flag_values = {argv[i + 1] for i, a in enumerate(argv[:-1]) if a in ("--branch", "--from-evidence")}
    args = [a for a in argv if not a.startswith("--") and a not in flag_values]
    if len(args) != 1 or args[0] not in LOCALES:
        print(result_line("FAIL", {"locale": args[0] if args else None,
                                   "reason": f"usage: locale-campaign.sh <{'|'.join(LOCALES)}>"}))
        return 1
    branch = argv[argv.index("--branch") + 1] if "--branch" in argv else None
    campaign = Campaign(args[0], repo=os.environ.get("LPM_CAMPAIGN_REPO") or REPO, dry_run="--dry-run" in argv, push="--no-push" not in argv, branch=branch,
                        navigate="--navigate" in argv,
                        evidence=argv[argv.index("--from-evidence") + 1] if "--from-evidence" in argv else None)
    result = campaign.run()
    print(result_line(result, campaign.facts))
    return {"PASS": 0, "HOLD": 10, "FAIL": 1}[result]


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
