"""Host-side Suno capture. No Logic process, credentials or network client."""

from .media import Unavailable, file_hash, identity, require, same_format
from .observations import dictionary, observe
from .provider import PARTS, Provider, VOICE
from .reference import bounds, freeze, mix_options, studio_mix
from .studio import arrangement, export, lane_roles, observe_arrangement

__all__ = ["Provider", "suno_capture"]


def _stem_media(provider, clip, full, mode):
    require(clip["mix"] and not clip["stem"] and clip["seconds"] <= 960, "split_unavailable")
    entries = provider.split(clip, full["sha256"], mode)
    for item in entries:
        try:
            media = provider.wav(item["id"])
        except Unavailable as exc:
            if str(exc) in ("requires_credit", "invalid_asset", "format_unsupported", "download_unavailable"):
                continue
            raise
        same_format(full, media)
        part = item["part"]
        role = "voice" if part in VOICE else ("drums" if part in ("drums", "percussion")
                                             else "noise" if part == "fx" else "tonal")
        yield dict(**item, epoch=full["sha256"], media=media, role=role)


def _artifacts(value):
    if isinstance(value, dict):
        if "sha256" in value and "file" in value:
            yield value
        for item in value.values():
            yield from _artifacts(item)
    elif isinstance(value, list):
        for item in value:
            yield from _artifacts(item)


def _reuse(provider, job, request):
    with provider.transaction("reference", job) as (state, _):
        if not state:
            return None
        plan = state["plan"]
        require(plan["request"] == request and identity(plan) == state["digest"], "reference_changed")
        if plan["archive"]:
            archive = provider.root / (plan["archive"] + ".zip")
            require(archive.parent == provider.root and file_hash(archive) == plan["archive"],
                    "artifact_changed")
        for media in _artifacts(plan):
            path = provider.root / media["file"]
            require(path.parent == provider.root and path.name == media["sha256"] + path.suffix
                    and file_hash(path) == media["sha256"], "artifact_changed")
        for part in plan["parts"]:
            if "observation" in part:
                key = part["observation"]
                with provider.transaction("observation", key) as (saved, _):
                    require(identity(saved) == key, "artifact_changed")
        return {"digest": state["digest"], **plan}


def _select(provider, job, request, clip_id, browser, version, roles, instrumental,
            master_id, models, eligible):
    grid = {}
    archive = None
    if browser:
        clip, lanes, grid, archive = export(provider, browser, job, version, roles)
    else:
        clip = provider.clip(clip_id)
    source = clip["id"]
    try:
        full = provider.wav(source)
    except Unavailable as error:
        if not browser or str(error) not in ("requires_credit", "no_permission", "quota_exhausted"):
            raise
        require(not instrumental and master_id is None)
        full = None
    # A library duration can include encoder padding. It does not define
    # the PCM clock. Studio still requires a unique, duration-bound export,
    # and every paired WAV below must have exactly the same frame count.
    analysis = provider.analysis(source)
    original = full if instrumental else None
    if master_id:
        require(master_id != source)
        master = provider.clip(master_id)
        require(not master["stem"], "invalid_source")
        original = provider.wav(master_id)
        same_format(full, original)
    limits = bounds(full or lanes[0]["media"], grid, analysis)
    if browser:
        require(not instrumental or all(p["role"] != "voice" for p in lanes))
        selection = studio_mix(provider.root, full, lanes, version, limits, original)
        epoch = version
    else:
        require(full["frames"] <= 960 * full["rate"], "split_unavailable")
        epoch = full["sha256"]
        entries = list(_stem_media(provider, clip, full, "twelve"))
        # A second separation cannot reconstruct a missing instrument lane.
        require(eligible.issubset({entry["part"] for entry in entries}))
        paired = [] if original else list(_stem_media(provider, clip, full, "two"))
        selection = mix_options(provider.root, full, epoch, entries, paired, limits, original)
    parts = selection["parts"]
    require(set(models).issubset({p["part"] for p in parts if not p["media"]["silent"]}),
            "invalid_instrument_model")
    return dict(selection, source=source, request=request, epoch=epoch, full=full,
                provider_seconds=clip["seconds"], over_unity=selection["mix"]["peak"] > 1,
                master_id=master_id, archive=archive, analysis=analysis, grid=grid,
                audit_boundaries=limits, origin=0)


