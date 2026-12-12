"""Verify private capture artifacts offline. Emit no paths, labels, IDs or links."""
import argparse
import json
from pathlib import Path

from .media import (Unavailable, file_hash, identity, inspect_wav, midi_observation,
                    require, same_format, stable_file)
from .reference import checked_path, valid_parts


def verify(path):
    root = path.parent
    stable_file(path)
    receipt = json.loads(path.read_bytes())
    plan = receipt["plan"]
    require(identity(plan) == receipt["digest"], "reference_changed")
    target = plan["reference_class"]
    require(target in ("matched_original", "matched_stem_sum", "matched_separation"))
    parts = plan["parts"]
    active = valid_parts(parts, plan["epoch"])
    summary = dict(digest=receipt["digest"], reference_class=target, over_unity=plan["over_unity"],
                   active=len(active), inactive=len(parts)-len(active), midi_files=0,
                   provider_notes=0, local_observations=0, rendered_midi_lanes=0)
    mix = plan["mix"]
    seen = set()
    for media in [mix, plan["full"]] + [p["media"] for p in parts]:
        if media is not None and media["sha256"] not in seen:
            same_format(mix, media)
            require(inspect_wav(checked_path(root, media)) == media, "artifact_changed")
            seen.add(media["sha256"])
    for p in active:
        key = p["observation"]
        local = root / ("observation-" + identity(key) + ".json")
        stable_file(local)
        observation = json.loads(local.read_bytes())
        require(identity(observation) == key and observation["source"] == p["media"]["pcm_sha256"]
                and observation["rate"] == mix["rate"], "artifact_changed")
        summary["local_observations"] += 1
        if p["role"] == "midi" and "index" in p:
            require("id" not in p)
            summary["rendered_midi_lanes"] += 1
        if "midi" in p:
            smf = p["midi"]
            midi_path = root / (smf["sha256"] + ".mid")
            require(midi_path.parent == root and "id" in p and
                    midi_observation(midi_path, smf["counts"]) == smf, "artifact_changed")
            summary["midi_files"] += 1
            summary["provider_notes"] += sum(smf["counts"])
    if plan["archive"]:
        archive = root / (plan["archive"] + ".zip")
        require(archive.parent == root and file_hash(archive) == plan["archive"], "artifact_changed")
    return dict(summary, rate=mix["rate"], channels=mix["channels"], frames=mix["frames"],
                checked_wavs=len(seen), mix_pcm_sha256=mix["pcm_sha256"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("receipt", type=Path)
    try:
        print(json.dumps(verify(parser.parse_args().receipt), sort_keys=True))
    except (Unavailable, OSError, RuntimeError, ValueError, KeyError, IndexError, TypeError):
        raise SystemExit("capture verification failed") from None
