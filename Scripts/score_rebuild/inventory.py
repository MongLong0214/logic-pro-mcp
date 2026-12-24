"""Discover instruments from filenames, without song templates or known-take hashes."""
from collections import defaultdict, deque
from dataclasses import dataclass, replace
import io
import math
from pathlib import Path
import re
from typing import Optional
import unicodedata

import mido
import numpy as np
from scipy.signal import resample_poly
import soundfile as sf

from .notes import Note
from .storage import check_dir, data, digest, display, key, reading, regular, require, Refuse

# Take numbers often directly touch the label. Keep letter boundaries so
# "rap" inside "Trap" cannot remove an instrumental stem.
VOCAL = re.compile(
    r"(?:^|[\W_\d])(?:(?:lead|backing|background|main)?(?:vocals?|vox)|vocalise|"
    r"voices?|singing|rap|choir|bgv|acapella|a\s*cappella|whispers?|"
    r"(?:메인|리드|백|서브)?보컬|목소리)(?:$|[\W_\d])", re.I)
# "Chorus" is also an effect and a song section: it names a vocal part only
# when no instrument family does ("Chorus Guitar" is a guitar).
CHORUS = re.compile(r"(?:^|[\W_\d])(?:chorus|코러스)(?:$|[\W_\d])", re.I)
FAMILIES = (
    ("percussion", r"percussions?|percs?|shaker|maracas|tambourine|congas?|bongos?|handclaps?|퍼커션|타악기"),
    ("drums", r"drums?|drumkit|kick|snare|tom|hi[ -]?hats?|hats?|cymbals?|kit|드럼"),
    ("bass", r"bass|contrabass|subbass|베이스"),
    ("guitar", r"guitar|gtr|fret|ukulele|banjo|mandolin|기타"),
    ("keyboard", r"keyboards?|keys|piano|organ|ep|rhodes|clav|harpsichord|건반|키보드|피아노"),
    ("brass", r"brass|horns?|sax(?:ophone)?|trumpet|trombone|관악기|금관"),
    ("woodwinds", r"winds?|woodwinds?|flute|clarinet|oboe|bassoon|목관|목관악기"),
    ("strings", r"strings?|violin|viola|fiddle|cello|harp|스트링|현악기"),
    ("synth", r"synth(?:esizer)?s?|pads?|leads?|arps?|신스"),
    ("effects", r"effects?|sfx|fx|tape|echo(?:es)?|delay|ambience|noise|rain|reverb|효과음"),
)


def label(path):
    name = re.sub(r"^\s*\d+[\s._-]+", "", path.stem)
    return display(re.sub(r"[_]+", " ", name))


def family(name):
    for role, keywords in FAMILIES:
        if re.search(r"(?:^|[\W_])(?:" + keywords + r")(?:$|[\W_])", name, re.I):
            return role
    return "instrument"


def vocal(name):
    return bool(VOCAL.search(name) or (CHORUS.search(name) and family(name) == "instrument"))


def normalized(text):
    return " ".join(re.findall(r"[^\W_]+", unicodedata.normalize("NFKC", text).casefold()))


@dataclass(frozen=True)
class File:
    path: Path
    sha: str
    frames: int = 0
    rate: int = 0
    channels: int = 0
    peak: float = 0.
    rms: float = 0.
    span: int = 0  # frames (at this file's rate) to pad/trim to on decode; 0 keeps the file's own length

    @property
    def seconds(self):
        return self.frames / self.rate


@dataclass(frozen=True)
class Part:
    name: str
    role: str
    clip: File
    midi: tuple
    muted: bool = False


@dataclass(frozen=True)
class Song:
    title: str
    mix: File
    parts: tuple
    excluded: tuple
    unused: tuple
    folder: Path
    digest: str
    supplied: tuple = ()
    doubled: tuple = ()     # per part: supplied notes that only repeat the strike of another channel
    exports: tuple = ()
    skipped: tuple = ()
    export_folder: Optional[Path] = None
    metre: Optional[File] = None     # metre.json beside the mix: the metres as the user names them


