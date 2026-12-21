#!/bin/bash
# Run before a live run: compile every pipeline module, run the offline tests (golden scorer check included), then stamp
# the current code hash so precheck.py lets live operations start. LPM_PYTHON = interpreter with score_rebuild/requirements.txt.
set -eu
P=$(cd "$(dirname "$0")" && pwd); R=$(cd "$P/../.." && pwd); PY=${LPM_PYTHON:-python3}
export PYTHONPATH=$R:$P:$R/Scripts OPENBLAS_NUM_THREADS=1
cd "$R"
"$PY" -m py_compile "$P"/*.py "$P"/notefit/*.py "$R"/Scripts/score_rebuild/*.py
"$PY" -B -m unittest Scripts.test_song_rebuild_pipeline Scripts.test_song_rebuild_ctypes
"$PY" -B "$P/golden.py" >/dev/null
echo SELFCHECK OK
"$PY" -B -c "import precheck;open(precheck.P/'.selfcheck-ok','w').write(precheck.code_hash())"
