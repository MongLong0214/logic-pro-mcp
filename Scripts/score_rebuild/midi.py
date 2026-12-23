"""Write and independently recover every note and controller from a reopened host export."""
from dataclasses import dataclass, replace
import io

import mido

from .arrange import Line
from .beat import Clock, PPQ
from .storage import Refuse, publish, require


@dataclass(frozen=True)
class BentLine(Line):
    """Opt in to signed 14-bit wheel events without changing ordinary score receipts."""
    bends: tuple = ()


def _track(events, end):
    result = mido.MidiTrack()
    previous = 0
    for tick, _, e in sorted(events, key=lambda z: z[:2]):
        require(previous <= tick <= end and tick % 2 == 0, "off_midi_grid")
        result.append(e.copy(time=tick - previous))
        previous = tick
    result.append(mido.MetaMessage("end_of_track", time=end - previous))
    return result


def _tempi(clock):
    return [(clock.bars[i], tempo) for i, tempo in enumerate(clock.tempi)
            if not i or tempo != clock.tempi[i - 1]]


def _meters(clock):
    return [(clock.bars[i], *meter) for i, meter in enumerate(clock.meters)
            if not i or meter != clock.meters[i - 1]]


def _in_force(events):
    """[(tick, *value)] without what Logic writes twice: its own 4/4 before another metre at the start, or a value that stays."""
    last = {tick: value for tick, *value in events}
    ticks = sorted(last)
    return [(t, *last[t]) for i, t in enumerate(ticks) if not i or last[t] != last[ticks[i - 1]]]


def smf(score, *, include_markers=True, channels=None):
    result = mido.MidiFile(type=1, ticks_per_beat=PPQ)
    clock = score.clock
    conductor = [(tick, 0, mido.MetaMessage("time_signature", numerator=over, denominator=under))
                 for tick, over, under in _meters(clock)]
    for tick, tempo in _tempi(clock):
        conductor.append((tick, 1, mido.MetaMessage("set_tempo", tempo=tempo)))
    if include_markers:
        for tick, label in score.markers:
            conductor.append((tick, 2, mido.MetaMessage("marker", text=label)))
    result.tracks.append(_track(conductor, clock.end))
    for i, lane in enumerate(score.lines):
        ch = lane.channel if channels is None else channels[i]
        region = [(0, 0, mido.MetaMessage("track_name", name=lane.region))]
        for tick, c, value in lane.cc:
            region.append((tick, 1, mido.Message("control_change", control=c, value=value, channel=ch)))
        for tick, value in getattr(lane, "bends", ()):
            region.append((tick, 1, mido.Message("pitchwheel", pitch=value, channel=ch)))
        for a, b, k, v in lane.rows:
            region.append((a, 3, mido.Message("note_on", note=k, velocity=v, channel=ch)))
            region.append((b, 2, mido.Message("note_off", note=k, velocity=64, channel=ch)))
        result.tracks.append(_track(region, clock.end))
    out = io.BytesIO()
    result.save(file=out)
    return out.getvalue()


def host_import(score):
    """Avoid factory channel presets that transpose notes during import."""
    channels = [9 if line.channel == 9 else 0 for line in score.lines]
    raw = smf(score, channels=channels) if not score.markers else marker_import(score, channels=channels)
    return _after_a_bar(raw, score) if pickup(score.clock) else raw


# Logic's import keeps its own 4/4 when the first bar is shorter than the second one (1/4, 2/4, 5/8: measured on 13), while the same short bar is read
# right further on. So a pickup is imported behind one bar of 4/4, and that bar is cut out in Logic (locales.cut_lead), which moves the tempo map too.
LEAD = "Lead-in"


def pickup(clock):
    return len(clock.bars) > 2 and clock.bars[1] < clock.bars[2] - clock.bars[1]


def _after_a_bar(content, score):
    raw, bar = mido.MidiFile(file=io.BytesIO(content)), 4 * PPQ
    require(LEAD not in {line.region for line in score.lines} | {name for _, name in score.markers}, "ambiguous_marker")
    conductor, *regions = raw.tracks
    conductor[0:0] = [mido.MetaMessage("time_signature", numerator=4, denominator=4),
                      mido.MetaMessage("set_tempo", tempo=score.clock.tempi[0])]
    conductor[2].time += bar
    for track in regions:
        track[1].time += bar            # after the name
    raw.tracks.append(_track([(0, 0, mido.MetaMessage("track_name", name=LEAD))] + [
        (tick, 1, mido.Message("control_change", control=11, value=127, channel=0)) for tick in (0, bar - 2)], bar))
    out = io.BytesIO()
    raw.save(file=out)
    return out.getvalue()


def marker_import(score, *, channels=None):
    """Disposable import for hosts that omit SMF conductor markers on import.

    Each cue occupies its own controller-only region. The host must convert
    them to global markers and discard the regions before installing banks.
    """
    require(score.markers and len({name for _, name in score.markers}) == len(score.markers),
            "ambiguous_section_names")
    raw = mido.MidiFile(file=io.BytesIO(smf(score, include_markers=False, channels=channels)))
    stops = [t for t, _ in score.markers[1:]] + [score.clock.end]
    for (start, label), stop in zip(score.markers, stops):
        require(0 <= start < stop - 2 and label not in {line.region for line in score.lines},
                "ambiguous_marker")
        events = [(0, 0, mido.MetaMessage("track_name", name=label))]
        for tick in (start, stop - 2):
            events.append((tick, 1, mido.Message("control_change", control=11, value=127, channel=0)))
        raw.tracks.append(_track(events, stop))
    out = io.BytesIO()
    raw.save(file=out)
    return out.getvalue()


