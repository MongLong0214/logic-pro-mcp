"""Verify private capture artifacts offline. Emit no paths, labels, IDs or links."""
import argparse
import json
from pathlib import Path

from .media import Unavailable, require
from .reference import read_record, validate_receipt


def verify(path):
    key = path.stem[len("reference-"):]
    require(path.name == "reference-" + key + ".json" and len(key) == 64
            and all(c in "0123456789abcdef" for c in key), "invalid_receipt")
    return validate_receipt(path.parent, key, read_record(path))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("receipt", type=Path)
    try:
        print(json.dumps(verify(parser.parse_args().receipt), sort_keys=True))
    except (Unavailable, OSError, RuntimeError, ValueError, KeyError, IndexError, TypeError):
        raise SystemExit("capture verification failed") from None
