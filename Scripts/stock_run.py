"""Offline calibration and comparison of installed factory instruments."""
import argparse
import os
from pathlib import Path
import subprocess
import sys

from rank_stock import capture, write
from stock_catalog import collect
from stock_eval import evaluate
from stock_inventory import settings


def main():
    os.umask(0o077)
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('score', type=Path)
    p.add_argument('stems', type=Path)
    p.add_argument('out', type=Path)
    p.add_argument('--library', type=Path, default=Path.home()/'Music/Logic Pro Library.bundle')
    p.add_argument('--clap', type=Path, required=True)
    p.add_argument('--accompaniment', type=Path, required=True)
    p.add_argument('--native', type=Path, help='Directory of previous default isolated bounces')
    p.add_argument('--peaq', action='store_true')
    p.add_argument('--freeze-only', action='store_true')
    p.add_argument('--played-notes', action='store_true',
                   help='Also probe each played pitch and velocity after scoring')
    p.add_argument('--workers', type=int, default=4)
    args = p.parse_args()
    scripts = Path(__file__).resolve().parent
    args.out.mkdir(parents=True,exist_ok=True)
    args.renderer = args.out/'render'
    args.fx = args.out/'fx'
    for program,name in [(args.renderer,'StockRender'),(args.fx,'StockEffects')]:
        subprocess.run(['swiftc','-O',scripts/(name+'.swift'),'-o',program],check=True)
    write(args.out/'host.json',collect(args.library,Path('/Applications/Logic Pro.app')))
    write(args.out/'settings.json',list(settings(args.library,Path('/Applications/Logic Pro.app'))))
    capture(args)
    for mode in ('base','clap','mos'):
        subprocess.run([sys.executable,'-B',scripts/'stock_calibrate.py',args.out,
                        '--library',args.library,'--renderer',args.renderer,'--fx',args.fx,
                        '--mode',mode,'--clap',args.clap,'--workers',str(args.workers)],check=True)
    evaluate(args)
    if not args.freeze_only:
        from stock_report import report
        from stock_coverage import audit
        audit(args)
        (args.out/"report.md").write_text("\n".join(report(args.out))+"\n")


if __name__ == '__main__':
    main()