def _read(content):
    require(isinstance(content, bytes) and len(content) < 32 << 20, "unreadable_midi")
    try:
        f = io.BytesIO(content)
        data = mido.MidiFile(file=f, clip=False)
        require(f.tell() == len(content) and data.type == 1
                and data.ticks_per_beat in (480, PPQ), "unexpected_midi_format")
    except (OSError, EOFError, ValueError, IndexError, KeyError, TypeError) as exc:
        if isinstance(exc, Refuse):
            raise
        raise Refuse("unreadable_midi") from exc
    scale = PPQ // data.ticks_per_beat
    names, tempos, meter, markers = {}, [], [], []
    for i, track in enumerate(data.tracks):
        tick = 0
        down, rows, controls, bends = {}, [], [], []
        regions, patches = [], []
        channels = set()
        prefix = []
        ended = False
        for e in track:
            require(not ended and e.time >= 0, "invalid_track_time")
            tick += e.time * scale
            if e.type == "end_of_track":
                ended = True
            elif e.type == "set_tempo":
                require(i == 0, "tempo_outside_conductor")
                tempos.append((tick, e.tempo))
            elif e.type == "time_signature":
                require(i == 0, "meter_outside_conductor")
                meter.append((tick, e.numerator, e.denominator))
            elif e.type == "marker":
                markers.append((tick, e.text))
            elif e.type == "track_name":
                regions.append(e.name)
            elif e.type == "instrument_name":
                patches.append(e.name)
            elif e.type == "channel_prefix":
                prefix.append(e.channel)
            elif e.type in ("key_signature", "copyright", "text", "smpte_offset", "midi_port"):
                continue
            elif i and e.type == "control_change":
                require(e.control in (1, 7, 10, 11, 64), "unapproved_controller")
                channels.add(e.channel)
                controls.append((tick, e.control, e.value))
            elif i and e.type == "pitchwheel":
                channels.add(e.channel)
                bends.append((tick, e.pitch))
            elif i and e.type in ("note_on", "note_off"):
                channels.add(e.channel)
                if e.type == "note_on" and e.velocity:
                    require(e.note not in down, "overlapping_unison")
                    down[e.note] = tick, e.velocity
                else:
                    require(e.note in down, "orphan_release")
                    t, velocity = down.pop(e.note)
                    require(t < tick, "missing_note_body")
                    rows.append((t, tick, e.note, velocity))
            else:
                raise Refuse("unexpected_midi_event")
        require(ended and not down, "truncated_export")
        if i:
            require(len(regions) == 1 and regions[0] not in names and len(patches) == 1
                    and len(channels) == 1 and len(prefix) <= 1 and set(prefix) <= channels
                    and rows, "invalid_exported_line")
            names[regions[0]] = (patches[0], tuple(sorted(rows)), tuple(controls), tuple(bends), channels.pop())
    return tempos, meter, tuple(markers), names


def verify(expected, content, *, markers_required=False):
    """Return a score reconstructed from exported events, never the pre-import event array."""
    tempos, meters, markers, observed = _read(content)
    clock = expected.clock
    require(_in_force(meters) == _meters(clock), "meter_changed")
    require(not markers and not markers_required or markers == expected.markers, "markers_changed")
    wanted = _tempi(clock)
    require(len(tempos) == len(wanted) and all(t == u and abs(a - b) <= 5
            for (t, a), (u, b) in zip(tempos, wanted)), "tempo_changed")
    changes = dict(tempos)
    value = changes[0]
    actual = []
    for t in clock.bars[:-1]:
        value = changes.get(t, value)
        actual.append(value)
    after = Clock.make(actual, clock.meter)
    require(set(observed) == {line.region for line in expected.lines}, "regions_changed")
    exported, route = [], []
    for line in expected.lines:
        patch, rows, controls, bends, channel = observed[line.region]
        require(bends == getattr(line, "bends", ()), "bends_changed")
        require(patch == line.name, "instrument_changed")
        require(rows == line.rows and controls == line.cc, "performance_changed")
        # Logic can rewrite a track's input channel. Delivery files restore GM routing.
        route.append(channel)
        wheel = dict(bends=bends) if isinstance(line, BentLine) else {}
        exported.append(replace(line, rows=rows, cc=controls, **wheel))
    proof = dict(notes=sum(len(line.rows) for line in exported), regions=len(exported),
                 exportChannels=route, markersInExport=len(markers),
                 peakTempoErrorUs=max(abs(i - j) for i, j in zip(clock.tempi, actual)),
                 peakClockErrorMs=max(abs(a - b) for a, b in zip(after.starts, clock.starts)) * 1000)
    return replace(expected, clock=after, lines=tuple(exported)), proof


def deliver(expected, content, folder):
    score, _ = verify(expected, content)
    results = {}
    for line in score.lines:
        name = line.region + ".mid"
        payload = smf(replace(score, lines=(line,)))
        require(name not in results, "ambiguous_stem")
        results[name] = publish(folder / name, payload)
    return results
