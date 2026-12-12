# Local reference WAVs

The input folder holds one full mix and one WAV per instrument, all exported from the same start to the same end. The Logic project containing the arranged MIDI is a separate input to the next step. Validation opens only the audio files, read-only.

```sh
python3 -m Scripts.score_inputs "$AUDIO_FOLDER" --mix mix.wav --exclude-vocal lead.wav
```

## Roles

- The full mix defaults to `mix.wav`. Use `--mix` with the exact filename for another name. The remaining files cannot be named Mix, Full Mix, Master or Full Song, ignoring case and separators.
- Use the separate words `vocal`, `vocals`, `vox`, `acapella`, `보컬` or `코러스` in a filename to mark excluded lanes, for example `backing_vocals.wav`. For other names repeat `--exclude-vocal` with the exact filename. This is an explicit naming convention. The validator cannot recognize a singer in an unmarked recording.
- All other WAVs are instruments. Include at least one. Use a flat folder without aliases, subfolders or unrelated files. Finder metadata is ignored.
- By default the mix supplies timing only. The instrumental comparison must use the unscaled sum of the included parts. Use `--instrumental-mix` only when the supplied mix itself is known to contain no vocals. The role choice and exclusions are part of the digest. Validation does not render a sum or claim a sound match.

## Format and reuse

Use stereo little-endian RIFF WAVE with PCM16, PCM24, PCM32 or finite floating-point samples of 32 or 64 bits in the interval from −1 to 1. Standard stereo extensible headers are supported. Sample rates from 8 to 192 kHz and durations up to two hours follow the scorer’s input range. Files must fit the RIFF size field. All WAVs, even excluded tracks, must agree on sample rate and exact frame count. Keep leading silence and tails. The validator rejects digital silence in the mix and required instruments, repeated active tracks with identical decoded samples across encodings, and a timing-only mix reused as a track. It never resamples, pads, trims or normalizes.

The command returns a digest, counts, encodings and the shared clock. It returns a nonzero status and a reason code on failure. Supply the retained digest with `--expected` and the same role options before reuse. The Python entry point `Scripts.score_inputs.validate(folder, mix="mix.wav", exclude_vocals=(), instrumental_mix=False, expected=None)` also returns private relative names, file hashes, sample payload hashes and track roles. Keep this report with the private working copy. All reads are relative to the original open directory. The validator compares file identities and rechecks the complete byte hashes before returning. The digest detects changes in contents, names or assigned roles. A consistent file length alone cannot establish musical alignment.
