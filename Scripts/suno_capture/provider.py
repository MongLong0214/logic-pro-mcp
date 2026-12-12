"""An authenticated host supplies call(tool_name, arguments) and open_download(url).

The bridge returns dictionaries and a binary context manager. Provider secrets and
signed URLs never enter the filesystem state or the Logic process.
"""
from contextlib import contextmanager
from datetime import datetime
import fcntl
import json
import math
import os
from pathlib import Path
import time
from urllib.parse import urlsplit
import uuid

from .media import (Unavailable, copy_to_cache, file_hash, identity, inspect_wav,
                    midi_observation, require, write_json)


PARTS = {
    "two": ("vocals", "instrumental"),
    "twelve": ("vocals", "backing_vocals", "drums", "bass", "guitar", "keyboard",
               "percussion", "strings", "synth", "fx", "brass", "woodwinds"),
}
VOICE = {"vocals", "backing_vocals"}
BLOCKED = {"requires_credit", "quota_exhausted", "daily_limit_exceeded", "plan_required",
           "no_permission", "invalid_asset", "not_ready", "format_unsupported", "failed",
           "unavailable", "rate_limited", "error"}


def clean_analysis(response):
    """Allow incomplete analysis without copying descriptive metadata."""
    result = {}
    for key in ("bpm", "time_signature", "duration_s"):
        value = response.get(key)
        if type(value) in (float, int) and math.isfinite(value) and value > 0:
            result[key] = value
    for key, fields in (("beats", ("time_s", "bar_position")), ("sections", ("start_s", "end_s"))):
        out = []
        for item in response.get(key) or []:
            if isinstance(item, dict) and all(type(item.get(f)) in (float, int) and
                                               math.isfinite(item[f]) and item[f] >= 0 for f in fields):
                out.append([item[f] for f in fields])
        result[key] = out
    return result


def checkpoint_for(path):
    checkpoint = path.with_suffix(".checkpoint")
    require(not checkpoint.is_symlink(), "invalid_ledger")
    if not checkpoint.exists():
        return None
    try:
        guard = json.loads(checkpoint.read_bytes())
    except ValueError:
        raise Unavailable("invalid_ledger") from None
    require(isinstance(guard, dict) and guard.get("target") == path.name
            and guard.get("digest"), "invalid_ledger")
    if "pending" in guard:
        require(isinstance(guard["pending"], dict) and guard["pending"]
                and identity(guard["pending"]) == guard["digest"], "invalid_ledger")
    return guard


