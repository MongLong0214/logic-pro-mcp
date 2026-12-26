#!/usr/bin/env python3
"""Under logic-run.sh, Logic running with no project. Exercise #291 in the current locale.
A supplied binary can diagnose rows, never attest a build or qualify a batch.
"""
import argparse
import contextlib
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
from types import SimpleNamespace

from recipe_runner import Live, REPO

sys.path.insert(0, str(REPO / "Scripts/verify"))
import runner_live
from runner_live import engine, fixture, live_locale, runner


class Deadline(BaseException):
    pass


def expired(*_):
    raise Deadline("probe time limit")


def measure(it, spec):
    class Campaign(runner_live.LiveLifecycle):
        def reading(self, lproj):
            return live_locale.reading(lproj, str(it.copy))

        def reset(self, ctx):
            # The full campaign can restart Logic. This spot check owns a copy only.
            return {"confirmed": False, "cause": "fixture drifted, stopping before another row"}

        def problems(self, ctx, when):
            dirt = super().problems(ctx, when)
            if not owned():
                dirt.append({"kind": "lost fixture ownership"})
            return dirt

        def start(self, ctx, env):
            self.server = runner_live.mcp.Server(it.binary, env=env, stderr_dir=str(it.out))
            session = runner_live.McpSession(self.server)
            self.own_pids.add(session.pid)
            return session

    def owned():
        docs = live_locale.open_documents()
        return (live_locale.others_than(str(it.copy), docs) == []
                and any(row["outcome"] == "document" for row in docs["value"])
                and it.read_document_count() == 1)

    life = Campaign(sidecars=str(it.out))
    lp = life.current_locale()
    if lp is None or runner.admit(spec, [lp]):
        raise RuntimeError("unknown locale or inadmissible spec")
    if not it.read_logic_running() or it.osa("get count of documents") != "0":
        raise RuntimeError("need Logic running with no documents")
    decl = runner.declaration(spec)
    fx = fixture.FIXTURES[decl["live"]]
    it.copy = it.out.resolve() / Path(fx["path"]).name
    it.pinned_document = str(it.copy)
    source = Path(os.environ.get("LPM_LOCALE_FIXTURE") or fx["path"]).resolve(strict=True)
    if not source.is_dir() or source.suffix != ".logicx" or source in it.copy.parents:
        raise RuntimeError("invalid campaign project")
    try:
        shutil.copytree(source, it.copy)
        fx["path"] = str(it.copy)
        subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=25)
        it.bring(it.L.LOGIC_BUNDLE)
        it.ready()
        if not owned() or not live_locale.in_locale(life.reading(lp)):
            raise RuntimeError("copy or locale not confirmed")
        fixture.ensure_mixer(lp)
        entry = dict(spec=spec, decl=decl, built=SimpleNamespace(path=it.binary))
        run, _ = runner.run_locale(life, entry, lp, False, {}, {})
        verdicts = engine.evaluate_run(spec, run, lp)
        print(json.dumps(dict(locale=lp, run=run, verdicts=verdicts), default=str), file=it.record)
        return verdicts
    finally:
        signal.alarm(80)
        if getattr(life, "server", None) and life.server.proc and life.server.proc.poll() is None:
            life.server.stop()
        if owned():
            it.close_own()
        if it.osa("get count of documents") != "0":
            raise RuntimeError("cleanup could not confirm closure, kept copy")
        if it.copy.exists():
            shutil.rmtree(it.copy)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    spec = json.loads((REPO / "docs/acceptance/291.json").read_text())
    verdicts, error = {}, None
    signal.signal(signal.SIGALRM, expired)
    signal.alarm(500)
    try:
        args.out.mkdir(parents=True)
        it = Live(args.binary, args.out, False)
        with it.record, (args.out / "runner.log").open("w") as log, contextlib.redirect_stdout(log):
            verdicts = measure(it, spec)
    except (Exception, Deadline) as exc:
        error = str(exc) or type(exc).__name__
    finally:
        signal.alarm(0)
    passed = 0
    for row in spec["rows"]:
        point = row["id"]
        result = verdicts.get(point, {})
        if not error and result.get("verdict") == "PASS":
            print("PASS", point)
            passed += 1
        else:
            reason = error or " ".join(result.get("reasons", [])) or "unreadable row"
            print("FAIL", point, " ".join(reason.split()))
    print(f"RESULT {passed}/{len(spec['rows'])}")
    return int(passed != len(spec["rows"]))


if __name__ == "__main__":
    sys.exit(main())
