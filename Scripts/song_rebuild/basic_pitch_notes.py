"""Fallback transcription for an audible pitched part the front-end engines left empty. Runs inside a basic-pitch
venv (pinned below). argv: stem.wav min_midi max_midi -> JSON [[start_s, end_s, key, velocity], ...] on stdout.
The frequency window is the family's physical playable range from norms/physical_ranges.json; the thresholds are basic-pitch's
published defaults with an 80 ms minimum note."""
import importlib.metadata, json, sys
PIN = "0.4.0"
if importlib.metadata.version("basic-pitch") != PIN:
    sys.exit("basic-pitch %s required" % PIN)
from basic_pitch import ICASSP_2022_MODEL_PATH
from basic_pitch.inference import Model, predict

stem, lo, hi = sys.argv[1], float(sys.argv[2]), float(sys.argv[3])
hz = lambda m: 440 * 2 ** ((m - 69) / 12)
_, pm, _ = predict(stem, Model(ICASSP_2022_MODEL_PATH), multiple_pitch_bends=False, onset_threshold=.5,
                   frame_threshold=.3, minimum_note_length=80, minimum_frequency=hz(lo), maximum_frequency=hz(hi))
print(json.dumps([[n.start, n.end, n.pitch, n.velocity] for i in pm.instruments for n in i.notes]))
