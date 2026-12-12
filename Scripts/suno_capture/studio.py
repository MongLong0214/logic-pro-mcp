"""Drive the connected browser's selected Studio tab. No provider HTTP API."""
from datetime import datetime
from pathlib import Path
import re
from urllib.parse import urlsplit
from uuid import UUID, uuid4
from weakref import ref

from .media import Unavailable, copy_to_cache, file_hash, identity, require, stable_file, unpack_lanes


VOICE_NAME = re.compile(r"\b(?:vocals?|vox|acapella|a cappella|lyrics?|singers?|choir|rap|speech)\b", re.I)


def lane_roles(names, roles):
    """The host supplies observed lane types. An unsupported or mixed lane is unresolved."""
    require(len(names) == len(roles) and names)
    result = []
    for name, role in zip(names, roles):
        require(isinstance(name, str) and name.strip())
        require(role in ("voice", "drums", "tonal", "midi", "noise", "vocal_cut", "backing_vocals"))
        if VOICE_NAME.search(name) or role in ("voice", "vocal_cut", "backing_vocals"):
            role = "voice"
        result.append(role)
    return result


def snapshot(browser):
    require(callable(getattr(browser, "snapshot", None)), "browser_capability_unavailable")
    data = browser.snapshot()
    require(data.get("name") and data.get("names") and data.get("position") and
            data["tempo"] > 0 and len(data["meter"]) == 2 and min(data["meter"]) > 0 and
            data["seconds"] >= 0, "version_mismatch")
    return data


_sessions = {}


def arrangement(browser, data):
    project, revision = data.get("project_id"), data.get("revision")
    if all(isinstance(value, str) and value.strip() for value in (project, revision)):
        return identity(["revision", project, revision])
    # With no durable revision the adapter lifetime is a single pinned tab.
    # Never serialize an object address or reuse display metadata across tabs.
    address = id(browser)
    existing = _sessions.get(address)
    if existing and existing[0]() is browser:
        return existing[1]

    def forget(expired):
        current = _sessions.get(address)
        if current and current[0] is expired:
            del _sessions[address]

    try:
        entry = ref(browser, forget), uuid4().hex
    except TypeError:
        raise Unavailable("version_mismatch") from None
    _sessions[address] = entry
    return entry[1]


def observe_arrangement(browser, state, commit):
    """An observed conflict cannot be undone by returning to the earlier tab."""
    require(not state.get("invalidated"), "version_mismatch")
    try:
        data = snapshot(browser)
        if state:
            require(identity(data) == state["version"]
                    and arrangement(browser, data) == state.get("arrangement"), "version_mismatch")
        return data
    except (Unavailable, TypeError, ValueError, KeyError, AttributeError) as error:
        if str(error) == "browser_capability_unavailable":
            raise
        if "full" in state and "archive" not in state:
            state["invalidated"] = True
            commit()
        raise Unavailable("version_mismatch") from None


def song_id(href):
    parsed = urlsplit(href)
    require(parsed.scheme == "https" and parsed.netloc == "suno.com"
            and parsed.path.startswith("/song/"), "invalid_song_link")
    try:
        return str(UUID(parsed.path[6:].rstrip("/")))
    except ValueError:
        raise Unavailable("invalid_song_link") from None


def library(provider):
    args, cursors, songs = dict(downloaded=True, limit=50), set(), []
    while True:
        page = provider.invoke("library_list", **args)
        songs.extend(page["items"])
        cursor = page.get("next_cursor")
        if not cursor:
            return songs
        require(isinstance(cursor, str) and cursor not in cursors, "export_unresolved")
        cursors.add(cursor)
        args["cursor"] = cursor


