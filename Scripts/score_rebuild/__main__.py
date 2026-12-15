"""Command line entry point for local instrumental reconstruction."""
import argparse
import json
from pathlib import Path

from . import schedule


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mix", type=Path, nargs="?")
    parser.add_argument("stems", type=Path, nargs="?")
    parser.add_argument("--batch", type=Path, help="UTF-8 JSON array of mix and stems paths")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--prepare-only", action="store_true",
                        help="Build instruments and MIDI offline, without qualifying a project.")
    args = parser.parse_args()
    if args.batch and not (args.mix or args.stems):
        rows = schedule.entries(args.batch)
    elif args.mix and args.stems and not args.batch:
        rows = [(args.mix, args.stems)]
    else:
        parser.error("Supply a mix and stem directory or one batch manifest")
    def show(stage, record):
        print(json.dumps(dict(stage=stage, **record), ensure_ascii=False), flush=True)
    results = schedule.run(rows, args.output, args.prepare_only, show)
    return int(any(v["status"] in ("failed", "failed_checks") for v in results))


if __name__ == "__main__":
    raise SystemExit(main())
