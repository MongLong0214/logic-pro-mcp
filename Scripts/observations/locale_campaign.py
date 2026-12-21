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
    atlas        LogicProMCP --probe-atlas-diff (LOGIC_MCP_ATLAS_BASELINES, else Tests/Fixtures/AX): print
                 `REMEASURE <operation>` for each operation whose selector drifted or went unmeasured,
                 put them in the RESULT JSON as `remeasure`, and HOLD while any remain or the diff could not run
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

The census and regeneration write into a private detached worktree. Only a commit
with the original parent and the exact checked tree can fast-forward the caller's
branch. Failure before that point discards the private worktree, never caller edits.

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
from contextlib import contextmanager
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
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
        "Accessibility access is disabled for the probe",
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


def observed_inputs(repo, locale, release, *, available=None):
    """Independently reconstruct the inputs, including English alignment and role evidence."""
    root = Path(repo, "docs/observations")
    if not root.exists():
        return {"records": {}, "evidence": {}}
    with census_evidence.capture_lock(root):
        selected, sources = locale_holds.select_sources(root, locale, release)
        inputs = locale_holds.input_identity(locale, release, selected, sources)
        locale_holds.references(root, locale, release, inputs, available=available)
        return inputs


def summary(locale, labels, ledger, inputs):
    """Read the projection that locale_labels.py --check just validated, also on a saved commit."""
    release = {key: labels["logic"][key] for key in ("version", "build")}
    if (not all(isinstance(v, str) and v.strip() not in ("", "?", "unknown") for v in release.values())
            or release != labels["canon_logic"]):
        raise ValueError("the declared Logic and the canon must name the same version and build")
    cells = labels["currency"][locale]
    if not valid_cells(cells):
        raise ValueError(f"{locale} has invalid coverage counts")
    decisions = locale_holds.validate(ledger)["holds"]
    if locale not in decisions:
        raise ValueError(f"no recorded hold decision for {locale}")
    section = decisions[locale]
    return {"logic": release, "cells": cells, "holds": {k: len(v) for k, v in section.items()},
            "holds_sha256": locale_holds.decision_digest(section, locale, release, inputs)}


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


def verify_remote_evidence(repo, commit):
    """Read the checked commit's LFS objects back without sharing the publisher's LFS cache."""
    def git(directory, *args):
        done = subprocess.run(["git", "-C", str(directory), *args], capture_output=True, text=True)
        if done.returncode:
            raise ValueError(f"cannot verify census evidence on origin ({args[0]})")
        return done.stdout.strip()

    include = "--include=docs/observations/evidence/*.census.jsonl"
    # The commit, not the LFS client's inventory, determines which bytes
    # must exist. A successful ls-files can still name no objects at all.
    listing = git(repo, "ls-tree", "-rlz", commit, "--", "docs/observations/evidence")
    pointers = set()
    for entry in listing.split("\0"):
        if not entry.endswith(".census.jsonl"):
            continue
        header, name = entry.split("\t", 1)
        mode, kind, blob, length = header.split()
        if (not re.fullmatch(r"docs/observations/evidence/[^/]+\.census\.jsonl", name)
                or kind != "blob" or mode != "100644" or int(length) > 1024
                or not re.fullmatch("[0-9a-f]{40}", blob)):
            raise ValueError("expected a regular census pointer under evidence/")
        pointer = git(repo, "cat-file", "blob", blob)
        fields = re.fullmatch(r"version https://git-lfs.github.com/spec/v1\noid sha256:([0-9a-f]{64})\nsize ([1-9][0-9]*)",
                              pointer)
        if not fields or int(length) != len(pointer) + 1:
            raise ValueError("invalid LFS census pointer")
        pointers.add((fields[1], int(fields[2])))
    if not pointers or not listing.endswith("\0"):
        raise ValueError("cannot enumerate committed census pointers")
    # A local bare clone shares Git objects, but no worktree or LFS objects.
    # Install the storage setting in that clone only. A -c override would
    # also redirect the server when origin uses the local file transport.
    with tempfile.TemporaryDirectory() as scratch:
        clone = Path(scratch) / "verify.git"
        storage = clone / "lfs"
        remote = git(repo, "remote", "get-url", "origin")
        # Preserve SSH's host:path form and protocol URLs. A local path
        # is relative to the publishing repository, not the verifier.
        if not remote:
            raise ValueError("missing origin")
        if not re.match(r"^[^/]+:", remote):
            remote = str((Path(repo) / remote).resolve())
        git(repo, "clone", "--bare", "--local", "--quiet", ".", str(clone))
        git(clone, "remote", "set-url", "origin", remote)
        git(clone, "config", "--local", "lfs.storage", str(storage))
        git(clone, "config", "--local", "lfs.fetchrecentalways", "false")
        git(clone, "lfs", "fetch", "--refetch", include, "--exclude=", "origin", commit)
        for oid, size in pointers:
            obj = storage / "objects" / oid[:2] / oid[2:4] / oid
            if (not obj.is_file() or obj.is_symlink() or obj.stat().st_size != size
                    or hashlib.sha256(obj.read_bytes()).hexdigest() != oid):
                raise ValueError(f"origin does not supply the exact census object {oid}")


