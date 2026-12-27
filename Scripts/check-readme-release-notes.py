#!/usr/bin/env python3
"""Fails when README.md's "What changed in X.Y.Z" block is not what the generator writes.

The block between the `release-notes` marker comments is generated from the CHANGELOG section of
the version named in its begin marker (`Scripts/release_notes.py`). A hand edit, or a CHANGELOG edit
that was not followed by `python3 Scripts/release_notes.py write`, makes the two disagree.

The newest dated CHANGELOG section must also name what it was verified on and what it was not: the
publication refuses a version without these two lines, hours after the pull request that wrote it.

Exit: 0 = README.md matches the generator and both lines are there - 1 = not (the reason is printed)
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import release_notes  # noqa: E402

REPO = release_notes.ROOT


def main():
    found = release_notes.problems(release_notes._read("README.md", REPO),
                                   release_notes._read("CHANGELOG.md", REPO))
    found += release_notes.unverified_problems(release_notes._read("CHANGELOG.md", REPO))
    for problem in found:
        print(f"check-readme-release-notes: {problem}", file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
