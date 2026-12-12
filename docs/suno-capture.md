# Capture an instrumental reference on the connected host

`Scripts.suno_capture` runs in the host that already has access to the official Suno tools and the selected Studio tab. Logic receives only local, verified artifacts. Keep the private working directory outside the checkout. The directory contains audio, private identifiers and the durable request ledger. Retain the directory across restarts.

The adapter was tested with Python 3.9 on macOS. Install the pinned packages in a host virtual environment with `python3 -m pip install -r Scripts/suno_capture/requirements.txt`. Run the offline suite from the checkout with `python3 -m unittest Scripts.test_suno_capture`. These dependencies stay outside the Swift package.

## Host integration

Supply two authenticated capabilities to `Provider`. The first is a callable taking the official tool name with underscores and a dictionary of arguments, returning the structured result. The second is a callable returning a binary context manager for a temporary HTTPS download. Limit transfers, keep URLs in memory and disable request logging. Do not pass an API key to Logic. All job arguments and identifiers below are host variables.

```python
from Scripts.suno_capture import Provider, suno_capture
from Scripts.suno_capture.media import identity

provider = Provider(private_directory, call, open_download)
result = suno_capture(provider, job_id, clip_id=finished_mix_id)
```

The default assumes a mixed song. An independently identified, original instrumental can use `instrumental=True`. When a separate original instrumental master is available, supply its `master_id` instead. The host must establish its origin. The adapter checks the arrangement against the instrumental parts. An unknown mix origin, an existing stem, a split longer than 16 minutes or a required missing part stops this path. A song page URL is never used as media.

For an edited arrangement, select the exact tab and bind its current state.

```python
revision = identity(tab.snapshot())
result = suno_capture(provider, job_id, browser=tab, version=revision,
                      roles=observed_types, instruments=measured_models)
```

Bind a browser adapter instance to a single Studio tab for its lifetime. Supply stable `project_id` and `revision` strings from independent arrangement evidence when available. Without both, only that same adapter session can resume the job. The browser adapter exposes these operations.

| Operation | Required observation |
| --- | --- |
| `snapshot()` | A fresh dictionary with the project name, ordered `names`, `tempo`, `meter` pair, `position`, `seconds` and any additional stable revision or range information visible in the tab |
| `click(role, label)` | Resolve an unambiguous live control on the current tab and perform that single action. Support the Export menu button and the Full Song and Multitrack menu items. |
| `links("Go to Song")` | Current absolute notification links |
| `export_link(version, started)` | Return the link observed on this tab for the recorded Full Song action, or `None` if that particular result cannot be identified. A global song notification is insufficient. |
| `multitrack_key(version, started)` | Return only the browser download key tied to this tab’s Multitrack action. Return `None` when the association cannot be proved. A matching name and timestamp are insufficient. |
| `downloads()` | A list of dictionaries with a stable `key`, start time in Unix seconds as `started`, local `path` and boolean `complete` |

Use a stable job ID for resumption. The first eligible request binds the job to a source and its capture options before any provider action. A different source or reference class needs a separate job. Full Song creates a new library item. Recovery requires the action’s own result link and a unique matching entry across every downloaded-library page within the original 900-second window. Ambiguous outcomes remain unavailable. The multitrack ZIP must match the indexed names and the four arrangement observations. A MIDI lane in this archive is rendered audio. It has no inferred clip ID. The adapter only exports from the open arrangement and leaves the mix unchanged.

`roles` contains one independently established type per lane in source order. Use `tonal`, `drums`, `noise`, `midi`, `voice`, `vocal_cut` or `backing_vocals`. The name check can exclude additional voice lanes. Unresolved or mixed roles fail. For a named instrument, `instruments` maps a part ID to an instrument name in `instrument` and a vector of measured harmonic amplitudes in `harmonics`. Local fitting uses a nonnegative harmonic dictionary. It does not invoke Advanced split or edit the Studio project.

## Reference and observations

