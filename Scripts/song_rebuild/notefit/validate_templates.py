"""Rule-5 check: predict the manifest's validation notes from templates + ladder (release = project default 0 ms) and compare
with the Logic bounce: waveform SNR and mean |band dB| (dv11 40-band features, cells where either side >= -80 dB).
The release-0 tail R0 is the note fit's own (notefit.calib_r0.resolve: calibrated on the build's Logic baseline run).
argv: manifest folder out.json song_dir native_run"""
import sys,json
from pathlib import Path
import numpy as np
from scipy.signal import resample_poly
from stock_distance import bands,power,db
from Scripts.score_rebuild import unattended
from notefit.templates import Bank,HR
def main():
    man,folder=Path(sys.argv[1]),Path(sys.argv[2]);score=unattended.read_score(folder);out=[]
    from notefit import calib_r0
    r0=calib_r0.resolve(folder,sys.argv[4],sys.argv[5],man);print('R0',json.dumps(r0),flush=True)
    for l in score.lines:
        try:B=Bank(man,folder,l)
        except (IndexError,FileNotFoundError):continue
        for n in B.val:
            a=round(n['start_s']*HR);b=round(n['stop_s']*HR);L=b-a+int(n['tail_s']*HR)
            act=B.wave[a:a+L];miss=B.miss;pred=B.note(n['pitch'],n['velocity'],b-a,0.);pred=np.pad(pred,(0,max(0,L-len(pred))))[:L]
            snr=10*np.log10(np.sum(act**2)/max(np.sum((act-pred)**2),1e-20))
            F=lambda x:db(bands(power(resample_poly(x,22050,HR)),40));A,P=F(act),F(pred);c=np.maximum(A,P)>=-80
            r=dict(part=l.role,pitch=n['pitch'],velocity=n['velocity'],length_s=round(n['stop_s']-n['start_s'],3),templated=B.miss==miss,
                   snr_db=round(float(snr),2),band_mae_db=round(float(np.abs(A-P)[c].mean()),3) if c.any() else 0.,
                   level_err_db=round(float(10*np.log10(np.sum(pred**2)/max(np.sum(act**2),1e-20))),3),r0=r0['R0'])
            out.append(r);print(json.dumps(r),flush=True)
    Path(sys.argv[3]).write_text(json.dumps(out,indent=1))
if __name__=='__main__':main()
