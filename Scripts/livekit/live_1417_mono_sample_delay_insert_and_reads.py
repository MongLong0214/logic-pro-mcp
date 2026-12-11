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
Create a mono audio track and insert Gain and Sample Delay with `configuration: "mono"`; require the
Sample Delay reply to be State A on the Mono row with the inventory naming the same slot. Then read
`phase_invert`, `gain` and `delay`, each from a fresh server, and require State A with the editor
closed. On a non-English Logic the mono request needs #1708; without it the insert is refused and
this harness fails rather than choosing another leaf.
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
#: The Mono row of the insert menu in every language Logic ships, as AXLocalePolicy.pluginFormatMono
#: holds it. A leaf outside this set (Mono->Stereo, Dual Mono) is a different instance format.
MONO_ROW = {"Mono", "모노", "モノラル", "单声道", "單聲道"}


def tracks(d):
    d.tool("logic_system", "refresh_cache")
    return [t for t in d.resource("logic://tracks").get("data", []) if isinstance(t, dict)]


d = E.Driver()
try:
    created = d.tool("logic_tracks", "create_audio") or {}
    rows = [t for t in tracks(d) if t.get("name") == created.get("observed_track_name")]
    track = rows[0]["id"] if len(rows) == 1 else None
    inserted = {}
    for name in PLUGIN_IDS:
        if track is not None:
            inserted[name] = d.tool("logic_mixer", "insert_plugin", {
                "track": track, "plugin": name, "configuration": "mono", "confirmed": True}) or {}
    inventory = (d.tool("logic_plugins", "get_inventory", {"track": track}) or {}) if track is not None else {}
finally:
    d.close()

rows = [row for row in inventory.get("plugins") or [] if isinstance(row, dict)]
refs = {row.get("plugin_id"): row.get("plugin_insert_ref") for row in rows}
slots = {row.get("plugin_id"): row.get("insert") for row in rows}

# Each read in its own server process: the report concerned the first read after a server start.
reads = {}
for plugin, param in (("Gain", "phase_invert"), ("Gain", "gain"), ("Sample Delay", "delay")):
    ref = refs.get(PLUGIN_IDS[plugin])
    if not ref:
        reads[param] = None
        continue
    d = E.Driver()
    try:
        reply = d.tool("logic_plugins", "get_param_verified", {"target_ref": ref, "param": param}) or {}
    finally:
        d.close()
    reads[param] = [reply.get("state"), reply.get("observed_display"), reply.get("editor_close_observed")]

sd = inserted.get("Sample Delay") or {}
reading = {"track": track,
           "insert_states": {k: v.get("state") for k, v in inserted.items()},
           "menu_leaf_chosen": {k: v.get("menu_leaf_chosen") for k, v in inserted.items()},
           "sample_delay_reply_slot": sd.get("slot"),
           "sample_delay_inventory_slot": slots.get(PLUGIN_IDS["Sample Delay"]),
           "sample_delay_observed": sd.get("observed_plugin_name"),
           "reads": reads}

ev.falsifiable(
    "1417/mono-sample-delay-inserts",
    lambda o: (o["insert_states"].get("Sample Delay") == "A"
               and o["menu_leaf_chosen"].get("Sample Delay") in MONO_ROW
               and o["sample_delay_reply_slot"] is not None
               and o["sample_delay_reply_slot"] == o["sample_delay_inventory_slot"]),
    reading,
    {"insert_states": {"Gain": "A", "Sample Delay": "B"}, "sample_delay_observed": "SmpleDly",
     "sample_delay_inventory_slot": None,
     "note": "the v3.20.3 reading: readback_mismatch, insert rolled back"},
    "insert_plugin with Sample Delay and configuration mono answers State A on the Mono row, and "
    "the inventory shows Sample Delay at the slot the reply names",
    mutation="remove the Sample Delay entry from AccessibilityChannel.slotDisplayNames",
)

ev.check("1417/mono-reads-close-their-editors",
         len(reads) == 3 and all(v is not None and v[0] == "A" and v[2] is True for v in reads.values()),
         "phase_invert, gain and delay, each from a fresh server, answer State A with "
         "editor_close_observed true",
         f"reads={reads}", None)

out = ev.write()
print(__doc__)
sys.exit(0 if E.is_clean(out) else 1)
