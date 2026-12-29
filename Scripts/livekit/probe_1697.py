"""Run one bounded batch on recipe_runner.Live's disposable fixture. Repeat per locale."""
import argparse
import contextlib
import json
from pathlib import Path
import tempfile
import traceback

import recipe_runner as runner


# A dirty quit must own the process. Never insert these into a table batch.
QUIT = [dict(op="project.quit", case="saving_" + choice, gate=False, apart=True,
             params=dict(confirmed=True, saving=choice), refuse=dict(params=dict(confirmed=True)),
             read="reopened_mutes", expect={"is": muted}, undo=[])
        for choice, muted in (("yes", [0]), ("no", []))]


def run(args, operations, probe_rows=None):
    outcomes = {}
    try:
        args.out.mkdir(parents=True, exist_ok=False)
        with tempfile.TemporaryDirectory(dir=args.out) as tmp, (args.out / "run.log").open("w") as log:
            opts = argparse.Namespace(binary=args.binary, out=tmp, only=",".join(operations),
                                      release=False, typing=False, behind=False, limit=460)
            with contextlib.redirect_stdout(log), contextlib.redirect_stderr(log):
                if probe_rows is None:
                    runner.live(opts)
                else:
                    runner.live(opts, probe_rows=probe_rows)
            for name in ("records.jsonl", "results.json", "server.stderr"):
                path = Path(tmp) / name
                if path.exists():
                    path.rename(args.out / name)
        report = runner.read_result(args.out / "results.json")
        due = [runner.row_key(row) for row in runner.select_rows(
            probe_rows if probe_rows is not None else runner.read_table()["recipes"], ",".join(operations), False, report["locale"])]
        if (report["complete"] is not True or report["locale"] not in runner.LOCALES
                or report["sha256"] != runner.sha256(args.binary) or "error" in report
                or report["selected"] != due):
            raise ValueError(report.get("error", "incomplete or mismatched run"))
        records = []
        if due:
            with (args.out / "records.jsonl").open() as stream:
                records = [row for row in map(json.loads, stream) if "row" in row]
        if [row["row"] for row in records] != due:
            raise ValueError("missing or repeated row observations")
        for row in records:
            op = row["row"]
            if (report["results"][op] == row["verdict"] == "pass" and row["wrong"] == row["lost"] == []
                    and row["before"] is not None and row["after"] is not None):
                outcomes[op] = None
            else:
                outcomes[op] = " ".join(str((row["wrong"], row["lost"], row["before"], row["after"])).split())
    except (Exception, SystemExit) as error:
        source = traceback.extract_tb(error.__traceback__)[-1]
        outcomes = dict.fromkeys(operations, f"{Path(source.filename).name}:{source.lineno} " +
                                 (" ".join(str(error).split()) or "incomplete"))
    for point, error in outcomes.items():
        print(f"FAIL {point} {error}" if error else f"PASS {point}")
    passed = sum(value is None for value in outcomes.values())
    print(f"RESULT {passed}/{len(operations)}")
    return int(passed != len(operations))


def outstanding():
    commands, _ = runner.declared_commands()
    listed = {e["operation"] for e in json.loads(runner.LIST.read_text())["entries"]}
    return sorted((set(commands) & listed) - {row["op"] for row in runner.read_table()["recipes"]})


def batches():
    groups = [
        ["project.inspect_session", "mixer.get_output_verified", "mixer.set_output_verified",
         "mixer.get_input_bus_verified", "mixer.set_send_output_verified", "mixer.get_send_destination_verified"],
        ["mixer.get_send_bypass_verified", "mixer.set_send_bypass_verified", "mixer.set_send_level_verified",
         "mixer.set_send_mode_verified", "mixer.ensure_aux_bus_verified", "mixer.remove_aux_bus_verified"],
        ["mixer.set_input_bus_verified", "mixer.get_side_chain_verified", "mixer.set_side_chain_verified"],
        ["tracks.scan_library", "tracks.resolve_path", "tracks.set_instrument", "tracks.scan_plugin_presets"],
        ["transport.toggle_autopunch", "transport.rewind", "transport.fast_forward"],
        ["project.organize_plan", "project.plan_session_repair", "project.apply_session_repair"],
        ["midi.step_input"],
        ["tracks.create_audio", "tracks.create_instrument", "tracks.create_drummer", "tracks.create_external_midi"],
        ["transport.record", "transport.rewind_continuous", "transport.fast_forward_continuous"],
        ["plugins.plan_parameter_changes"],
        ["project.cleanup_apply"],
        ["tracks.set_color_verified", "project.set_tempo_event"],
        ["edit.select_all", "edit.paste", "edit.undo", "edit.redo"],
        ["plugins.get_host_parameter_manifest", "plugins.get_channel_eq_state_verified", "plugins.set_eq_band_verified"],
        ["plugins.get_parameters_verified", "plugins.apply_parameters_verified", "plugins.undo_parameters_verified"],
    ]
    covered = {op for group in groups for op in group}
    others = [runner.row_key(row) for row in runner.read_table()["recipes"] if runner.row_key(row) not in covered]
    return groups + [others[i:i+3] for i in range(0,len(others),3)]


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--quit", action="store_true", help="dirty quit, native restart and readback for each saving choice")
    mode.add_argument("--batch", type=int, choices=range(1, len(batches()) + 1), default=1)
    args = parser.parse_args()
    if args.quit:
        raise SystemExit(run(args, list(map(runner.row_key, QUIT)), QUIT))
    for op in outstanding():
        print(f"OUTSTANDING {op} missing live recipe")
    raise SystemExit(run(args, batches()[args.batch - 1]))
