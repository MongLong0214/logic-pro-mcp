# Checking instrumental bounces

Use `Scripts.score_bounces.plan.render(host, plan, directory)` for a new capture in an owned working copy. A validated export is one input to sound comparison. Acoustic acceptance still requires both actual performances on the frozen reference clock.

## Bind the score and the host

The plan records `project` and `revision`, the untouched source digest in `source`, the input manifest digest in `inputs` and the instrument digest in `voices`. Supply a full range from frame zero in `bars`, the silent final length in `padding`, a fixed `stage` and `gain_db`, and one entry per instrument in `parts`. Give each part all its track names and nonempty half-open frame intervals in `spans`. The final boundary includes the padding.

Use `revision.score_pair(primary, empty, parts)` to obtain `score`, `empty_score` and `controls`. The two inputs are independent Standard MIDI File exports. One has all notes removed. The wire reader checks track identity, conductor data, every remaining event and absolute event time. Notes require paired releases. Layers may include control-only strips. At least one strip must play for each part.

The adapter supplies these observations and actions.

- `snapshot()` reads the current project and revision plus the settings, selection, routing and mute state that `restore(state)` will reinstate. The private journal is flushed before any target changes. A live caller uses its initial in-memory snapshot even when the output directory has moved. If the document changes or restoration cannot be confirmed, a surviving journal remains available to `recover(host, plan, directory)` on the same working copy.
- Freeze `files` with `revision.file_digests(files)` before capture. Supply the actual project data, original project data, input manifest, instrument definition and revision manifest as bytes under `project`, `source`, `inputs`, `voices` and `revision`. Include each input MIDI under a stable `midi/<part>` key. The host must reread these bytes in `read_inputs()["files"]`. A changed or missing payload fails with `target_changed` even when every label matches.
- `read_inputs()` independently reads the source, input and voice digests and the two exports as `primary` and `empty` bytes. They are checked before the first target and after restoration.
- `set_target(spec)` configures the owned copy. `observe()` reads the full specification from the host before and after each operation. A strip needs independently observed header `mute`, `region` and `inspector` booleans. The adapter must read the actual range, focus, score, project, controls, routing, gain and file settings.
- `bounce(path)` uses the verified PCM command on the chosen path. It returns that path after completing the file. The host remains responsible for exclusive creation, timeouts, stale focus checks, and restoration of host-specific settings. Use a fresh private output directory on each repetition.

## Measure the result

For N parts a pass contains 2N + 3 files. They are the mix, each part alone, the mix without each part, the muted project and the performance with notes removed. All captures use interleaved 44.1 kHz stereo PCM24 with cycle, normalization, dither, automatic tails, extra passes and automatic import off.

`verify.measure` checks that the exact inventory stays stable, decodes the declared frame count and records separate hashes for the whole WAVE file and its PCM payload. Each declared interval requires an audible solo and a measurable contribution to the final mix. The two silence controls and all padding must remain below −90 dBFS peak. The optional `expected` digest rechecks a prior report in its original directory.

The default `mix_law` is `sum`. The mix must agree with the sum of the solos, and each removal difference must agree with its solo. Each independently quantized file contributes at most one 24-bit step to that check. A `pre_master` solo is captured at unity and compared using the declared master gain. A project with shared nonlinear processing must declare `shared_processing` in advance. In that mode the report measures the residuals and requires audible contributions. It makes no claim of linear additivity. Neither mode fits output gain or shifts the audio.

`verify.compare_runs` requires two distinct captures of the same plan. Deterministic playback requires identical decoded samples. For varying playback, supply `directories=(first_folder, second_folder)` to measure the actual sample differences and the mean unbiased variance across the two repetitions. Keep both complete renders for independent fidelity scoring.

Run `python3 -B -m unittest Scripts.test_score_bounces Scripts.test_score_bounce_failures` with the score performance requirements installed. The fixtures use a simulated adapter. Live qualification separately requires an owned project, preserved originals, independent readback, negative cases and the locale checks on the same host build.
