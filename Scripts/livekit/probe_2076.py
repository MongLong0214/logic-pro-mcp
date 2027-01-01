#!/usr/bin/env python3
"""#2076, #2077: Compressor ratio, attack, release, makeup and knee through set_param_verified, each value
read back by get_param_verified and by this probe in Logic's own Controls view.

Run under LIVE.lock, no open documents. --no-surface: without the OSC control surface."""
import sys

from probe_299 import apply, call, controls_rows, independent, insert_ref, physical, require, run

surface = "--no-surface" not in sys.argv
if not surface:
    sys.argv.remove("--no-surface")

# param: the row's label, the unit, lowest, highest, a middle step, a value between two steps and those two
ROWS = {
    "ratio": ("Ratio", ":1", 1, 30, 4.1, 4, ("3.9", "4.1")),
    "attack": ("Attack", "ms", 0, 200, 15, 100, ("98", "101")),
    "release": ("Release", "ms", 5, 5000, 210, 500, ("490", "520")),
    "makeup": ("Make Up", "dB", -20, 50, -3.5, 3.2, ("3", "3.5")),
    "knee": ("Knee", "none", 0, 1, 0.7, 0.75, ("0.7", "0.8")),
}
ROUNDS = ("low", "high", "middle")
points = [f"{param}-{what}" for param in ROWS for what in (*ROUNDS, "between", "undo")] + ["raw", "unit"]
points += ["list", "list-answer"] if surface else []


def measure(it, check):
    call(it, "plugins.insert_verified", track=0, insert=1, plugin="Compressor", expected_name=it.names["track0"],
         mode="duplicate_applyback", project_expected_path=str(it.copy))
    ref = insert_ref(it, 1)

    def params(param, value, unit):
        wanted = dict(target_ref=ref, plugin="Compressor", param=param, value=value, mode="duplicate_applyback",
                      project_expected_path=str(it.copy))
        return dict(wanted, unit=unit) if unit else wanted

    def shown(param, text):
        return physical(ROWS[param][0], text, ROWS[param][1])

    def write(param, value, unit, over_osc=surface):
        reply = call(it, "plugins.set_param_verified", **params(param, value, unit))
        require(reply.get("state") == "A" and (reply.get("write_source") == "ax_controls_view_slider_bare") != over_osc, reply)
        return reply

    def read(param):
        return call(it, "plugins.get_param_verified", target_ref=ref, param=param)["observed_display"]

    def looked():
        """param: (slider step, the number Logic shows), read by this probe in the Controls view."""
        found, rows = controls_rows(it, *(row[0] for row in ROWS.values())), {}
        for param, row in ROWS.items():
            (one, first), (other, second) = found[row[0]]
            require(one == other and bool(first) != bool(second), (param, found[row[0]]))
            rows[param] = (one, shown(param, first or second))
        return rows

    start = looked()
    for index, name in enumerate(ROUNDS):
        done = []
        for param, row in ROWS.items():
            with independent(it, f"{param}-{name}"):
                wanted = row[2 + index]
                reply = write(param, wanted, row[1])
                require(abs(shown(param, reply["observed_display"]) - wanted) < 1e-6, reply)
                require(abs(shown(param, read(param)) - wanted) < 1e-6, (param, wanted))
                done.append(param)
        rows = looked()
        for param in done:
            with independent(it, f"{param}-{name}"):
                check(f"{param}-{name}", abs(rows[param][1] - ROWS[param][2 + index]) < 1e-6, (param, rows[param]))

    def refused(param, value, unit, *words):
        reply, error = it.call("plugins.set_param_verified", params(param, value, unit))
        require((error or reply.get("state") == "C") and not reply.get("write_attempted")
                and all(word in str(reply) for word in words), reply)

    held, asked = rows, []
    for param, row in ROWS.items():
        with independent(it, f"{param}-between"):
            refused(param, row[5], row[1], " and ".join(row[6]))
            asked.append(param)
    after = looked()
    for param in asked:
        with independent(it, f"{param}-between"):
            check(f"{param}-between", after[param] == held[param], (held[param], after[param]))

    # A slider step has its own unit and never reaches the surface; without a unit the number is
    # Logic's own where the surface writes it, and refused where it could be either.
    with independent(it, "raw"):
        reply = write("ratio", 20, "raw_ax_value", over_osc=False)
        require(reply["observed_normalized"] == 20 and shown("ratio", reply["observed_display"]) == 2.2, reply)
        seen = looked()["ratio"]
        check("raw", seen == (20, 2.2), seen)
    with independent(it, "unit"):
        if surface:
            write("ratio", 8, None)
            seen = looked()["ratio"]
            check("unit", seen[1] == 8, seen)
        else:
            refused("ratio", 8, None, "needs a 'unit'")
            seen = looked()["ratio"]
            check("unit", seen == (20, 2.2), seen)

    for param in ROWS:
        with independent(it, f"{param}-undo"):
            write(param, start[param][1], ROWS[param][1])
    end = looked()
    for param in ROWS:
        with independent(it, f"{param}-undo"):
            check(f"{param}-undo", end[param][1] == start[param][1], (start[param], end[param]))

    if surface:
        # A list is put back; what set_param_verified moved since stays and is named.
        with independent(it, "list"):
            apply(it, ref, "list", changes=[dict(param=p, value=r[4], unit=r[1]) for p, r in ROWS.items()])
            write("knee", 0, "none")
            # The undo names what moved since and does not call the whole restored (docs/API.md, scope and ownership).
            answer = it.call("plugins.undo_parameters_verified", dict(target_ref=ref, idempotency_key="list"))[0]
            rest = answer["restoration"]
            check("list-answer", answer["state"] == "C" and rest["outcome"] == "partially_restored"
                  and sorted((e["param"], e["status"]) for e in rest["entries"]) ==
                  [("Knee", "also_changed"), ("makeup", "restored"), ("ratio", "restored"), ("release", "restored")], answer)
            rows = looked()
            check("list", rows["knee"][1] == 0 and all(rows[p][1] == start[p][1] for p in ROWS if p != "knee"), rows)


if __name__ == "__main__":
    raise SystemExit(run(points, measure, timeout=1300, surface=surface))