The host verifies stereo WAV frame counts, finite PCM, format, ZIP64 membership, length and CRC before choosing parts. It does not trim, rescale or move audio. An active part retains its original identity and an inactive part remains in the manifest. The host stores a creation key before its single request. A separately recorded group ID allows recovery by lookup. Normal capture stops on a lost reply without a group ID. An explicit `recover_split(clip, source_sha, mode)` can resolve an intact request once within 24 hours, using its original key. Recovery refuses to create an operation, replace a damaged key or renew the time window. Damaged spending records without a recoverable group fail closed. A second ID for identical paid input is rejected. The unattended path never accepts a credit challenge.

| Target | Selection |
| --- | --- |
| `matched_original` | A confirmed original instrumental, including an arrangement with no vocal lanes |
| `matched_stem_sum` | A linear, time-aligned sum of independent Studio instrumental lanes |
| `matched_separation` | An instrumental from the two-part split of the same mix as the twelve-part observations |

The capture retains unscaled samples in a floating-point WAV when a linear sum exceeds unity. The manifest flags `over_unity`. A fixed-point render would clip that reference. Keep the measurement limits unchanged and withhold any sound pass in that case. A disagreement in the native frame counts of a master and its stems returns `version_mismatch`, even when analysis reports equal durations.

Before fitting, the audit compares attacks and short and long spectral distances over native intervals. An attack match anchors the timing. Each active third requires at least 0.5 onset F1 or, when both onset lists are empty, at most 3 dB weighted spectral error in both windows. On a 5 ms grid, a lag beyond 20 ms and up to 250 ms that improves any third by at least 0.20 F1 rejects the candidate. No lag is applied to the audio. Each excluded vocal and the combined vocal signal from that take are checked against the parts, their sum and the target. Activity uses sample peaks and window power independently of onset detection. The audit accounts separately for energy in vocal-dominated bins absent from the instrumental. A loss of alignment or unresolved vocal overlap prevents selection. If one take lacks a part the other take may supply that entire part. Overlapping copies are never summed. The ranking minimizes unmatched attacks, vocal leakage, then the two worst spectral errors, with lower take numbers breaking ties. These are acquisition checks. The final sound limits belong to the separate scoring contract.

On success the result contains `status="ok"` and a local `manifest`. The corresponding `reference-<job digest>.json` retains the plan and its SHA-256 digest. The job intent binds the pre-transcription selection and the finished receipt separately. The final intent stores the complete plan before publication so that a restart cannot change a missing transcription. An interrupted write can resume only from the digest-checked pending payload under its original lock. A damaged completed record is never treated as a fresh request. Keep the complete private directory for verification. The same validator checks every WAV, archive, observation and MIDI owner before publication, on reuse and during offline replay. Rehashing the receipt alone cannot change the reference class or transfer a transcription to a different recording. Each active part points to a content-addressed WAV, a local observation digest and, when available, a checked SMF. Local observations include original sample positions, attacks, audible spans and provisional pitches. The scorer must still bind the final bar map, latency and decoded PCM hashes. Missing provider MIDI never enables audio playback as a substitute for a performance.

A failure returns `status="unavailable"` and a stable reason. Keep both the input epoch and the job ledger when resuming. Existing manifests, their original archive and every listed artifact are revalidated before reuse. The MIDI adapter requires a completed or partially completed group, the exact member identity and an independently verified WAV receipt before it calls the provider. Retrieved generative Get Stems members can use free MIDI even at zero balance. The MIDI feature must still be enabled. Other eligible members require a balance of at least ten credits. The fixture tests require no provider access or purchase.

## Verify a private result

Run `python3 -m Scripts.suno_capture.verify "$RECEIPT"` on the selected reference ledger in the private directory. Use the host's resource limiter for a full-length recording. The verifier recalculates the plan digest, reads every selected WAV, checks archive and observation hashes and parses positive-velocity Note On and matching Note Off events in each SMF. It emits aggregate counts, the reference class and hashes. Keep the receipt, archive and recordings private.