def _capture(provider, job, *, clip_id=None, browser=None, version=None, roles=None,
             instrumental=False, master_id=None, instruments=None):
    require(bool(job) and bool(clip_id) != bool(browser), "invalid_source")
    require(not (instrumental and master_id), "invalid_source")
    models = instruments or {}
    binding = None
    if browser:
        with provider.transaction("studio", job) as (state, commit):
            current = observe_arrangement(browser, state, commit)
            binding = arrangement(browser, current)
    request = identity([clip_id, version, roles, instrumental, master_id, models, binding])
    with provider.transaction("intent", job) as (prior, _):
        require(not prior or prior["request"] == request, "reference_changed")
    if browser:
        require(version and roles, "version_mismatch")
        require(identity(current) == version, "version_mismatch")
        observed = lane_roles(current["names"], roles)
        eligible = {f"lane-{i}" for i, role in enumerate(observed) if role != "voice"}
        require(not instrumental or "voice" not in observed)
    else:
        require(roles is None and version is None, "invalid_source")
        eligible = set(PARTS["twelve"]) - VOICE
    require(isinstance(models, dict) and set(models).issubset(eligible), "invalid_instrument_model")
    for model in models.values():
        require(isinstance(model, dict) and isinstance(model.get("instrument"), str)
                and model["instrument"].strip() and isinstance(model.get("harmonics"), list),
                "invalid_instrument_model")
        # Refuse malformed models before any browser action or paid split.
        dictionary(48000, 8192, model["harmonics"])
    with provider.transaction("intent", job) as (prior, commit):
        if prior:
            require(prior["request"] == request, "reference_changed")
        else:
            prior["request"] = request
            commit()
    cached = _reuse(provider, job, request)
    if cached:
        return cached
    # Commit the complete selection before starting any transcription.
    # Later optional analysis cannot alter a frozen version or its boundaries.
    with provider.transaction("selection", job) as (saved, commit):
        if saved:
            plan = saved["plan"]
            require(saved.get("key") == identity(plan) and plan["request"] == request,
                    "reference_changed")
            for media in _artifacts(plan):
                path = provider.root / media["file"]
                require(path.parent == provider.root and path.name == media["sha256"] + ".wav"
                        and file_hash(path) == media["sha256"], "artifact_changed")
            if plan["archive"]:
                archive = provider.root / (plan["archive"] + ".zip")
                require(archive.parent == provider.root and file_hash(archive) == plan["archive"],
                        "artifact_changed")
        else:
            plan = _select(provider, job, request, clip_id, browser, version, roles, instrumental,
                           master_id, models, eligible)
            saved.update(key=identity(plan), plan=plan)
            commit()
    parts = plan["parts"]
    for part in parts:
        if part["media"]["silent"]:
            continue
        if "id" in part:
            try:
                part["midi"] = provider.midi(part)
            except Unavailable as exc:
                if str(exc) in ("artifact_changed", "duplicate_source", "ineligible_midi"):
                    raise
                part["midi_failure"] = str(exc)
        model = models.get(part["part"])
        if model:
            part["instrument"] = model["instrument"]
        observation = observe(provider.root, part, model=model["harmonics"] if model else None)
        with provider.transaction("observation", identity(observation)) as (state, commit):
            if state:
                require(state == observation, "artifact_changed")
            else:
                state.update(observation)
                commit()
        part["observation"] = identity(observation)
    return freeze(provider, job, plan)


def suno_capture(provider, job, **source):
    """Return only named failures. Do not log provider errors or protected paths."""
    try:
        with provider.transaction("capture", job):
            result = _capture(provider, job, **source)
        return {"status": "ok", "manifest": result}
    except Unavailable as error:
        return {"status": "unavailable", "reason": str(error)}
    except (OSError, TypeError, ValueError, IndexError, KeyError, OverflowError, RuntimeError):
        return {"status": "unavailable", "reason": "invalid_capture"}