class Campaign:
    def __init__(self, locale, repo=REPO, plan=None, dry_run=False, push=True, branch=None, navigate=False,
                 out=print, evidence=None):
        self.locale, self.repo, self.dry_run, self.push, self.branch = locale, repo, dry_run, push, branch
        self.navigate = navigate
        if evidence is not None and not os.fspath(evidence).strip():
            raise ValueError("empty replay evidence path")
        self.evidence = os.path.abspath(os.path.join(repo, evidence)) if evidence is not None else None
        self.plan = plan if plan is not None else _plan_from_env()
        self.out = out
        mode = "replay" if evidence else "live-navigation" if navigate else "live"
        if self.plan or os.environ.get("LPM_CAMPAIGN_REPO"):
            mode = "substituted"
        self.facts = {"locale": locale, "mode": "dry-run" if dry_run else mode}
        self.locked = False
        self.start_commit = self.start_ref = None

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
        text = self.step("clean", "git status --porcelain -uall")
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

    def current_ref(self):
        code, value = sh("git symbolic-ref --quiet HEAD", self.repo, capture=True)
        if code == 1 and not value:
            return None
        if code or not re.fullmatch(r"refs/heads/\S+", value.strip()):
            raise Refusal("branch", "cannot identify the campaign checkout")
        return value.strip()

    def check_origin(self):
        self.clean()
        if not self.dry_run and (self.head() != self.start_commit or self.current_ref() != self.start_ref):
            raise Refusal("branch", "the original branch or its starting commit changed")

    def prepare_branch(self):
        """A new name is allowed. Never reset an existing branch to the starting commit."""
        self.check_origin()
        if self.branch and (self.dry_run or self.start_ref != "refs/heads/" + self.branch):
            target = shlex.quote(self.branch)
            self.step("branch", f"git checkout -q -b {target} {self.start_commit}")
            self.start_ref = "refs/heads/" + self.branch
            self.check_origin()
        if self.push and not self.dry_run and "push" not in self.plan and not self.start_ref:
            raise Refusal("branch", "cannot publish from a detached checkout")

    @contextmanager
    def writing(self):
        """A failed capture must not undo or stage a concurrent edit in the caller's checkout."""
        if self.dry_run:
            yield
            return
        self.check_origin()
        source = self.repo
        with tempfile.TemporaryDirectory(prefix="locale-campaign-") as scratch:
            tree = os.path.join(scratch, "reading")
            rc = subprocess.run(["git", "worktree", "add", "-q", "--detach", tree, self.start_commit],
                                cwd=source).returncode
            if rc:
                raise Refusal("clean", "cannot isolate the campaign")
            self.repo = tree
            try:
                self.clean()
                # The scratch checkout gets its own gitdir. Keep only the
                # caller's private capture history across isolated retries.
                history = census_evidence.receipt_root(source)
                history.mkdir(mode=0o700, exist_ok=True)
                if history.is_symlink() or not history.is_dir():
                    raise Refusal("census", "invalid private capture history")
                census_evidence.receipt_root(tree).symlink_to(history, target_is_directory=True)
                yield
            except Exception:
                try:
                    self.facts["restored"] = len(self.dirty())
                except (Refusal, OSError):
                    pass
                raise
            finally:
                self.repo = source
                if subprocess.run(["git", "worktree", "remove", "--force", tree], cwd=source).returncode:
                    raise Refusal("clean", "cannot release the private campaign worktree")

    def checked_tree(self):
        """Hash only the files the commit can carry, without changing the index the checks read."""
        if self.dry_run:
            return None
        if self.current_ref() is not None or self.head() != self.start_commit:
            raise Refusal("commit", "the reading no longer belongs to the expected parent")
        paths = list(self.dirty())
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, GIT_INDEX_FILE=os.path.join(tmp, "index"))
            def git(*args):
                result = subprocess.run(["git", *args], cwd=self.repo, env=env, capture_output=True, text=True)
                if result.returncode:
                    raise Refusal("commit", "cannot identify the checked files")
                return result.stdout.strip()
            git("read-tree", self.start_commit)
            if paths:
                git("--literal-pathspecs", "add", "-A", "--", *paths)
            return git("write-tree")

    def commit_checked(self, before):
        if before != self.checked_tree():
            raise Refusal("commit", "the readings changed during the checks")
        self.step("commit", self.commit_command())
        if self.dry_run:
            return "HEAD"
        commit = self.head()
        if commit == self.start_commit and "commit" in self.plan and "push" in self.plan:
            return commit  # No commit and no real transport in a substituted test plan.
        code, proof = sh(f"git show -s --format='%P %T' {commit}", self.repo, capture=True)
        if code or self.current_ref() is not None or proof.strip() != f"{self.start_commit} {before}":
            raise Refusal("commit", "the campaign commit does not match its checked parent and tree")
        return commit

    def fast_forward(self, commit):
        """Pin HEAD and its referent together while checking and advancing this checkout."""
        # A lost commit reply is ambiguous. Reconcile only after the reference
        # transaction has released its locks, and never reset another checkout.
        applied = False
        try:
            with subprocess.Popen(["git", "update-ref", "-m", "apply verified locale readings", "--stdin"],
                                  cwd=self.repo, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as tx:
                try:
                    tx.stdin.write(f"start\nupdate HEAD {commit} {self.start_commit}\nprepare\n")
                    tx.stdin.flush()
                    if tx.stdout.readline() != "start: ok\n" or tx.stdout.readline() != "prepare: ok\n":
                        raise Refusal("commit", "cannot lock the original checkout at the checked commit")
                    self.check_origin()
                    code, _ = sh(f"git read-tree -u -m {self.start_commit} {commit}", self.repo, capture=True)
                    if code:
                        raise Refusal("commit", "cannot safely apply the checked files to this checkout")
                    applied = True
                    out, _ = tx.communicate("commit\n")
                    if tx.returncode or out != "commit: ok\n":
                        raise Refusal("commit", "could not confirm the new reference")
                finally:
                    if not tx.stdin.closed:
                        tx.communicate("abort\n")
        except (OSError, Refusal) as exc:
            if applied and self.current_ref() == self.start_ref:
                head = self.head()
                if head == commit:
                    return  # adopt() also verifies the checkout is clean.
                if head == self.start_commit:
                    reverse = f"-m {commit} {self.start_commit}"
                    code, _ = sh(f"git read-tree -u {reverse}", self.repo, capture=True)
                    if code:
                        # Preserve an intervening edit. Undo only our index transition.
                        code, _ = sh(f"git read-tree -i {reverse}", self.repo, capture=True)
                        if code:
                            raise Refusal("commit", "the index changed during rollback") from exc
            raise Refusal("commit", f"reference transaction failed: {exc}") from exc

    def adopt(self, commit):
        if self.dry_run:
            return
        self.check_origin()
        if commit != self.start_commit:
            self.fast_forward(commit)
            if self.head() != commit or self.current_ref() != self.start_ref:
                raise Refusal("commit", "cannot fast-forward the original checkout to the verified commit")
            self.clean()
        self.facts["commit"] = commit

    def preflight(self, commit):
        base = "origin/main"
        if not self.dry_run and "preflight" not in self.plan:
            code, result = sh(f"git merge-base {commit} origin/main", self.repo, capture=True)
            if code or not re.fullmatch(r"[0-9a-f]{40}", result.strip()):
                raise Refusal("preflight", "cannot establish a merge base with origin/main")
            base = result.strip()
        self.step("preflight", f'{shlex.quote(PREFLIGHT)} "$PWD" {base} {commit}')

    def dirty(self):
        """Git's NUL format keeps spaces, quoted names and both sides of a rename unambiguous."""
        status = subprocess.run(["git", "status", "--porcelain", "--no-renames", "-z", "-uall", "--", *COMMIT_PATHS],
                                cwd=self.repo, stdout=subprocess.PIPE)
        if status.returncode:
            raise Refusal("clean", "cannot read changed files")
        return {os.fsdecode(item[3:]): item[:2].decode("ascii") for item in status.stdout.split(b"\0") if item}

    def records_replaced(self):
        """Whether the census replaced an observation record that already existed (a rebind is then due)."""
        code, text = sh(f"git status --porcelain -- 'docs/observations/*-{self.locale}-*-census.json'",
                        self.repo, capture=True)
        if code:
            raise Refusal("rebind", "cannot check for replaced observation records")
        return any(line[:2].strip() == "M" for line in text.splitlines())

    # -- the run ----------------------------------------------------------------------------------
    def refile(self, command):
        """Ingest the same immutable snapshot whose unresolved steps we report."""
        def ingest(path):
            self.step("census", f"{command} {shlex.quote(path)} --write --confirm --require-current")

        if self.dry_run:
            ingest(self.evidence)
            return
        doc = census_evidence.load(self.evidence)
        self.replay = locale_holds.fingerprint(doc)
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

    def measure(self):
        py = shlex.quote(sys.executable)
        loc = shlex.quote(self.locale)
        if self.evidence:
            self.refile(f"{py} Scripts/observations/label-census.py ingest {loc}")
        else:
            self.step("census", f"{py} Scripts/observations/label-census.py run {loc} --write --confirm --require-current")
            self.atlas()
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
        # An accepted replacement can release the last citation to an older walk.
        self.step("reclassify", f"{py} Scripts/observations/census_pack.py prune --repoint && "
                                f"{py} Scripts/check-policy-literals-against-canon.py --reclassify && "
                                f"{py} Scripts/logic_canon.py build && {py} Scripts/locale_labels.py --write")
        self.step("ratchet", f"{py} Scripts/check-observation-ratchets.py --rebaseline "
                             + shlex.quote(f"{self.locale} re-read on the declared Logic: readings "
                                           f"measured or held by locale_campaign.py"))
        tree = self.checked_tree()
        self.step("checks", "Scripts/observations/locale-checks.sh")
        self.gather(navigation_labels, text)
        return self.commit_checked(tree)

    def atlas_inputs(self):
        """The probe binary and baseline directory, or a reason naming what is missing.

        LOGIC_MCP_ATLAS_BASELINES wins; otherwise the newest Tests/Fixtures/AX track-header and
        control-bar documents for this locale's language are copied into a private directory.
        """
        binary = next((os.path.join(self.repo, ".build", kind, "LogicProMCP") for kind in ("release", "debug")
                       if os.access(os.path.join(self.repo, ".build", kind, "LogicProMCP"), os.X_OK)), None)
        if binary is None:
            return None, None, "no LogicProMCP binary at .build/release/LogicProMCP (swift build -c release)"
        baselines = os.environ.get("LOGIC_MCP_ATLAS_BASELINES")
        if baselines:
            return binary, baselines, None
        fixtures = Path(self.repo, "Tests", "Fixtures", "AX")
        language = self.locale.split("-")[0]
        chosen = [sorted(fixtures.glob(f"logic-*-desktop-{language}-{scope}.json"))[-1:]
                  for scope in ("track-headers", "control-bar")]
        if not all(chosen):
            return binary, None, (f"no atlas baselines for {self.locale}: set LOGIC_MCP_ATLAS_BASELINES "
                                  f"(Tests/Fixtures/AX has no {language} track-headers and control-bar pair)")
        directory = tempfile.mkdtemp(prefix="lpm-atlas-")
        for [path] in chosen:
            shutil.copy(path, directory)
        return binary, directory, None

    def atlas(self):
        """#1921: diff the live UI against the atlas baselines and name the operations to re-measure.

        The operations come from `AtlasQualification.remeasure` in the product, which reads the
        selector -> operation table in UIDriftReport.swift; nothing here keeps its own copy.
        A diff that could not run is a HOLD naming what is missing, never a silent PASS.
        """
        binary, baselines, missing = (None, None, None) if "atlas" in self.plan else self.atlas_inputs()
        if missing:
            self.out(f"== atlas: {missing}")
            self.facts.update(atlas="not_run", atlas_missing=missing)
            return
        command = (f"LOGIC_MCP_ATLAS_BASELINES={shlex.quote(baselines)} {shlex.quote(binary)} --probe-atlas-diff"
                   if binary else None)
        text = self.step("atlas", command, ok=(0, 1))
        start = text.find("{")
        try:
            probe = json.loads(text[start:]) if start >= 0 else {}
        except ValueError:
            probe = {}
        self.facts["atlas"] = probe.get("outcome", "unreadable")
        remeasure = probe.get("remeasure")
        if self.facts["atlas"] != "diffed" or not isinstance(remeasure, dict):
            if not self.dry_run:
                self.facts["atlas_missing"] = (f"the atlas diff did not run ({self.facts['atlas']}"
                                               + (f": {probe['reason']}" if probe.get("reason") else "") + ")")
            return
        self.facts["remeasure"] = sorted(remeasure)
        for operation in sorted(remeasure):
            self.out(f"REMEASURE {operation}  ({', '.join(remeasure[operation])})")

    def run(self):
        try:
            if self.evidence and self.navigate:
                raise Refusal("precheck", "--from-evidence cannot drive live navigation")
            self.clean()
            self.start_commit = "HEAD" if self.dry_run else self.head()
            self.start_ref = None if self.dry_run else self.current_ref()
            if not self.evidence:
                self.precheck()
                self.lock()
            self.prepare_branch()
            if not self.evidence:
                self.step("switch", f"Scripts/observations/locale-switch.sh {shlex.quote(self.locale)}")
            with self.writing():
                commit = self.measure()
                # The drift agent can retain only verified edges. A refused
                # preflight must not add an unowned parent to its next retry.
                if not self.push:
                    self.preflight(commit)
            self.adopt(commit)
            self.facts["pushed"] = False
            if self.push:
                self.preflight(commit)
                self.publish(commit, self.start_ref if "push" not in self.plan and not self.dry_run else None)
        except Refusal as refusal:
            self.facts.update(reason=refusal.reason, failed_step=refusal.step, pushed=self.facts.get("pushed", False))
            return refusal.result
        except Exception as error:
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
        if self.facts.get("atlas_missing"):
            self.facts["reason"] = self.facts["atlas_missing"]
            return "HOLD"
        if self.facts.get("remeasure"):
            self.facts["reason"] = (f"{len(self.facts['remeasure'])} operation(s) need re-measurement "
                                    f"after selector drift: " + ", ".join(self.facts["remeasure"]))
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

    def gather(self, navigation_labels, regeneration):
        """Report the final coverage and the readings the original navigation actually made."""
        if self.dry_run:
            return
        try:
            projection = self.projection()
            if navigation_labels is not None:
                verify_roles(navigation_labels, projection)
            inputs = observed_inputs(self.repo, self.locale, projection["logic"])
            if self.evidence and "census" not in self.plan:
                if self.replay not in inputs["evidence"].values():
                    raise ValueError("regeneration did not use the replayed capture")
            elif "census" not in self.plan:
                captured = {name.removeprefix("docs/observations/") for name, status in self.dirty().items()
                            if name.endswith(f"-{self.locale}-navigation-free.census.jsonl") and "D" not in status}
                if len(captured) != 1 or not captured.issubset(inputs["evidence"]):
                    raise ValueError("regeneration did not use this campaign's menu census")
            self.facts.update(summary(self.locale, projection, locale_holds.load(self.repo), inputs))
            receipts = [line for line in regeneration.splitlines() if line.startswith("HOLDS_SHA256=")]
            if receipts != ["HOLDS_SHA256=" + self.facts["holds_sha256"]]:
                raise ValueError("the persisted holds differ from the final regeneration decision")
            if self.navigate:
                self.facts["navigation_gaps"] = self.navigation(navigation_labels)
        except (OSError, ValueError, KeyError, TypeError) as error:
            raise Refusal("report", f"cannot verify the campaign result: {error}") from error

    def publish(self, commit, ref):
        """Send the exact checked commit and confirm the destination, including for a standalone run."""
        def verify_source():
            if ref and (self.head() != commit or self.current_ref() != ref):
                raise Refusal("push", "the campaign branch or HEAD changed after the checks")

        verify_source()
        self.step("lfs", f"git lfs push origin {commit}")
        if ref:
            try:
                verify_remote_evidence(self.repo, commit)
            except (OSError, ValueError) as error:
                raise Refusal("lfs", str(error)) from error
        verify_source()
        destination = shlex.quote(ref or "HEAD")
        self.step("push", f"git push origin {commit}:{destination}")
        if ref:
            code, saved = sh(f"git ls-remote --refs --exit-code origin {destination}", self.repo, capture=True)
            if code or saved.rstrip("\n") != f"{commit}\t{ref}":
                raise Refusal("push", "the remote branch could not be verified at the checked commit")
        self.facts["pushed"] = not self.dry_run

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
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("locale", choices=LOCALES)
    for name in ("--dry-run", "--no-push", "--navigate"):
        parser.add_argument(name, action="store_true")
    for name in ("--branch", "--from-evidence"):
        parser.add_argument(name, action="append")
    try:
        args = parser.parse_args(argv)
        for values in (args.from_evidence, args.branch):
            if values is not None and (len(values) != 1 or not values[0].strip()):
                parser.error("a branch or evidence argument requires one nonempty value")
    except SystemExit:
        print(result_line("FAIL", {"locale": argv[0] if argv else None,
                                   "reason": f"usage: locale-campaign.sh <{'|'.join(LOCALES)}>"}))
        return 1
    campaign = Campaign(args.locale, repo=os.environ.get("LPM_CAMPAIGN_REPO") or REPO,
                        dry_run=args.dry_run, push=not args.no_push, navigate=args.navigate,
                        evidence=args.from_evidence[0] if args.from_evidence else None,
                        branch=args.branch[0] if args.branch else None)
    result = campaign.run()
    print(result_line(result, campaign.facts))
    return {"PASS": 0, "HOLD": 10, "FAIL": 1}[result]


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
