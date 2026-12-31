# What the release check covers

Before a release is published, the file that users download is run against Logic Pro on the maintainer's Mac. The result is the release's [`QUALIFICATION-SUMMARY.json`](https://github.com/MongLong0214/logic-pro-mcp/releases/latest/download/QUALIFICATION-SUMMARY.json).

## Covered

| | |
| --- | --- |
| File | The published binary itself. It is not built again between the check and the release. |
| Logic Pro | Desktop Logic Pro, the version named in the summary, on one Mac. |
| Languages | English and Korean, a full run each. |
| Start | Cold: a freshly started server that has read nothing yet. |
| Session | The check's own small project. |
| Operations | Those under `exercised`. All others are under `not_qualified`, with their reasons in [NOT_QUALIFIED_ON_LOGIC13.md](NOT_QUALIFIED_ON_LOGIC13.md). |

## Not covered

These were planned when the check was designed. They are not part of it, and no release claims them. `release-verify-candidate.py public` lists them under `not_qualified_by_matrix`.

| | What that means for you |
| --- | --- |
| Warm start | The check is not repeated on a server that has been in use for a while. |
| Medium and large sessions | The check says nothing about sessions with many tracks. Where a command was measured with more tracks, the [change log](../../CHANGELOG.md) gives the number. |
| Speed | No release promises a response time. |
| Memory over a long time | No release promises that memory use levels off. The one long measurement in public, 30 minutes with 128 tracks on Logic Pro 12.3 in October 2026, rose from 26,960 to 28,544 KiB and does not show whether it goes on rising ([details](https://github.com/MongLong0214/logic-pro-mcp/issues/373)). If you see it grow, please open an issue. |
| Other languages, other macOS versions, Logic Pro in Apple Creator Studio | Not part of this check. The notes of a release say what was tried beside it. |

## Who vouches for it

The runs are made and published by the maintainer. Nobody independent repeats them. From v3.25.0 on, GitHub's attestation shows that a file was published by this repository's release workflow, from which tag and commit; [how to check it](../../README.md#verify-the-downloaded-release). It does not show that a test result is true.
