# How Logic turns our MIDI into sound

The note fit computes what Logic's Sampler will bounce (`Scripts/song_rebuild/notefit/sampler.py`). These are the laws it uses, read from bounces of
Logic Pro 13 and checked by subtraction. They belong to the settings of the projects we generate: Sampler Env 1 (Amp) attack 0 ms, sustain 100 %,
velocity 30 dB, Amp Velocity Curve -10, polyphony 16, one recording per key and velocity range, 44.1 kHz.

Guide sentences are from Apple's [Logic Pro Instruments](https://support.apple.com/guide/logicpro/welcome/mac) and
[Logic Pro User Guide](https://support.apple.com/guide/logicpro/welcome/mac).

| Step | Law | Evidence |
|---|---|---|
| Tempo | Kept as bpm with 4 decimals. Within 0.0001 of a whole hundredth it is that hundredth (70.5099 is played as 70.51). | 173.9998 over 187 s: 661 of 661 note starts exact; the file's 173.999791 misses 130. Hundredths: four bars in two songs. |
| Clock | Time runs in ticks (960 per beat) with 16 binary places, rounded up. It starts 40 beats before bar 1, at the first tempo; the bounce starts on the whole sample before bar 1. | The start fraction falls into the window read from the notes in all five songs tried. Of the 22 events nearest below a whole sample, those up to 0.9986 / 65536 tick go up, those from 1.127 / 65536 stay down. |
| Tempo change, note start, note end | On a whole sample, rounded down. Bars of equal tempo in a row are one tempo. | 66 parts below. |
| Zone | The recording whose key and velocity range holds the note. No key is transposed in a generated bank. | Bank files; transposition is refused by the renderer. |
| Level | -30 dB x (127 - v) / (127 + v). "Vel slider: Set the sensitivity of amplitude envelope modulation in response to incoming velocity data." (Use Sampler envelopes) | 27 velocities, within 0.01 dB, same in all parts and songs. |
| Sound | The recording 1:1 from its start. "Forward: Playback cycles from the loop start point to the loop end point while you hold a key" (Zone parameters); the loop is exact and goes on through the release. | Held notes of 1.8 s subtract to the file rounding. |
| Release | Down 66 dB, 20 dB per release time, in a table of 1 dB steps with straight lines between them, then silence. The time is never below 4 ms, also when 0 ms is shown. | 0 ms: 580 samples; 144 ms: 20955; 1351 ms: 196610. |
| Release grid | The table is read every 128 samples, with straight lines in between. | Reading it 12 samples off leaves 34 dB more. Bounces at I/O buffer 64, 128 and 512, each with the small and the large process buffer, are bit-identical. Not measured yet: 1024, real time, 48 kHz, and what fixes the grid's origin. |
| Same key again during the release | Both notes sound; nothing is cut. | More than 1000 cases in eight songs. |
| File | 24-bit is the float output rounded down. | 99.99 % of samples. |

## Proof

The dry bounces of eight songs, 66 parts, minus the computed parts: -144 to -210 dBFS rms in every part (24-bit rounding alone is -143 dBFS where a part
sounds, less over its silences). Four of the songs were not used to find the Sampler laws; one of them (constant tempo) corrected the rule for equal tempi, and
near-sample events of all songs gave the 1/65536 tick. Loud note ends keep single samples up to -115 dBFS; their cause is not measured.
`fixtures/sampler` holds 12 notes of one part; the tests subtract them and show that each law is needed.

## Drum kits: one shot

Read from two bounces of a kit bank written by our own bank writer (probes 9 and 10, 2026-12-23, Logic Pro 13.0). The render below leaves -146 to -154 dBFS rms
over the whole files (108 hits).

| Law | Value |
|---|---|
| One shot (zone option bit 1, set in all of Apple's drum instruments we read) | The recording plays to its end. Note-off does nothing, at 30 ms as at 2 s. |
| Exclusive number (byte 4 of a group) | A hit ends the hits of other groups with the same number. Inside one group nothing is ended, so each hi-hat key has its own group. |
| Same instant | The lower key is released at its own start. |
| Strikes of one key | They add. At most 8 sound at once; the ninth ends the oldest. 14 different keys sounded together without a loss. |
| When a hit is ended | At the last table reading (multiple of 128 samples) before the new hit, never before its own start, with the normal release. |

## What the note fit reads from a stem

With these laws a part's stem says two things about its notes: how long they are held past the written end, and how fast they fall afterwards (20 dB per release
time). `Scripts/song_rebuild/notefit/ends.py` reads both, on the search bars only, from the power of all notes together; the level of each note is solved on the
way. The other bars and the song's score are not used. When the search bars do not settle a number, the part keeps its written length or its original release.
Velocities stay as written: in a generated bank they choose the recording, not only the level. Only notes reach Logic; a pedal in the MIDI is not imported.

Limits, from known holds and releases put into the parts of three songs with the other stems 25 dB and 15 dB down as bleed: the hold is used for every part but
percussion, the release only for bass, drums, guitar and keyboard. Percussion never settles and keeps both as written. Of the synth's settled releases at 25 dB only
15 of 21 were right (within a factor 1.25), so a synth keeps its original release. Strings, woodwinds, brass and effects were not tested and keep theirs too.
The reading takes the written notes as complete. On the real stems of the three songs nothing settled, and every part stayed as written.
