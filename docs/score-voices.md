# Reusable Sampler voices

The fitting code uses short observations aligned to the supplied MIDI in a project copy. The synthesis code uses only validated parameters. The resulting WAVs and EXS file are a local instrument for the binding check in #1754.

## Fit

Call `Scripts.score_voices.fit.fit(observations, seed=...)` with a single instrument’s observations. Each dictionary has `key`, `velocity`, `articulation` (sustain or decay), `rate` and a stereo `samples` array spanning 40 ms to three seconds. Use `others` for concurrent key and velocity pairs in the same instrument. The fitter groups by articulation, octave and dynamics. It estimates onset, decay, pan, width, pitch sweep, partial amplitudes, stiffness, resonances and noise. Isolated notes supply initial estimates. Each row of the overlap fit represents a measured stereo peak. The Hann window sets the minimum separation between peaks. Zero padding refines the frequency estimate without increasing that resolution. The window itself can create false peaks. Within eight unpadded frequency bins, a peak must exceed 3.2% of the local maximum in at least one channel. This margin covers the first Hann side lobe and off-centre sampling. A real contributor below the leakage bound can remain unresolved. Harmonics in the same peak share one row. The fitter requires independent columns and a measurable contribution from every note before updating the partial amplitudes. Both the main note and every concurrent note constrain the register boundaries and velocity assignments. A group with no isolated evidence, an unresolved mixture or a silent observation cannot qualify.

## Generate and check

The generator accepts a bounded seed, one or two channels and nonoverlapping zones covering every key and velocity. It rejects extra fields, long arrays and unsupported values. Oscillators, damped modes, filtered noise and optional decaying reflections start from this description. Every zone has a newly generated 24-bit WAV at 44.1 kHz. Decay zones and the standard sustain fixture use 88,200 frames. Synthesis runs at double the output rate. An oscillator entering the audible band fades in below Nyquist. A low-pass filter precedes decimation.

The attack, pitch sweep, noise and damped modes play once. They settle before the sustain loop, with a 1.5 second budget for transients. Each sustained partial completes a whole number of cycles. A harmonic series uses the period that minimizes root tuning error over the longest quarter of the available lengths. For stretched partials, the generator searches that range for a common period that keeps every retained frequency within one cent of its target. If none fits, it extends the sample to the first suitable period and preserves the trailing guard interval. This can require longer samples for low, inharmonic voices. The room filters use periodic input history in the loop, so a reflection cannot replay the attack. The two-zone example below uses frames 4,410 to 83,790. The generator, EXS file and preview use the same bounds. A decay zone ends in silence with looping disabled.

```python
from Scripts.score_voices.exs import generate, verify
from Scripts.score_voices.model import zone

voice = dict(seed=131, channels=1, zones=[
    zone(velocities=(0, 95), partials=(1, 0, .32)),
    zone(velocities=(96, 127), partials=(1, .70)),
])
instrument = generate(voice, destination)
allowlist = verify(destination, voice)
```

When collecting several instruments in one Logic package, use `named=True` in `generate`, `verify` and `play`. This derives the instrument name and sample prefix from the first 96 bits of the serialized model’s SHA-256 digest. Keep the returned file hashes as the allowlist. Reject conflicting hashes for the same filename before collection. The single-instrument fixture uses the original `Voice.exs` and `Zone000.wav` naming scheme.

Use a new directory for each version. Verification regenerates every byte from the trusted parameters and rejects extra media, links and substitutions. The EXS writer uses the measured header, zone and sample subset with relative ASCII sample references. This is an empirical format. Verification pins the package directory, rejects hard links and rechecks identities before returning. The diagnostic player keeps the verified bytes and a private copy of the model during playback. It converts decimal times to rational frame positions, rounds each boundary once and checks the remaining frame count. Playback filters the source before upward transposition and uses windowed sinc reconstruction for fractional positions. Actual instrument loading, packaged sample identity, key-off behavior and acoustic qualification must be measured in Logic.

Run `python3 -m unittest Scripts.test_score_voices Scripts.test_python_contracts` with NumPy, SciPy and SoundFile installed. All fixtures are synthesized. The isolated regeneration test uses only the model, synthesis and file-writing modules and denies socket access.
