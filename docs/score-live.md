# Reproduce the live qualification

Hosted CI skips the live comparison. Its process-timeout and note-validation tests run offline. The release lane in `Tests/not-run-on-hosted.json` runs the exact isolated test under `LOGIC_PRO_MCP_RUN_LIVE_QA=1`. Its child creates fresh evidence and the parent requires a successful exit. Only that single parent with the exact release filter may wait for its own driver. Other test bundles and servers still block capture. The launcher must provide the live lock for the entire test. Local offline scoring can also reuse a completed receipt with `LOGIC_SCORE_E2E_DIR` and the independent `LOGIC_SCORE_E2E_SHA256` emitted by that successful run.

The live fixture uses the Korean interface on the build supported by `AXLocalePolicy`. Run it from the repository root through the host's exclusive Logic launcher with Python 3, PyObjC, mido and soundfile. The launcher supplies an absolute `LPM_LIVE_LOCK` path. The live verifier refuses concurrent servers or test bundles. Set `LOGIC_RUN` to that launcher and `PRIVATE_OUTPUT` to an existing private output directory outside the checkout. The generator creates its own subdirectory. It prints that path locally, so keep the log private.

```sh
set -eu
umask 077
python3 -m unittest Scripts.verify.live.tests.test_score_reopen
log=$(mktemp "$PRIVATE_OUTPUT/run.XXXXXXXX")
HEAVY_MAX_GB=8 heavy "$LOGIC_RUN" 1749 normal -- \
  python3 -m Scripts.verify.live.score_reopen --output-root "$PRIVATE_OUTPUT" > "$log" 2>&1 || exit 1
LOGIC_SCORE_E2E_DIR=$(sed -n 's/^LOGIC_SCORE_E2E_DIR=//p' "$log")
test -n "$LOGIC_SCORE_E2E_DIR" && test -f "$LOGIC_SCORE_E2E_DIR/complete.json" || exit 1
LOGIC_SCORE_E2E_SHA256=$(sed -n 's/^LOGIC_SCORE_E2E_SHA256=//p' "$log")
test -n "$LOGIC_SCORE_E2E_SHA256" || exit 1
export LOGIC_SCORE_E2E_DIR LOGIC_SCORE_E2E_SHA256
HEAVY_MAX_GB=8 heavy swift test -j 2 --filter ScoreReopenTests
```

The driver creates a two-part, four-bar MIDI file at 125 BPM. It verifies the exported notes, expression boundaries, instruments and tempo, then compares the complete MIDI exports across a save, close and reopen. It expects the factory patches Studio Grand and Epic Cloud Formation. The project needs an interleaved 24-bit WAVE output at 44.1 kHz, with no dither, normalization, additional formats or automatic tail. The driver verifies the format and temporarily selects offline mode and normalization off.

Each take consists of the mix and two isolated bounces. After two unchanged takes, the driver reopens the saved project for each edit. The lead occupies only bar 2. The edits raise its note by a semitone, delay it by 30 ms, reduce its velocity from 96 to 76, replace its instrument with Solid Soul Electric Bass or mute its strip. The verifier freezes the first take, checks the second, and requires the expected failure in bar 2 for each edit while the bass still passes. It writes the reference and reports beside the audio. Before closing each project, the driver restores the original bounce options with a separate unscored render and reads them again in a fresh dialog. It also reopens general settings to verify the project policy. Any unresolved setting or project appears in `cleanup.json` and fails the run. Only a clean run with a released lock publishes `complete.json` and prints the directory. The child hashes the precise MIDI bytes that it parsed, pairs notes by channel and pitch, and compares those hashes again at publication. Swift checks the independent receipt digest, all file hashes, the cleanup result and the expected notes of each stage. Preserve the original digest outside the evidence directory for offline replay.

The driver checks both application and system-wide accessibility targets before posting a click to the intended process. An unconfirmed launch remains unresolved until the private document is verified and closed. Each output restoration attempt has its own filename. Opening a document is limited to 15 seconds for the launcher and 40 seconds for the window. At 900 seconds the child attempts cleanup. The parent limits the wait to 1,200 seconds plus a 240-second shutdown allowance and up to five seconds to reap a stopped process. A timeout fails qualification.

Several measures can fail on the same edit. This fixture tests detection and location. It does not isolate a unique cause or establish sensitivity to smaller edits such as five velocity units or a 10 ms note shift.
