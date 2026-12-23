"""One run in Logic for a version improve.py found: it becomes a project of its own, is saved, reopened without its staging folders and bounced, the mix and
each part. argv: corrected_build state.json   (through logic-run.sh, LPM_LOGIC_LANE = its label). improve.py's follow() reads the bounces."""
import json, os, sys
from pathlib import Path
import live_revisions as L

if __name__ == '__main__':
    build, state = (Path(x).resolve() for x in sys.argv[1:3])
    if os.environ.get('LPM_OWNER_AWAY') == '1':
        import owner_away; owner_away.apply()
    L.unit_tests_may_run(); folder = L.session(build); state.write_text(json.dumps(dict(build=str(build), run=str(folder)))); print('done', folder, flush=True)