# Stems exported from the same session can end a few ms apart from the mix (export tail rounding, encoder
# padding). 50 ms is below one 16th note at 300 BPM (50 ms) and far below any musical event, so such a stem is
# the same recording: decode() zero-pads or trims it to the mix length. Anything longer is a different take.
LENGTH_TOLERANCE = 0.050


# Silent-part rule (A8), shared with the frozen scorer: a part is silent iff no frame of any D-v1.1 band of its
# stem reaches the D-v1.1 masking floor max(mix band - MASK_DB, FLOOR_DB). D clamps every cell to that floor, so a
# part below it everywhere cannot change D (muting it is free); a part above it anywhere is scored and must be
# rebuilt. Band definition, loader and floor come from Scripts/song_rebuild/dv11.py and Scripts/stock_distance.py.
def _scorer():
    import importlib.util, sys
    scripts = Path(__file__).resolve().parents[1]
    if str(scripts) not in sys.path:
        sys.path.append(str(scripts))
    if "dv11" not in sys.modules:
        spec = importlib.util.spec_from_file_location("dv11", scripts / "song_rebuild" / "dv11.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        sys.modules["dv11"] = module
    import stock_distance, stock_trials
    return sys.modules["dv11"], stock_distance, stock_trials


_FLOORS = {}


def floor(mix):
    """D-v1.1 masking floor per scorer frame and band: max(mix band - MASK_DB, FLOOR_DB)."""
    dv11, sd, st = _scorer()
    if mix.sha not in _FLOORS:
        _FLOORS[mix.sha] = np.maximum(sd.db(sd.bands(sd.power(st.audio(mix.path)), 40)) - dv11.MASK_DB, dv11.FLOOR_DB)
    return _FLOORS[mix.sha]


def silent(clip, mix):
    dv11, sd, st = _scorer()
    floor_ = floor(mix)
    level = sd.db(sd.bands(sd.power(st.audio(clip.path)), 40))
    k = min(len(level), len(floor_))
    return not bool((level[:k] >= floor_[:k]).any())


def audio(path):
    h = digest(path)
    with reading(path) as fp, sf.SoundFile(fp) as f:
        require(f.format in ("WAV", "WAVEX", "RF64") and f.channels in (1, 2)
                and f.subtype in ("PCM_16", "PCM_24", "PCM_32", "FLOAT", "DOUBLE")
                and 8000 <= f.samplerate <= 192000 and 0 < len(f), "unsupported_audio")
        frames, peak, energy = 0, 0., 0.
        for block in f.blocks(blocksize=65536, dtype="float64", always_2d=True):
            require(np.isfinite(block).all(), "invalid_pcm")
            frames += len(block)
            energy += float(np.sum(block * block))
            peak = max(peak, float(np.max(np.abs(block))))
        require(frames == len(f) and peak <= 16, "invalid_pcm")
        out = File(path, h, frames, f.samplerate, f.channels, peak,
                   math.sqrt(energy / (frames * f.channels)))
    require(h == digest(path), "input_changed")
    return out


def decode(source, rate):
    """Return a stereo copy. The original is read-only even for mono or mixed rates."""
    with reading(source.path) as fp, sf.SoundFile(fp) as f:
        require((f.samplerate, f.channels, len(f)) == (source.rate, source.channels, source.frames),
                "input_changed")
        require(f.frames * f.channels <= 160_000_000, "recording_too_long")
        x = f.read(dtype="float32", always_2d=True)
    require(digest(source.path) == source.sha and np.isfinite(x).all(), "input_changed")
    frames = source.frames
    if source.span:
        frames = source.span
        x = np.pad(x[:frames], ((0, max(0, frames - len(x))), (0, 0)))
    if rate != source.rate:
        g = math.gcd(rate, source.rate)
        x = resample_poly(x, rate // g, source.rate // g, window=("kaiser", 9.), axis=0)
        x = x[:round(frames * rate / source.rate)]
    if source.channels == 1:
        x = np.repeat(x, 2, axis=1)
    return x


def _track_name(name):
    # SMF text has no charset tag. Latin-1 preserves each byte so a legacy
    # label on one track cannot prevent decoding UTF-8 on another.
    try:
        name = name.encode("latin1").decode("utf-8-sig")
    except UnicodeDecodeError:
        pass
    return unicodedata.normalize("NFC", name)


def _tracks(source):
    """Parse supplied alternatives in real time, preserving overlapping voices and tempo events."""
    raw = data(source.path, 8 << 20)
    require(digest(source.path) == source.sha, "input_changed")
    try:
        smf = mido.MidiFile(file=io.BytesIO(raw), clip=False, charset="latin1")
        require(smf.type in (0, 1) and smf.ticks_per_beat > 0, "unsupported_smf")
        result = defaultdict(list)
        # A tempo map can be on another track. Note ownership remains per track.
        ordered = []
        for lane, track in enumerate(smf.tracks):
            tick = 0
            for i, e in enumerate(track):
                tick += e.time
                if e.type in ("set_tempo", "note_on", "note_off"):
                    ordered.append((tick, lane, i, e))
        elapsed, last, tempo = 0, 0, 500000
        held = defaultdict(deque)
        for tick, track, _, e in sorted(ordered):
            elapsed += (tick - last) * tempo
            now = elapsed / (smf.ticks_per_beat * 1000000)
            last = tick
            if e.type == "set_tempo":
                require(e.tempo > 0, "invalid_tempo")
                tempo = e.tempo
                continue
            key = track, e.channel, e.note
            if e.type == "note_on" and e.velocity:
                held[key].append((now, e.velocity))
            else:
                require(held[key], "orphan_release")
                t, v = held[key].popleft()
                if now > t:
                    result[track].append(Note(t, now, e.note, v))
        require(not any(held.values()), "missing_release")
    except (OSError, EOFError, ValueError, KeyError, IndexError, TypeError) as exc:
        if isinstance(exc, Refuse):
            raise
        raise Refuse("invalid_midi") from exc
    return [(_track_name(smf.tracks[i].name), sorted(rows)) for i, rows in sorted(result.items())]


def events(source):
    return sorted(n for _, rows in _tracks(source) for n in rows)


def export_paths(source):
    paths = check_dir(source).iterdir() if source.is_dir() else (source,)
    return sorted(p for p in paths
                  if p.suffix.lower() in (".mid", ".midi") and not p.name.startswith("."))


def lanes(source, *, per_part=False, stems=frozenset()):
    """`stems` holds normalized stem names; a track named after one keeps that name."""
    if per_part and vocal(label(source.path)):
        return {}
    tracks = _tracks(source)
    # A parsed, note-free part leaves its stem uncovered. The binder reports
    # every missing active part and records quiet skips in the same pass.
    if per_part:
        rows = sorted(n for name, notes in tracks if not vocal(name) for n in notes)
        return {label(source.path): rows} if rows else {}
    require(tracks, "empty_midi")
    if len(tracks) == 1:
        name, notes = tracks[0]
        filename = label(source.path)
        if vocal(name) or vocal(filename):
            return {}
        if not name.strip() or (normalized(name) not in stems
                                and family(name) == "instrument" and family(filename) != "instrument"):
            name = filename
        return {name: notes}
    grouped = defaultdict(list)
    for name, notes in tracks:
        require(name.strip(), "ambiguous_track_names")
        grouped[name].extend(notes)
    return {name: sorted(rows) for name, rows in grouped.items()}


def _bind(samples, alternatives):
    routed = defaultdict(list)
    unused = []
    for clip in alternatives:
        target = normalized(label(clip.path))
        # Exact names win over take numbers, which win over unique family matches.
        base = re.sub(r"(?: (?:take|ver|version|midi))? \d+$", "", target)
        by_name = [x for x in samples if normalized(label(x.path)) == target]
        if not by_name:
            by_name = [x for x in samples if normalized(label(x.path)) == base]
        if not by_name and family(base) != "instrument":
            by_name = [x for x in samples if family(label(x.path)) == family(base)]
        if len(by_name) == 1:
            routed[by_name[0].path].append(clip)
        else:
            unused.append(clip)
    return routed, tuple(unused)


def _files(folder):
    return sorted((p for p in folder.iterdir()
                   if p.suffix.casefold() in (".wav", ".mid", ".midi") and not p.name.startswith(".")),
                  key=lambda p: (normalized(p.name), p.name))


def collect(mix, folder):
    mix, folder = Path(mix).absolute(), check_dir(folder)
    require(mix.suffix.casefold() == ".wav", "mix_wav_required")
    master = audio(mix)
    require(master.peak > .001, "silent_mix")
    title = display(mix.stem)
    samples, excluded, midi = [], [], []
    names = set()
    paths = _files(folder)
    require(len(paths) <= 512, "too_many_files")
    for p in paths:
        regular(p)
        if p == mix:
            continue
        name = label(p)
        require(not p.samefile(mix), "mix_alias")
        if vocal(name):
            excluded.append(File(p, digest(p)))
        elif p.suffix.casefold() != ".wav":
            midi.append(File(p, digest(p)))
        else:
            require(normalized(name) not in names, "ambiguous_stems")
            names.add(normalized(name))
            take = audio(p)
            gap = abs(take.seconds - master.seconds)
            require(gap <= max(1 / min(take.rate, master.rate), LENGTH_TOLERANCE), "duration_mismatch")
            if gap > 1 / min(take.rate, master.rate):
                take = replace(take, span=round(master.seconds * take.rate))
            samples.append(take)
    require(samples and any(t.peak > .001 for t in samples), "no_instrumental_audio")
    routed, unused = _bind(samples, midi)
    parts = tuple(Part(label(p.path), family(label(p.path)), p, tuple(routed[p.path])) for p in samples)
    named = mix.with_name("metre.json")
    named = File(named, digest(named)) if named.exists() else None
    entries = [(v.path.name, v.sha) for v in (master, *samples, *midi, *excluded, *([named] if named else []))]
    require(paths == _files(folder), "input_changed")
    return Song(title, master, parts, tuple(excluded), unused, folder, key(entries), metre=named)


def verify(source):
    if source.export_folder is not None:
        require(export_paths(source.export_folder) == [f.path for f in source.exports], "input_changed")
    values = [p.clip for p in source.parts if p.clip is not None] + [f for p in source.parts for f in p.midi]
    values.extend(source.excluded)
    values.extend(source.unused)
    present = {v.path for v in values}
    require(present == set(_files(source.folder)) - {source.mix.path}, "input_changed")
    for v in [source.mix, *source.exports, *([source.metre] if source.metre else [])] + values:
        require(digest(v.path) == v.sha, "input_changed")


def accompaniment(song):
    """Sum every non-vocal stem, including sub-threshold recordings, without gain changes."""
    rate, frames = song.mix.rate, song.mix.frames
    require(frames <= 80_000_000, "recording_too_long")
    total = np.zeros((frames, 2), dtype="<f8")
    for part in song.parts:
        clip = part.clip
        if clip is None:
            continue
        if clip.rate == rate:
            with reading(clip.path) as fp, sf.SoundFile(fp) as f:
                offset = 0
                for block in f.blocks(blocksize=65536, dtype="float64", always_2d=True):
                    count = min(len(block), frames - offset)
                    total[offset:offset + count] += block[:count]
                    offset += count
            require(digest(clip.path) == clip.sha, "input_changed")
        else:
            audio = decode(clip, rate)
            total[:len(audio)] += audio[:frames]
    return total


def freeze_accompaniment(song, folder):
    from scipy.io import wavfile
    from .storage import publish

    buffer = io.BytesIO()
    wavfile.write(buffer, song.mix.rate, accompaniment(song).astype("<f4"))
    return publish(folder / "Accompaniment.wav", buffer.getvalue())
