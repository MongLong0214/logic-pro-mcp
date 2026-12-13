# Verifying an editable Logic project copy

Keep the supplied project closed while making a revision. Record the original MIDI hash and the package fingerprint before opening a copy. Collect a complete score export from the copy and compare it with the approved baseline before changing any track.

## Protect the source and the working copy

`Scripts.score_project.package.revision(source, destination, expected)` creates a fresh private directory. The context yields the copied package after checking its file inventory and rechecking the source. It verifies the source again on exit, including interruption. Existing revisions remain in place. A link, an empty project data file, a destination inside a Logic package or a replaced source aborts the operation.

Supply `check_samples(package, expected)` with a mapping from each generated `voice/sample.wav` name to its SHA-256 digest. Build this mapping from the instrument generator before saving the package. Files under Media must appear on that list. The scan also screens other files for known audio extensions and signatures. Recheck after disconnecting the external instrument directory and reopening. Sample inventory alone cannot establish which strip produced the sound.

## Prove the strip and sound

`binding.bind` pins project, epoch, header, region and strip identities. It checks the inspector after selecting a header and confirms the instrument, open panel path and insert state. It checks the loaded instrument again after taking the diagnostic. Display names can repeat. The caller must supply a host adapter that can read offscreen tracks and identify the exact project. Restore opening policy, focus, staging access and temporary strip settings on every exit.

Use a separate two-zone test instrument for the diagnostic. The input is stereo floating-point PCM at 44,100 Hz. The first two keys have a 440 Hz fundamental. The test expects a third harmonic at 0.32 of the fundamental for the quiet key and a second harmonic at 0.70 for the loud key. The transposed key must sustain 880 Hz. The stereo fixture sends the quiet and transposed tones to the left channel and the loud tone to the right. With a mono instrument both channels must agree. The check covers all three pulses for channel leakage and samples the sustain repeatedly.

The isolated fixture allows 20 ms for release after each note. The measured release lasted 580 frames at 44.1 kHz. Unexpected audio in the following gaps fails verification. Supply tracks in arrangement order with distinct, stable IDs, either as scalars or as records with an `id` field. Two records may have the same label.

## Check markers and complete MIDI

Use the raw bytes of the approved exchange score and of the score with the planned helper tracks. Both include the required marker meta events. Only add a helper for a missing section. The marker fixture uses one named track per helper, with two matching expression controls and no notes. Before cleanup, after cleanup and after reopen, collect a fresh full MIDI export, the native marker list and the zero-based file slots independently verified to be on isolated helper strips.

`exchange.Observation` takes the export bytes, native `(tick, name)` pairs on the export’s own grid and the tuple of isolated helper slots. Pass the three observations to `exchange.verify_exchange`. It compares the approved scores with and without helpers, preserving every musical track, channel event, tempo change and meter. It uses the score export comparison from #1752, including its one-output-tick tolerance. The native list must agree with the exported marker events. If removing helpers would remove the markers, keep the declared helpers isolated in the project. Their presence and isolation must be the same after cleanup and on reopen. The exchange score contains no helpers.

`binding.verify_reopen` compares the expected project, score, controllers, clock, tracks, instruments and markers with the complete readback. It also requires explicit observations for alternate playback sources, missing media and staging access. Treat `Incomplete` as an unverified revision. Preserve the last verified copy.

## Run the synthetic checks

Use the dependencies in `Scripts/score_performance/requirements.txt`. From the repository root, run

```sh
python3 -B -m unittest Scripts.test_score_project Scripts.test_score_exchange
```

The generated fixtures exercise package ownership, the host adapter contract, signal measurements and MIDI reconciliation. Live host qualification still requires an isolated copy, independent before and after reads, a cold start and the locale checks for the target build.
