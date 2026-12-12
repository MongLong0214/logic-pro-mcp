# Comparing a rendered instrumental to its reference

The Swift library exposes `ScoreMeasurement` for local, offline use. Existing audio comparison commands are unchanged. This unit measures files. It cannot certify the origin of a render, the absence of source playback in a project, or the editability of the score.

## Freeze once

Use a separate input for the mix and every active non-vocal stem. The host establishes provenance, excludes inactive lanes and fixes the bar map and independently measured output latency before fitting. Use stable opaque part IDs. All boundaries and latency are integer frames on the 48 kHz clock. Include zero, any pickup and the exclusive end of the last bar.

```swift
import Foundation
import LogicProMCP

let reference = try ScoreMeasurement.freeze(
    sourceDigest: manifestDigest, referenceClass: .original,
    boundaries: [0, 96_000, 192_000], latencyFrames: 0,
    mix: .init(id: "mix", file: mix, tonal: false),
    stems: [.init(id: "bass", file: bass, tonal: true),
            .init(id: "kit", file: kit, tonal: false)])
let expected = try reference.digest()
```

Keep the reference and its expected SHA-256 separately. Persist the digest in the immutable job record. The digest covers the source manifest identity, reference class, file and decoded PCM hashes, formats, bar map, latency, part identities, tonality flags and scorer version. A control round trip through 44.1 kHz 24-bit PCM must pass before freezing. A failed control throws `measurement_floor`. A wholly silent reference is unresolved.

## Compare each trial

```swift
let result = try ScoreMeasurement.measure(
    reference, digest: expected,
    sources: ["mix": mix, "bass": bass, "kit": kit],
    renders: ["mix": mixBounce, "bass": bassBounce, "kit": kitBounce])
let report = try JSONEncoder().encode(result)
```

Use local stereo linear PCM files with integral sample rates from 8 to 192 kHz. Each file is limited to two hours and 2 GiB. Analysis processes one pair at a time in one-second blocks with filter and window context. The scorer retains per-bar observations and event data. Each input is copied once from its checked file descriptor into immutable memory. At most one source and render pair is resident, up to 4 GiB of file bytes plus decoder and analysis buffers. SHA-256 and the read-only Core Audio callbacks use that same storage. The scorer verifies the reference PCM hash and checks all native render samples before dropping latency. Detected path replacement, changes to file metadata and whitespace-trimmed aliases invalidate a trial. Even an overwrite invisible to the metadata checks cannot change the decoded snapshot. It never searches for a better start time or gain. Missing files, missing IDs, a changed digest, incomplete decodes, clipping and nonfinite input invalidate a trial.

A report identifies the comparison target as an original instrumental master (`matched_original`), an aligned instrumental lane sum (`matched_stem_sum`) or a separated estimate (`matched_separation`). The class is independent of the pass flag. Bar numbers start at one. Attack locations are absolute frames. An absent optional metric indicates a silence, channel or tonal exception. Global failures are on each comparison and local failures on its bars.

| Version 1 limit | Mix | Stem |
| --- | ---: | ---: |
| Weighted spectral RMS at both 1024 and 8192 samples | 2 dB | 3 dB |
| Maximum 100 ms short-window error, every 25 ms | 6 dB | 8 dB |
| 95th percentile local level error | 1 LU | 1.5 LU |
| Minimum onset F1 | 0.95 | 0.93 |
| 95th percentile matched onset difference | 10 ms | 15 ms |
| Stereo balance error | 1 dB | 1.5 dB |
| Correlation error | 0.10 | 0.15 |
| Integrated loudness difference | 0.5 LU | 1 LU |
| True peak difference | 1 dB | 1.5 dB |
| 95th percentile pitch error | — | 15 cents on tonal stems |

The scorer matches attacks once across the song within 20 ms. Sustained reference partials within 18 dB of the strongest peak over at least 100 ms need 90% coverage within 50 cents. Quiet 100 ms intervals and extra tails require each channel below −75 dBFS RMS and −60 dBFS sample peak. A channel is silent only when it meets both the RMS and peak limits, on either input. A bar with two silent channels uses only the silence check. Whole-bar silence on each tonal input is established before peak matching and its resource limits. A 100 ms transient measurement includes every complete sequence of 20 FFT centers at the 25 ms stride, including a last hop with fewer than 240 remaining samples. A bar without a regular window receives a measurement at its midpoint on the same FFT grid. A single silent channel must remain silent on the same side. Missing required values on active bars fail. Decisions use unrounded values.

The loudness and peak implementation follows [ITU-R BS.1770-5](https://www.itu.int/rec/R-REC-BS.1770-5-202311-I/en). If neither signal has gated blocks, the report flags the ungated K-weighted fallback. A one-sided gate fails. The tests synthesize the specified signals in [EBU Tech 3341, Table 1](https://tech.ebu.ch/docs/tech/tech3341.pdf), cases 1–4 and 15–17. Run `swift test --filter ScoreMeasurementTests` to reproduce the checks.
