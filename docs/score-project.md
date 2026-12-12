# Verifying an editable project copy

Start with a closed Logic package containing the supplied MIDI. Retain its fingerprint before creating a working version. Keep the original, the export and unrelated open documents outside the mutation path.

## Package operations

`Scripts.score_project.package.revision(source, destination, expected)` creates a new private subdirectory on every call. The context yields the copied package only after comparing the file inventory with the expected hash. The original is checked again on exit, including interruption. Existing revisions are retained. Symlinks, shared files, nested destinations and unexpected source changes fail validation.

Supply `check_samples(package, expected)` with a mapping from each generated voice and sample name to its independently computed file hash. Files under Media must be on the list. A sample that has changed or disappeared invalidates the copy. Files elsewhere are also screened for known audio extensions and signatures. This check alone cannot detect every possible playback route.

## Host observations

`binding.bind` requires observations of the selected project, epoch, header, region, channel strip and inspector after each action. The host confirms the instrument path and loaded file separately. Display names can repeat. The diagnostic tests a quiet key, a loud key and sustained transposition, including the measured harmonics and channel isolation.

After saving the copy, the host must disconnect staging media, reopen and observe the score, controls, clock, markers, track identities and instrument bindings. `verify_reopen` also requires the markers in a fresh export. A missing observation, alternate playback source or unverified target prevents release.

Run `python3 -B -m unittest Scripts.test_score_project` with NumPy available. These generated fixtures exercise the file operations, signal measurements and host interface. Loading and reopening in Logic requires separate live qualification.