class Provider:
    def __init__(self, root, call, open_download, *, now=time.time, sleep=time.sleep):
        self.root = Path(root)
        self.root.mkdir(parents=True, mode=0o700, exist_ok=True)
        require(not self.root.is_symlink() and self.root.stat().st_mode & 0o077 == 0,
                "private_directory_required")
        self.call, self.download = call, open_download
        self.now, self.sleep = now, sleep

    @contextmanager
    def transaction(self, operation, key):
        path = self.root / (operation + "-" + identity(key) + ".json")
        fd = os.open(path.with_suffix(".lock"), os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            require(not path.is_symlink(), "artifact_changed")
            guarded = operation != "capture"
            checkpoint = path.with_suffix(".checkpoint")
            guard = checkpoint_for(path) if guarded else None
            require(not guarded or not path.exists() or guard, "invalid_ledger")
            if guard and "pending" in guard:
                # Complete exactly the interrupted local write while holding
                # its original lock. Never turn a torn record into a new job.
                write_json(path, guard.pop("pending"))
                write_json(checkpoint, guard)
            try:
                state = json.loads(path.read_bytes()) if path.exists() else {}
            except ValueError:
                state = None
            if guard and identity(state) != guard["digest"]:
                # Only a saved group can be recovered independently. This path
                # permits read-only retrieval and never a creation or click.
                state = guard.get("lookup")
                require(operation == "stems" and isinstance(state, dict) and state.get("group")
                        and state.get("source") == key["id"] and state.get("mode") == key["mode"],
                        "invalid_ledger")
            if path.exists() or guard:
                require(isinstance(state, dict) and state, "invalid_ledger")
                if operation == "studio":
                    require("version" in state and isinstance(state.get("marks"), list)
                            and (not state["marks"] or "full" in state), "invalid_ledger")
                if operation in {"audio_download", "audio_midi"}:
                    require(state.get("source") == key["id"] and
                            ("started" in state or "asset" in state), "invalid_ledger")
                if operation == "stems":
                    require(state.get("source") == key["id"] and state.get("mode") == key["mode"]
                            and state.get("source_sha") and (state.get("group") or state.get("key")),
                            "invalid_ledger")

            def commit():
                if guarded:
                    record = dict(target=path.name, digest=identity(state))
                    if operation == "stems" and state.get("group") and not state.get("refusal"):
                        record["lookup"] = {k: v for k, v in state.items() if k not in ("entries", "status")}
                    write_json(checkpoint, dict(record, pending=state))
                write_json(path, state)
                if guarded:
                    write_json(checkpoint, record)
            yield state, commit
        finally:
            os.close(fd)

    def invoke(self, name, **kwargs):
        try:
            response = self.call(name, kwargs)
        except (TimeoutError, ConnectionError, OSError):
            raise Unavailable("response_lost") from None
        require(isinstance(response, dict), "invalid_response")
        for reason in (response.get("reason"), response.get("status")):
            if reason in BLOCKED:
                raise Unavailable(reason)
        require(not response.get("error"), "provider_error")
        return response

    def poll(self, tool, args, seconds):
        end = self.now() + seconds
        delay = 1
        while True:
            result = self.invoke(tool, **args)
            if result.get("status") not in ("pending", "processing", "queued"):
                return result
            pause = max(delay, float(result.get("retry_after") or result.get("retry_after_s") or 0))
            require(self.now() + pause < end, "provider_timeout")
            self.sleep(pause)
            delay = min(15, delay * 2)

    def balance(self, feature):
        usage = self.invoke("account_usage")
        require(feature in usage.get("features", ()), "no_permission")
        key = "download_credits_remaining" if feature == "audio.download" else "credits_remaining"
        account = usage.get("suno_account", {})
        require(isinstance(account, dict), "invalid_response")
        available = account.get(key)
        require(type(available) in (float, int) and math.isfinite(available), "quota_unknown")
        return available

    def clip(self, clip_id):
        data = self.poll("audio_retrieve", {"id": clip_id}, 900)
        require(data.get("id") == clip_id and data.get("status") == "complete", "version_mismatch")
        metadata = data.get("metadata") or {}
        require(isinstance(metadata, dict) and isinstance(metadata.get("type", ""), str), "invalid_response")
        duration = metadata.get("duration")
        require(type(duration) in (float, int) and math.isfinite(duration) and duration > 0,
                "invalid_duration")
        # audio_retrieve can call a real separated stem "generate". A generic
        # clip ID alone is insufficient authority to spend on separation.
        history = []
        paths = {item.with_suffix(".json") for suffix in ("json", "checkpoint")
                 for item in self.root.glob("stems-*." + suffix)}
        for path in sorted(paths):
            marker = checkpoint_for(path)
            require(marker, "invalid_ledger")
            try:
                if "pending" in marker:
                    # Derive the original key before taking the operation lock.
                    # transaction() then validates and completes the write.
                    state = marker["pending"]
                else:
                    state = json.loads(path.read_bytes()) if path.is_file() and not path.is_symlink() else None
            except ValueError:
                state = None
            if identity(state) != marker["digest"]:
                # A corrupt group cannot establish either membership or mix
                # eligibility. Only its original source may proceed to lookup.
                lookup = marker.get("lookup")
                require(isinstance(lookup, dict) and lookup.get("source") == clip_id
                        and lookup.get("group") and lookup.get("mode") in PARTS
                        and path.stem == "stems-" + identity(dict(id=clip_id, mode=lookup["mode"])),
                        "invalid_ledger")
                continue
            require(isinstance(state, dict) and state, "invalid_ledger")
            key = dict(id=state.get("source"), mode=state.get("mode"))
            require(path.stem == "stems-" + identity(key), "invalid_ledger")
            with self.transaction("stems", key) as (verified, _):
                entries = verified.get("entries")
                if verified.get("status") not in ("complete", "partial"):
                    require(entries is None, "invalid_ledger")
                    continue
                require(isinstance(entries, list) and all(
                    item["source"] == key["id"] and item["mode"] == key["mode"]
                    and item["group"] == verified["group"] for item in entries), "invalid_ledger")
                if entries:
                    history.append(verified)
        member = any(e["id"] == clip_id for group in history for e in group["entries"])
        known_mix = any(group["source"] == clip_id for group in history)
        kind = metadata.get("type") or ""
        finished = known_mix or any(metadata.get(k) for k in
                                    ("concat_clip_ids", "cover_audio_id", "extend_audio_id",
                                     "mashup_clip_ids", "model", "controls"))
        return {"id": clip_id, "seconds": duration, "mix": bool(finished),
                "stem": member or "stem" in kind.lower() or bool(metadata.get("stem_type") or
                                                                  metadata.get("source_audio_id"))}

    def analysis(self, clip_id):
        try:
            result = self.poll("audio_analysis", {"id": clip_id}, 300)
        except Unavailable:
            return {}
        return clean_analysis(result) if result.get("status") == "complete" else {}

    def bind_input(self, operation, digest, audio_id):
        # A second provider ID for the very same input must not trigger an
        # additional charge or borrow the original ID's provenance.
        with self.transaction("binding", [operation, digest]) as (state, commit):
            if state:
                require(state["id"] == audio_id, "duplicate_source")
            else:
                state["id"] = audio_id
                commit()

    def bind_recording(self, operation, media, audio_id):
        # A timestamp or ancillary RIFF chunk can change the file digest
        # without changing the recording or conferring another entitlement.
        pcm = identity([media["pcm_sha256"], media["rate"], media["channels"], media["frames"]])
        self.bind_input(operation + "_pcm", pcm, audio_id)

    def recover_split(self, clip, source_sha, mode):
        """Explicitly resolve a lost response. Never start a new operation."""
        return self._split(clip, source_sha, mode, recovering=True)

    def split(self, clip, source_sha, mode):
        return self._split(clip, source_sha, mode, recovering=False)

    def _split(self, clip, source_sha, mode, *, recovering):
        require(mode in PARTS and 0 < clip["seconds"] <= 960 and not clip["stem"] and
                clip["mix"], "split_unavailable")
        current = self.clip(clip["id"])
        require(current == clip and current["mix"] and not current["stem"], "split_unavailable")
        with self.transaction("audio_download", dict(id=clip["id"], format="wav")) as (receipt, _):
            media = receipt.get("asset")
            require(media and receipt["source"] == clip["id"] and media.get("sha256") == source_sha
                    and media["file"] == source_sha + ".wav" and Path(media["file"]).name == media["file"],
                    "version_mismatch")
            require(inspect_wav(self.root / media["file"]) == media, "artifact_changed")
            require(not media["silent"] and media["frames"] <= 960 * media["rate"], "split_unavailable")
        self.bind_recording(mode, media, clip["id"])
        self.bind_input(mode, source_sha, clip["id"])
        args = {"id": clip["id"], "mode": mode}
        with self.transaction("stems", args) as (state, commit):
            if state:
                require(state["source_sha"] == source_sha and state["source"] == clip["id"]
                        and state["mode"] == mode, "version_mismatch")
                if state.get("refusal"):
                    raise Unavailable(state["refusal"])
                if state.get("status") in ("complete", "partial"):
                    return state["entries"]
                if not state.get("group"):
                    require(recovering and not state.get("recovered") and state.get("key")
                            and 0 <= self.now() - state["created"] < 86400, "creation_unresolved")
                    # Use the exact original key once inside the idempotency
                    # window. A second lost response stops further submission.
                    self.balance("generate.stems")
                    state["recovered"] = True
                    commit()
            else:
                require(not recovering, "creation_unresolved")
                cost = 10 if mode == "two" else 50
                available = self.balance("generate.stems")
                require(available >= cost, "quota_exhausted")
                state.update(source_sha=source_sha, key=str(uuid.uuid4()), created=self.now(),
                             mode=mode, source=clip["id"], cost=cost, before=available)
                commit()
            if "group" not in state:
                require(0 <= self.now() - state["created"] < 86400, "creation_unresolved")
                try:
                    result = self.invoke("audio_stems_create", **args, idempotency_key=state["key"])
                except Unavailable as exc:
                    if str(exc) in BLOCKED - {"rate_limited", "not_ready"}:
                        state["refusal"] = str(exc)
                        commit()
                    raise
                group = result.get("id")
                require(isinstance(group, str) and group, "creation_unresolved")
                state["group"] = group
                commit()
            result = self.poll("audio_stems_retrieve", {"id": clip["id"], "group_id": state["group"]}, 900)
            require(result.get("source_audio_id") == clip["id"] and result.get("mode") == mode
                    and result.get("id") == state["group"], "version_mismatch")
            require(result.get("status") in ("complete", "partial"), "split_unavailable")
            seen, ids, entries = set(), set(), []
            for item in result["stems"]:
                require(isinstance(item, dict), "invalid_response")
                part, take, audio = item["name"], item["take"], item.get("audio_id")
                require(part in PARTS[mode] and take in (1, 2) and (part, take) not in seen,
                        "duplicate_part")
                seen.add((part, take))
                if item.get("status") != "complete":
                    require(result["status"] == "partial", "split_unavailable")
                    continue
                require(audio and audio != clip["id"] and audio not in ids, "duplicate_source")
                ids.add(audio)
                entries.append(dict(part=part, take=take, id=audio, group=state["group"],
                                    source=clip["id"], source_sha=source_sha, mode=mode))
            if result["status"] == "complete":
                require(len(entries) == 2 * len(PARTS[mode]), "split_unavailable")
            state.update(entries=entries, status=result["status"], origin="generate.stems")
            commit()
            return entries

    def wav(self, clip_id):
        return self._asset(clip_id, False)

    def midi(self, selected):
        require(selected["mode"] == "twelve" and selected["part"] in PARTS["twelve"]
                and selected["part"] not in VOICE and not selected["media"]["silent"]
                and selected["id"] != selected["source"], "ineligible_midi")
        # Only a member of this completed group with its own verified WAV
        # can start transcription. A ZIP lane or a relabelled clip cannot.
        fields = ("mode", "source", "source_sha", "group", "take", "part", "id")
        args = dict(id=selected["source"], mode="twelve")
        with self.transaction("stems", args) as (state, _):
            require(state.get("status") in ("complete", "partial")
                    and state["group"] == selected.get("group")
                    and state["source_sha"] == selected.get("source_sha")
                    and any(all(selected.get(k) == row[k] for k in fields)
                            for row in state["entries"]), "ineligible_midi")
            # Only a retrieved Get Stems group conveys the free transcription.
            # Legacy memberships without this evidence retain the paid limit.
            free = state.get("origin") == "generate.stems"
        metadata = selected["media"]
        with self.transaction("audio_download", dict(id=selected["id"], format="wav")) as (state, _):
            require(state.get("source") == selected["id"] and state.get("asset") == metadata,
                    "ineligible_midi")
        require(file_hash(self.root / (metadata["sha256"] + ".wav")) == metadata["sha256"],
                "artifact_changed")
        self.bind_recording("audio_midi", metadata, selected["id"])
        self.bind_input("audio_midi", metadata["sha256"], selected["id"])
        return self._asset(selected["id"], True, midi_cost=0 if free else 10)

    def _asset(self, clip_id, midi, *, midi_cost=10):
        operation = "audio_midi" if midi else "audio_download"
        args = {"id": clip_id}
        if not midi:
            args["format"] = "wav"
        with self.transaction(operation, args) as (state, commit):
            if state:
                require(state["source"] == clip_id, "version_mismatch")
            if "asset" in state:
                item = state["asset"]
                target = self.root / (item["sha256"] + (".mid" if midi else ".wav"))
                require(item["file"] == target.name and file_hash(target) == item["sha256"],
                        "artifact_changed")
                return item
            if state.get("refusal"):
                raise Unavailable(state["refusal"])
            if not state:
                if midi:
                    available = self.balance("audio.midi")
                    require(available >= midi_cost, "quota_exhausted")
                    state.update(before=available, maximum_cost=midi_cost)
                else:
                    # Previously entitled downloads can succeed even at zero.
                    # No automatic debit when the provider asks for confirmation.
                    state.update(download_before=self.balance("audio.download"))
                state.update(source=clip_id, started=self.now())
                commit()
            for _ in range(2):
                try:
                    result = self.poll(operation, args, 300 if midi else 900)
                except Unavailable as exc:
                    if str(exc) in BLOCKED - {"rate_limited", "not_ready"}:
                        state["refusal"] = str(exc)
                        commit()
                    raise
                require(result.get("status") == "ok" and (midi or result.get("format") == "wav"),
                        "invalid_response")
                url = result.get("url", "")
                parts = urlsplit(url)
                require(parts.scheme == "https" and parts.hostname and not parts.username and
                        not parts.path.startswith("/song/"), "invalid_response")
                expiry = result.get("expires_at")
                if isinstance(expiry, str):
                    timestamp = datetime.fromisoformat(expiry.replace("Z", "+00:00"))
                    require(timestamp.tzinfo is not None, "invalid_response")
                    expiry = timestamp.timestamp()
                if expiry and expiry <= self.now():
                    continue
                try:
                    with self.download(url) as body:
                        path = copy_to_cache(body, self.root, 32 * 1024**2 if midi else 2**31,
                                             ".mid" if midi else ".wav")
                except OSError as error:
                    if getattr(error, "code", None) in (401, 403, 410):
                        continue
                    raise Unavailable("download_unavailable") from None
                if midi:
                    tracks = result.get("instruments")
                    require(isinstance(tracks, list) and tracks, "midi_unavailable")
                    require(all(isinstance(entry, dict) for entry in tracks), "invalid_response")
                    counts = [entry.get("note_count") for entry in tracks]
                    require(all(type(n) is int and n >= 0 for n in counts), "invalid_response")
                    item = midi_observation(path, counts)
                else:
                    item = inspect_wav(path)
                state.update(asset=item)
                commit()
                return item
            raise Unavailable("expired_download")
