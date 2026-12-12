# Checking instrumental bounces

`Scripts.score_bounces.plan.render` takes a host, an owned revision description and a fresh output directory. It requires the exact project, score, control and instrument identities, the bar boundaries in output frames, the final silence length, the intended sounding intervals for each part and every strip belonging to that part.

## What gets rendered

For N parts the host produces 2N + 3 stereo files. These are the mix, each part alone, the mix without each part, the muted project and the project with note events removed. The last case keeps the controls. A declared pre-master part export uses unity gain. The complete mix retains the declared master setting.

The expected output is interleaved 44.1 kHz stereo PCM24. No normalization, dither, automatic tails, extra pass or automatic import is requested. The host checks independent strip and region mute observations around each bounce. The private restore journal is flushed before changes. A failed restoration keeps the journal for `recover`, which first verifies the project and revision. The restore operation cannot target an unrelated project.

## Measurements

`verify.measure` reads and hashes complete PCM data in blocks. It checks file inventory, channel count, sample rate, exact range, clipping, silence and padding. Each expected interval needs energy both in isolation and in the difference between the mix and the removal render. Both silent controls must stay below −90 dBFS peak. Retain the returned digest outside the render directory to detect later changes.

`compare_runs` compares repeated renders of the same revision. Deterministic output requires identical decoded samples. A varying instrument reports the affected outputs and peak differences. The sound scorer still applies its original absolute limits.

Run `python3 -B -m unittest Scripts.test_score_bounces` with NumPy available. The fixtures exercise the PCM parser and restoration behavior through a simulated host. A real host still has to prove focus, routing, project preservation and saved playback after reopening.
