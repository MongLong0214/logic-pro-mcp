"""Offline model of the pipeline FX chain (Channel EQ shelf + eq gain -> Logic Limiter): input gain, peak envelope with
instant attack (lookahead LOOK ms) and exponential release REL ms, gain reduction to the output ceiling. REL is calibrated against
the Logic pipeline bounce (see calibrate in __main__)."""
import numpy as np
from scipy.ndimage import maximum_filter1d
from scipy.signal import lfilter
SR=22050;LOOK=2.;REL=50.
def _hold(env,a):
    # e[n]=max(env[n],a*e[n-1]) via log-domain running max: log e[n]=max_k(log env[k]+(n-k)log a) = n*log a + cummax(log env[k]-k*log a)
    n=np.arange(len(env));la=np.log(a);v=np.log(np.maximum(env,1e-12))-n*la
    return np.exp(np.maximum.accumulate(v)+n*la)
def limit(x,gain_db,ceil_db,rel_ms=None,look_ms=LOOK):
    rel_ms=REL if rel_ms is None else rel_ms
    y=x*10**(gain_db/20);c=10**(ceil_db/20)
    pk=maximum_filter1d(np.abs(y),size=max(1,int(look_ms*SR/1000))*2+1)
    a=np.exp(-1/(rel_ms*SR/1000));env=np.maximum(pk,0)
    # peak hold with exponential release: e[n]=max(pk[n], a*e[n-1])
    e=_hold(env.astype('f8'),a)
    return y*np.minimum(1.,c/np.maximum(e,1e-12))
