#!/bin/bash
# ONE command. Launch inside the aqua tmux socket. usage: run.sh <song_dir> <out_dir> [as_is_midi_dir]
set -eu
umask 077
exec "${LPM_PYTHON:-python3}" -B "$(cd "$(dirname "$0")" && pwd)/run.py" "$@"
