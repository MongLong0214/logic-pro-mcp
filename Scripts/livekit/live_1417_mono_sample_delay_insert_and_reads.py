"""Live proof that a mono Sample Delay inserts and that mono Gain / Sample Delay reads close their editors.

Usage:  LPM_EVIDENCE_ROOT=/abs/path/outside/repo \
        python3 live_1417_mono_sample_delay_insert_and_reads.py <worktree> <full-40-char-head-sha>

Needs an open disposable project (the qualification fixture qualifies). It adds one mono audio track.

WHAT WAS WRONG
--------------
Logic labels a Sample Delay insert slot `SmpleDly`. Measured 2026-12-08 on Logic 13.0 (7801), ko-KR,
v3.20.3: `insert_plugin` with Sample Delay on a mono strip mounted the plug-in, read the slot back as
`SmpleDly`, answered State B `readback_mismatch` and rolled the insert back.

WHAT THIS CHECKS
----------------
Create a mono audio track, insert Gain and Sample Delay with the strip's mono menu leaf (the first
leaf a refusal offers when the English one is not on the menu), then read `phase_invert`, `gain` and
`delay` and require State A with the editor closed after each read.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import evidence as E  # noqa: E402

if len(sys.argv) < 3 or len(sys.argv[2]) != 40:
    print(__doc__)
    sys.exit(1)

WT, HEAD = os.path.abspath(sys.argv[1]), sys.argv[2]
E.REPO = WT
E.BIN = f"{WT}/.build/release/LogicProMCP"
ev = E.Evidence(HEAD, os.environ["LPM_EVIDENCE_ROOT"], surface="non_ui")
PLUGIN_IDS = {"Gain": "logic.stock.effect.gain", "Sample Delay": "logic.stock.effect.sample_delay"}


def tracks(d):
    d.tool("logic_system", "refresh_cache")
    return [t for t in d.resource("logic://tracks").get("data", []) if isinstance(t, dict)]


def insert(d, track, name):
    reply = d.tool("logic_mixer", "insert_plugin",
                   {"track": track, "plugin": name, "configuration": "Mono", "confirmed": True}) or {}
    offered = reply.get("menu_leaf_offered") or []
    if reply.get("state") == "C" and offered:
        reply = d.tool("logic_mixer", "insert_plugin",
                       {"track": track, "plugin": name, "configuration": offered[0], "confirmed": True}) or {}
    return reply


d = E.Driver()
reads = {}
try:
    created = d.tool("logic_tracks", "create_audio") or {}
    rows = [t for t in tracks(d) if t.get("name") == created.get("observed_track_name")]
    track = rows[0]["id"] if len(rows) == 1 else None
    inserted = {name: insert(d, track, name) for name in PLUGIN_IDS} if track is not None else {}
    inventory = d.tool("logic_plugins", "get_inventory", {"track": track}) or {} if track is not None else {}
    refs = {row.get("plugin_id"): row.get("plugin_insert_ref") for row in inventory.get("plugins") or []
            if isinstance(row, dict)}
    for plugin, param in (("Gain", "phase_invert"), ("Gain", "gain"), ("Sample Delay", "delay")):
        ref = refs.get(PLUGIN_IDS[plugin])
        reply = d.tool("logic_plugins", "get_param_verified", {"target_ref": ref, "param": param}) or {} if ref else {}
        reads[param] = [reply.get("state"), reply.get("observed_display"), reply.get("editor_close_observed")]
finally:
    d.close()

reading = {"track": track, "insert_states": {k: v.get("state") for k, v in inserted.items()},
           "sample_delay_observed": (inserted.get("Sample Delay") or {}).get("observed_plugin_name"),
           "reads": reads}

ev.falsifiable(
    "1417/mono-sample-delay-inserts",
    lambda o: o["insert_states"].get("Sample Delay") == "A",
    reading,
    {"insert_states": {"Gain": "A", "Sample Delay": "B"}, "sample_delay_observed": "SmpleDly",
     "note": "the v3.20.3 reading: readback_mismatch, insert rolled back"},
    "insert_plugin with Sample Delay on a mono strip answers State A",
    mutation="remove the Sample Delay entry from AccessibilityChannel.slotDisplayNames",
)

ev.check("1417/mono-reads-close-their-editors",
         all(v[0] == "A" and v[2] is True for v in reads.values()) and len(reads) == 3,
         "phase_invert, gain and delay each answer State A with editor_close_observed true",
         f"reads={reads}", None)

ev.write()
print(__doc__)
