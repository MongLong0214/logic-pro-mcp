"""D-v1.1 per-bar measurement: D-v1 inspect_bar residual with a mix-masking floor.
floor[frame,band] = max(mix band level - 40 dB, -80 dBFS); stem and render cells are clamped to max(cell, floor),
then the D-v1 residual (|a-b|, cells with both < -80 zeroed) and D0 component are computed unchanged.
measure(stem_bar, render_bar, notes, mix_bar) -> dict(d0, mean). Requires stock_distance on PYTHONPATH."""
import numpy as np
from stock_distance import level_features,bands,power,db,component,lufs
MASK_DB=40.;FLOOR_DB=-80.
# Veto exemption (CEO, 2026-12-23), both conditions: the part's scoring input is shown to be the same (common.part_input, by hash), and no end
# of its family interval (d0) is further from 0 than this. Measured on 66 unchanged parts of 8 songs, exact render against Logic's bounce
# (largest 1.3447e-5); frozen at this number, never raised again, also when a later control is larger. One velocity step on one note can be smaller, so the size alone never excuses a loss.
CALC_ERROR=.00001345
# Scorer revision (scorer_id is this file's hash). common-clock (2026-12-22): stem and render start together and run on one clock, so
# they are compared as they are. v3.23.0 shifted each part by the lag of its best waveform match within +-50 ms; on pitched parts that
# is a wrong wave cycle, up to 49 ms off, and it hid real timing errors. A real delay of a recording is to be repaired, never matched away.
# Bars are cut on the reference build's note spans on every path; the level is matched per candidate.
REVISION='common-clock.4'   # .3: common.reference_build refuses as-is notes without a known original, bars are never cut on fitted notes
# .4: common.aggregate no longer lets an unchanged part veto by calculation error (CALC_ERROR); nothing else moved
# .2: common.rows judges a quiet bar on the render as bounced, as before the clock change
def level_gain(stem,render):
    """dB that bring the render clips to the loudness of the stem clips; 0 when either side is silent. Nothing is moved in time."""
    a,b=(lufs(np.concatenate(v)) for v in (stem,render))
    return a-b if min(a,b)>-120 else 0.
# Stem file names per part role (first existing wins). Every non-vocal part is scored; a role whose stem is named
# differently (e.g. 'effects' -> FX.wav) must not drop out of the score.
STEM_ALIAS={'effects':('Effects','FX')}
def stem_path(stems,role):
    names=STEM_ALIAS.get(role,(role.capitalize(),))
    for n in names:
        if (stems/(n+'.wav')).exists():return stems/(n+'.wav')
    return stems/(names[0]+'.wav')
def clamp(stem,render,mix):
    f=np.maximum(db(bands(power(mix),40))-MASK_DB,FLOOR_DB)
    return (np.maximum(stem[0],f),stem[1]),(np.maximum(render[0],f),render[1])
def measure(x,y,notes,mix,masked=True):
    a,b=level_features(x,notes),level_features(y,notes)
    gap=float('nan')
    raw=abs(a[0]-b[0]);raw[np.maximum(a[0],b[0])<FLOOR_DB]=0
    fill=float(raw[(b[0]<FLOOR_DB)&(a[0]>=FLOOR_DB)].sum()/max(raw.sum(),1e-12))
    if masked:a,b=clamp(a,b,mix)
    d=abs(a[0]-b[0]);d[np.maximum(a[0],b[0])<FLOOR_DB]=0
    return dict(d0=component(a,b),mean=float(d.mean()),fill=fill)