def export(provider, browser, job, expected, role_evidence):
    """Journal intent before each click, including clicks with no visible reply.

    The browser adapter re-reads the accessibility tree at each observation.
    The same job can recover a notification or a finished download without
    clicking either export again. A second version requires a new job.
    """
    with provider.transaction("studio", job) as (state, commit):
        def observe():
            return observe_arrangement(browser, state, commit)

        current = observe()
        require(job and identity(current) == expected, "version_mismatch")
        if not state:
            state.update(version=expected, arrangement=arrangement(browser, current), marks=[])
            commit()

        if "archive" not in state:
            required = ("click", "links", "downloads", "export_link", "multitrack_key")
            require(all(callable(getattr(browser, name, None)) for name in required),
                    "browser_capability_unavailable")

        def start(key, label):
            if key not in state:
                browser.click("button", "Export menu")
                before = observe()
                state["marks"].append(before)
                state[key] = provider.now()
                commit()
                browser.click("menuitem", label)
                observe()

        def finish(key, value):
            state["marks"].append(observe())
            state[key] = value
            commit()

        def await_result(key, result):
            delay = 1
            while True:
                require(0 <= provider.now() - state[key] < 900, "export_unresolved")
                observe()
                try:
                    item = result()
                except Unavailable as error:
                    if str(error) == "version_mismatch":
                        state["invalidated"] = True
                        commit()
                    raise
                require(0 <= provider.now() - state[key] < 900, "export_unresolved")
                if item:
                    return item
                require(provider.now() + delay < state[key] + 900, "export_unresolved")
                provider.sleep(delay)
                delay = min(15, 2 * delay)

        if "source" not in state:
            if "full" not in state:
                state["prior"] = sorted({item["id"] for item in library(provider)})
                state["links"] = sorted({song_id(s) for s in browser.links("Go to Song")})
            start("full", "Full Song")

            def find_song():
                # A global notification or library arrival alone does not
                # identify the action. Check the tab's own export result.
                receipt = browser.export_link(expected, state["full"])
                if not receipt:
                    return None
                candidate = song_id(receipt)
                require(candidate not in state["links"] and candidate not in state["prior"],
                        "version_mismatch")
                fresh = set()
                for item in library(provider):
                    if item["id"] in state["prior"]:
                        continue
                    require(isinstance(item.get("created_at"), str), "export_unresolved")
                    created = datetime.fromisoformat(item["created_at"].replace("Z", "+00:00"))
                    require(created.tzinfo, "export_unresolved")
                    if state["full"] <= created.timestamp() <= min(provider.now(), state["full"] + 900):
                        fresh.add(item["id"])
                require(not fresh or fresh == {candidate}, "version_mismatch")
                return candidate if fresh else None

            finish("source", await_result("full", find_song))
        clip = provider.clip(state["source"])
        if "archive" not in state:
            if "multi" not in state:
                state["previous"] = [identity(row["key"]) for row in browser.downloads()]
            start("multi", "Multitrack")

            def locate():
                rows = [row for row in browser.downloads()
                        if identity(row["key"]) not in state["previous"] and
                        state["multi"] <= row["started"] <= state["multi"] + 900 and
                        Path(row["path"]).suffix.lower() == ".zip"]
                require(len(rows) <= 1, "version_mismatch")
                if not rows or not rows[0]["complete"]:
                    return None
                # Timing and names alone do not bind a download to this tab.
                token = browser.multitrack_key(expected, state["multi"])
                require(token and identity(rows[0]["key"]) == identity(token), "version_mismatch")
                state["download"] = identity(token)
                path = Path(rows[0]["path"])
                if Path(str(path) + ".crdownload").exists():
                    return None
                before = stable_file(path)
                require(0 < before[2] <= 8 * 1024**3, "invalid_archive")
                with path.open("rb") as stream:
                    dest = copy_to_cache(stream, provider.root, before[2], ".zip")
                require(before == stable_file(path) and dest.stat().st_size == before[2], "artifact_changed")
                return dest.stem

            finish("archive", await_result("multi", locate))
        require(state.get("download") and state["download"] not in state.get("previous", ()),
                "version_mismatch")
        marks = state["marks"]
        require(len(marks) == 4 and all(identity(s) == expected for s in marks), "version_mismatch")
        archive = provider.root / (state["archive"] + ".zip")
        require(file_hash(archive) == state["archive"], "artifact_changed")
        names = marks[0]["names"]
        roles = lane_roles(names, role_evidence)
        lanes = unpack_lanes(archive, provider.root, names)
        require(abs(lanes[0]["frames"] / lanes[0]["rate"] - clip["seconds"]) < 0.01, "version_mismatch")
        # A rendered MIDI lane has a timeline index, never a provider audio ID.
        parts = [dict(part=f"lane-{i}", role=role, media=media, index=i, epoch=expected)
                 for i, (role, media) in enumerate(zip(roles, lanes))]
        grid = {k: marks[0][k] for k in ("tempo", "meter", "position", "seconds")}
        return clip, parts, grid, state["archive"]
