# Aligning a Logic MIDI export with local WAVs

Use a complete export of a separate project copy. Keep the supplied Logic project, its original MIDI and the reference folder read-only. The host must bind independent region and conductor observations to the copy before claiming a match. The offline analysis below never opens or saves Logic.

## Inputs

`Scripts.score_performance.align.align_folder(folder, expected, data, baseline, tool, **roles)` takes a local folder, its retained digest from #1751, the exported MIDI bytes, the observed copy binding and the path of the MIDI helper. Use the same role options as the input validator. The validator runs again after analysis. The full mix supplies timing. Only included instruments may bind to tracks.

The baseline contains distinct original and copy identities in `source` and `project`, the copy’s unsigned 64-bit project `epoch`, the SHA-256 of the MIDI bytes in `export` and one `tracks` row per exported music track. Each row carries the zero-based index of the original file chunk in `slot`, the epoch, region and strip identities, the associated instrument part and optionally its musical role. A single-track format 0 file uses slot 0. In format 1, three conductor chunks put the first music track at slot 3. The report retains the original slot and gives the new format 1 position in `output_slot`. Named rests keep their slots, including those with a channel prefix. Bind controller-only lanes to the part they accompany. Each included part still needs a played note. The current adapter expects a consolidated region per track. An incomplete export or an ambiguous identity blocks analysis. The report’s `bindings` maps every active slot to its region, strip, part, epoch, exchange name and output slot. Rebinding a pedal strip changes the report digest even when the MIDI bytes stay identical.

`ScoreReadback.compareRegion` and `compareTempo` provide diagnostic comparisons. Identical values return `equalUnverified`. The Event List needs a separately bound expected sequence and the conductor needs a project-bound observation. The current release readers cannot establish this proof. File round trips and caller-supplied complete snapshots cannot qualify a project.

## Clock and edits

The estimator compares the WAV attacks in both channels with the quarter-note distances in the MIDI. It measures each bar between independently accented downbeats. A pickup extends the first tempo back to the audio origin. Tempo changes are measured in integer microseconds per quarter. A three-quarter span requires evidence about its interior accents to distinguish 3/4 from 6/8. Each pulse used to infer grouping must also have a witness in the mix. The estimator rejects insufficient pulses, missing attacks, unsupported groupings and unresolved accent patterns. It currently requires at least three observed downbeats, a clear per-part onset correspondence and tempo changes at bar lines.

The parser reads each event’s delta directly from its MIDI chunk, including unknown metadata, and cross-checks channel messages with Mido. When the first attack falls between analysis hops, the clock uses the first active sample in the detection window. Same-tick triggers retain their source start and end ticks. The separate `analysis_end_frame` may include the decay of a uniquely matched acoustic note. A trigger without a decay witness gets one analysis frame. Reports number MIDI channels from 1 to 16. Both writers preserve channel status for notes, bends and controllers.

For the optional source import, pass original MIDI bytes to `source_notes` and `Tempo.source`. An already decoded Mido object containing unknown metadata fails with `raw_smf_required` because the original time delta is unavailable. Controller-only streams are carried alongside notes as `ControlLane` values. The report lists their exported track and channel separately from the acoustic note count.

The output is a new format 1 file and a private report. The conductor combines shared metadata and carries explicit tempo and meter events. Repeated identical clock metadata from multiple chunks is permitted on input. Conflicting simultaneous values fail validation. An offset region can carry its name before the first channel event. The exchange name moves to tick zero while the instrument metadata and channel events retain their positions. Event order, repeated notes, controls, pitch bends and releases in music tracks remain unchanged. Ambiguous display names receive unique exchange aliases bound to slots. The report retains the original export hash, source event indices, exact frame and quarter positions, section occurrences, voice assignments and timing errors.

A pitch or coverage discrepancy marks the score incomplete and identifies the affected part. Later correction operates on a new project version. An unresolved score cannot qualify a render. When retaining a render receipt, store `digest(manifest)` in its `alignment` field after all bindings have been added. Keep the receipt digest independently. Verification requires explicit completion, empty diagnostics and both original digests. The timeline determines the required number of bars, including a pickup and any partial final bar. Recomputing the retained digest from an untrusted report would defeat this check. The independent export comparison checks all event bytes, duplicate counts and positions within one output tick, allowing only metronome hints to differ in meter events.

## Offline reproduction

```sh
set -eu
umask 077
work="$(mktemp -d)"
export SCORE_IO="$work/score-io"
python3 -m venv "$work/env"
"$work/env/bin/python" -m pip install --only-binary=:all: -r Scripts/score_performance/requirements.txt
HEAVY_MAX_GB=8 heavy swiftc -parse-as-library Sources/LogicProMCP/MIDI/SMFReader.swift \
  Sources/LogicProMCP/MIDI/SMFWriter.swift Scripts/score_performance/check_smf.swift -o "$SCORE_IO"
HEAVY_MAX_GB=8 heavy "$work/env/bin/python" -m unittest Scripts.test_align_project Scripts.test_score_performance
HEAVY_MAX_GB=8 heavy swift test -j 2 --filter 'SMFPerformanceTests|SMFReaderTests|SMFWriterTests'
```

The synthetic tests remove tempo and meter metadata and exercise pickup timing, repeated markers, a tempo and meter change, ambiguous accents and a wrong octave. A separate test re-encodes 960 PPQ at 480 PPQ using Mido. An independent parser test cannot establish a Logic export or a passing sound measurement.
