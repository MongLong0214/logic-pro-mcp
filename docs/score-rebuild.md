# Rebuild an instrumental score

This experimental command estimates a tempo map and playable parts from local
audio. It writes MIDI, Sampler instruments and local audit data. The Logic
driver is under qualification. A zero exit status can include projects that
still need review. Keep the results private while reviewing the music.

## Install

Use Python 3.9–3.11 from the repository root. Install the pinned audio
dependencies in a virtual environment.

```sh
python3 -m venv .venv
. .venv/bin/activate
python3 -m pip install -r Scripts/score_rebuild/requirements.txt
export LPM_MODEL_DIR="$PWD/models"
```

Place these four files in the model directory. The command checks the model
digests in `meter.py` and `model.py` before inference. No audio leaves the
machine and no service credits are required.

| Local file | Source |
|---|---|
| `logmel.onnx`, `beat_this_small0.onnx` | [Beat This! ONNX conversion](https://huggingface.co/nilsbc/beat-this-onnx/tree/0d66b58ee1b3b42ec5e82334949626295f3ed82b) |
| `basic_pitch.onnx` | [Basic Pitch](https://github.com/spotify/basic-pitch) 0.4.0 ICASSP model, copy the bundled `nmp.onnx` under this name |
| `oaf_drums.onnx` | [Onsets and Frames drum model](https://huggingface.co/thebluescreen/oaf-drums-onnx) |

## Prepare a score

Give the command the mix WAV and a flat directory of aligned stem WAVs with
matching durations. Use descriptive names such as `Bass.wav`, `Guitar.wav`
and `Drums.wav`. Keep vocal tracks separate and label them clearly. A
mislabelled vocal can be scored as an instrument. Optional performances such
as `Guitar-1.mid` and `Guitar-2.mid` are compared to the corresponding audio.
The output should be a new directory outside all input folders.

```sh
python3 -B -m Scripts.score_rebuild Mix.wav Stems --output Work --prepare-only
```

The offline pass produces `Arrangement.mid`, an edit study, zone mappings,
instruments and a forecast. Inspect the region names and note ranges in a
MIDI editor. Predictions do not measure Sampler playback.

### Tempo, metre and bar lines

Tempo and bar lines are read from the mix, never from the supplied MIDI. The
grid may start with a pickup, change its tempo and change between 4/4, 3/4 and
6/8. Three refusals mean that the recording does not decide; each names the bars:

- `ambiguous_downbeat`: no beat stands out as the first of the bar, as in music
  that repeats every half bar.
- `ambiguous_half_time`: the pulse could as well be half or twice as fast.
- `ambiguous_metre`: a metre or tempo that does not last eight bars, such as one
  bar of 2/4, or 3/4 next to 6/8. Real ones are refused with the false ones.

A shuffle is written as 4/4 with triplets. 12/8 is not told apart from its
neighbours: it is written as pairs of 6/8, or when fast as 4/4 whose quarters are
the dotted beats. When a song puts its chord changes and its heaviest beat on the
third beat, that beat is taken for the first.

When a song is refused, or its bar lines are wrong, name the metres in a file
`metre.json` beside the mix:

```json
{"downbeats": {"1": 0.48, "2": 2.48}, "bars": {"1": "4/4", "17": "6/8", "25": "4/4"}}
```

`downbeats` gives the start of bars 1 and 2 in seconds, to about 0.05 s; bar 1 is
the first full bar, what comes before it is the pickup. `bars` names the bar at
which each metre begins: 2/4, 3/4, 4/4, 6/8, 9/8 or 12/8. Name a bar again where
only the tempo jumps; elsewhere it may drift but not jump. The bars are then taken
from the file, and their exact places from the recording.

The map is checked against the recording:

- `metre_map_contradicted`: the recording clearly has its first beats elsewhere.
- `metre_map_needs_times`: the places of some bars are not safe. Give the start of
  at least every fourth bar there. 12/8 always needs this.
- `metre_map_beyond_end`: a named bar does not exist.
- `invalid_metre_map`: the file cannot be read, its times are out of order, or it
  asks for an impossible tempo.

If you hear the song as you wrote it, overrule the first of these: time bars 1 and
2, every fourth bar and every bar named in `bars`, and add `"sure": true`. The bar
lines are then taken from the file alone, evenly between the timed bars. The other
refusals stay. The report and `summary.json` say under `metre` that the metre was
given by you and is NOT confirmed by the recording, and what the recording said.

In music that repeats every half bar the check cannot tell right from wrong and
follows the map.

`Transcription/correspondence.json` lists every supplied note with the score
row it became, or the reason it was dropped.
Unless the MIDI is taken as it is, each note also says how well the recording
supports it: `attack`, `pitch` and `confidence` from 0 to 1, `moved` in seconds
and `disagrees`. These values change no note. On made recordings they rank a
late, invented or wrong-key note below a right one in at least 99 % of pairs,
but a wrong drum piece in only 75 %: do not rely on them for that.

## Refine an exported MIDI performance

Use a combined file with named instrument tracks or a directory of individual
MIDI files. Supply the original mix for the bar grid and one aligned WAV per
instrument you want to rebuild. The command needs these WAVs to check attacks,
measure releases and build multisample instruments.

```sh
python3 -B -m Scripts.score_rebuild Mix.wav Stems --refine-midi Combined.mid --output Work --prepare-only
python3 -B -m Scripts.score_rebuild Mix.wav Stems --refine-midi Parts --output Work --prepare-only
```

Choose one export format per run. The command reserves exact name
matches before matching the remaining parts by instrument family.
For example, if you have both `Bass.wav` and `Upright Bass.wav`, a track
named `Upright Bass` leaves `Bass.wav` for `04 베이스` in either track order.
With multiple stems in one family, only a plain instrument label can
match by elimination. A name such as `Bass Take 2` needs an exact match.

The command merges channels within one named part and tracks with the
same name in a combined file. For a doubled key at the same onset it
retains the strongest attack and longest release.
The command excludes vocals and backing chorus, including named vocal
tracks inside a part file. A combined file with a single played track
can use its track name to identify the instrument. Competing files for
one stem or missing MIDI for an audible stem stop that song. For an
incomplete export or an empty MIDI folder, the `missing_midi_part`
receipt lists all uncovered audible stems in `missingMidi` and quiet
stems without notes in `belowThresholdWithoutMidi`. A per-part file
that parses but contains no playable notes leaves its stem uncovered.
Malformed MIDI still stops the song, even for a quiet stem. Supply the missing
parts and rerun the same batch to resume.

The command rechecks the MIDI folder before launching Logic and at completion.
Adding, removing or changing an input MIDI file invalidates the run.

A missing stem or one below −60 dBFS RMS puts the corresponding MIDI in
editing mode. It receives timing and density cleanup and a playable guide
instrument. The saved arrangement mutes these tracks. Isolated checks and
the separate edit study play them. Standard MIDI files retain their notes
and do not store Logic track mutes. A quiet stem without MIDI is listed in
the run log and has no track.

MIDI refinement creates one software-instrument track per part. Each track
routes directly to the output without a summing stack. The worker checks
the track order and rejects unexpected groups after reopening.

Active tracks target the RMS of their own stem after velocity fitting.
Check the measured levels in the reopened audit before judging the mix.
The mix WAV supplies timing only. The command freezes the unscaled
sum of all non-vocal stems as a floating-point `Accompaniment.wav` at the
mix sample rate outside the project. Its digest is in `summary.json`.
This reference may exceed unity. Keep it out of the playback path.

The reader converts the global tempo map to elapsed seconds before replacing
the grid. It asks each stem whether it sounds the supplied note (see
[Which supplied notes stay](#which-supplied-notes-stay)), and drops
out-of-range keys and control data. It never switches to a generated
transcription. Check the per-part decisions in `summary.json`.
For monophonic bass, `pitchCorrections` counts changes of one or two
semitones in either direction or one octave down. Only attacks confirmed
by the stem are eligible. After the first 30 ms, the command checks at
least eight 10 ms frames before the next note. A new pitch must rise
above the preceding sound, dominate at least 80% of frames and have at
least six times the supplied pitch's median strength. For octave errors,
a strong lower fundamental and its third harmonic together in at least
80% of frames also qualify. The command uses the corrected key to measure
release and velocity. A loud upper harmonic cannot move the bass up an octave.

`Draft MIDI` contains individual tracks before host verification. Omit
`--prepare-only` on the configured Logic worker to request the project and
reopened exports in `MIDI`. A batch row with a `midi` path uses the same mode.

Each matched instrument stays on one track and channel. Percussion uses
channel 10. Attacks within 8 ms and ten ticks of a straight or triplet
subdivision can move to that subdivision. For strings and synths, off-grid
positions use 120 steps per beat. These parts and effects can take longer
to reach full volume, so the command checks up to 280 ms of pitched energy
and only follows transients within 16 ms of the supplied attack.
Small length variations are
trimmed in units of 1/48 beat. Velocity targets use eight-unit steps,
bounded by the original sample layer and the minimum audible level.
If a kit needs more than 1.25 times its predicted RMS, the command moves
the velocities into the upper half of the range and shifts layer boundaries
with them. The selected samples stay the same. Peak reduction at a given
sample position applies to every strike that uses that layer. To reduce
velocity inversions, the command compares drum samples over the first
half-second, counting the silence after short hits. It trims a softer
layer if its RMS exceeds 1.25 times that of any harder layer on the same
key and round-robin cycle.

After reopening, the command compares each active track's isolated RMS
with its stem. If only level errors above 0.5 dB remain and every required
change falls between −12 and +6 dB, it keeps the first project and
`initial-audit.json`, then creates one fresh arrangement. It adjusts only
the affected track faders, checks their displayed levels before saving,
and repeats the reopen and bounce checks. The final `audit.json` records
the requested changes in `correctionDb` and the new measurements. A
remaining mismatch fails the audit. Muted guides stay muted.

The audit also subtracts every active solo from the reopened stereo mix
and records the largest absolute sample difference in `mixResidualPeak`.
Muted guides play in their own solo bounces only. A residual larger than
one 24-bit quantization step per active solo plus one for the mix fails
with `nonadditive_output`. Check for missing parts, audible guides or
shared output processing before relying on the level measurements.

A score line holds as many notes as Logic's Sampler plays at once, 16; beyond
that the quietest yields (`voiceLimit`). A part with more simultaneous notes
than human tracks have only gets a warning: `a7.json` names the measure, the
value and the human band under `warnings`, and no note is deleted for it.

### Which supplied notes stay

This rule is a candidate until the freeze of #1749. The stem decides by what
sounds, not by an attack: a tied note, a repeated note without a new attack
and a long decay stay.

- **Presence.** A note is dropped (`absent`) only when its own partials, those
  no other kept note covers, carry no more in its time than keys nobody
  supplied, although a quiet note of this part would have stood out there. The
  other stems' leak is measured and taken off first. What cannot be judged
  stays and is counted as `undecided`. A drum hit needs a rise at its time;
  which drum it is, is not judged.
- **Octave** (bass, guitar, keyboard, synth). A note goes an octave down
  (`octaveDown`) only when the lower key's odd partials stand out and its even
  partials are no stronger than in this part's undoubled notes. A played
  octave stays.
- **End** (guitar, keyboard, strings, effects). A looped recording holds its
  level until the note ends, so the end has to carry the whole decay. The
  written end moves (`shortened`) to where the pitch is shown to stop.

On exact renders with known notes, the rule lost 1.2% of the true notes; the
earlier attack rule lost 19.9%. It still keeps 48% of the false notes. Most of
those lie 12, 19 or 24 semitones above a sounding note, or are a wrong drum on
a true hit, where the stem's power cannot tell. Guitar, strings, brass,
woodwinds and effects drop fewer than 80% of the false notes that can be told.
Of the octave changes 97% were right, and a third of the wrong octaves was
found. The octave and end rules are off for the other part types, because they
failed there or had too few cases.

### Use already fitted MIDI as-is

Set `LPM_MIDI_ASIS=1` when an earlier stage has already fitted the MIDI to the
audio. The command then skips audio refinement and keeps every note's pitch,
onset and velocity. It changes only note ends, and only where a score line
cannot hold the note otherwise:

- `trimmedAtEnd`: a note that runs past the song ends at the song end.
- `trimmedAtRetrigger`: a note ends where the same pitch starts again.
- `trimmedAtVoiceCap`: at a new onset beyond 16 voices, the earliest
  sounding note ends.

Each part's run record counts these trims under `normalised`. The command
refuses the song with `as_is_illegal_pitch` for a pitch outside the part's
range, `as_is_onset_after_end` for a note that starts after the song, and
`as_is_note_too_short` when a trim would leave a note shorter than one tick.
Onsets and
ends are still rounded to score ticks when the arrangement is built, so as-is
timing is tick-accurate, not sample-accurate.

### Check refinement on a wet recording

On macOS, compile the offline renderer and give the benchmark an empty directory.
It renders a fixed score through Apple Sampler, high-shelf EQ and medium hall
reverb, then adds grid errors, timing jitter, echoes and short noise to the
MIDI input. The benchmark reads the refined files back and scores exact key
and onset within 50 ms, one match per note. Each of four parts needs F1 ≥ 0.93.
The printed downbeat error measures the grid separately.

```sh
swiftc Scripts/ScoreSampler.swift -o sampler
python3 -B -m Scripts.score_rebuild_synthetic WetCheck --render ./sampler
```

To reuse the same recording, omit `--render ./sampler`.

## Run the Logic worker

The native pass needs an isolated macOS desktop, Korean Logic Pro running
without documents, Accessibility access for the runner and a shared Logic
coordinator. Use the same lock paths as every other Logic task on the host.
Select the ABC keyboard input source before starting. The worker checks
the live input source before every panel shortcut and never changes it.
Grant the runner Automation access to System Events once in System Settings
under Privacy & Security → Automation. A first launch can prompt for this
grant. An eight-second preflight checks the Logic process without sending
keys. A denial or timeout aborts the attempt before editing preferences.
After granting access, repeat the same command.

The worker records the previous opening policy, Sampler collection option
and bounce settings under `Preferences` in the private output directory
before making changes. After an interruption, use the same output root
for the next native attempt. Each setting is recovered when its panel
is reached and the journal is removed after verified restoration. A
different value set by another user blocks automatic recovery. Do not
delete the journal or change preferences during a run.
The worker verifies the coordinator's PID, label and priority in
`$LOGIC_LOCK.owner` and acquires the live verifier's separate lease.
The coordinator must accept `score-rebuild normal -- command args...`, keep
its process alive as the parent and release the reservation on exit.

```sh
export LPM_LOGIC_RUN="$HOME/bin/logic-run.sh"
export LOGIC_LOCK="$HOME/locks/logic.lock"
export LPM_LIVE_LOCK="$HOME/locks/lpm-live.lock"
python3 -B -m Scripts.score_rebuild --batch batch.json --output Work
```

The rebuild command keeps its input decoder and package verifier. The
decoder reads source WAVs with varying rates and encodings. The package
verifier checks embedded Sampler assets and project identity. The
score_bounces reader is for the fixed PCM24 capture matrix, including
note removal and isolation passes. It remains authoritative for that
matrix. A package audit cannot substitute for a matrix check.

The manifest is a JSON array. Relative paths are resolved against its parent.

```json
[
  {"mix":"A/Mix.wav","stems":"A/Stems"},
  {"mix":"B/Mix.wav","stems":"B/Stems","midi":"B/Combined.mid"}
]
```

Reissue the same command to resume. The release and input digests select a
workspace. Changed inputs or code start a new workspace. Each host attempt
gets a fresh directory. Interrupted sessions remain available for inspection.
The worker rechecks completed packages, track order and stack membership
before reusing them. The release digest includes the live lock and
Accessibility helpers. Keep the same checkout throughout a batch.

## Review the arrangement

Open the project listed in the arrangement receipt. Each instrument uses
playable key zones and velocity layers. The loudness fit stays inside each
note's original layer and preserves pitch, onset and duration. Drum samples
are selected by attack and decay within a layer. Compare exposed hits and
long sustains against the stem when assessing the sound.

For section markers the importer uses a temporary MIDI file with one
controller-only region per section. It checks the selected regions before
deletion and requires all instrument regions to remain. Use the files in
`MIDI` for editing. For audio-only arrangements with stacks, the worker
collapses and expands each stack after reopening to verify its members. Compare the
`routing` entries in the audit with the visible track headers and mixer
destinations. A header check alone cannot prove the signal path.

## Interpret results

Each invocation records settings and per-song receipts in `Attempts`.
Elapsed time starts when each row is dispatched and includes waits inside
the command. It excludes time waiting for an outer scheduler to start the
command. Memory is the maximum reported process
high-water mark for the song worker or a child. It excludes the pre-existing
Logic process and does not sum overlapping workers. A rejected song has a
reason and later rows are still attempted.

- `pending_host` records offline preparation.
- `failed` records an execution error.
- `failed_checks` records an audit failure.
- `needs_review` indicates that the automated checks found no failure.
  Inspect voicings, note lengths, routing, arrangement markers and sample
  portability before accepting the project.

Look under the receipt's location for `audit.json`, per-track files in
`MIDI` and projects in `Host/arrangement`. Compare the saved and reopened
exports, then inspect isolated track bounces. A peak above −60 dBFS within
a note can come from another simultaneous voice. The separate editing study
tests pitch, timing, velocity and chord response. Pitch/onset F1 uses an
exact MIDI key and a 50 ms tolerance. Independent estimates can disagree,
especially where a percussion instrument lies outside the drum model's
vocabulary.

## Synthetic tests

```sh
python3 -B -m unittest discover -s Scripts -t . -p 'test_score_rebuild*.py'
```

To rebuild a whole song into a scored Logic project in one command, see
[song-rebuild-pipeline.md](song-rebuild-pipeline.md).
