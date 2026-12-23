"""Change named notes, or a track's Sampler instrument, in an existing Logic project. The project stays as it is: the server's offline_edit writes a copy,
which Logic opens, saves and closes twice; then everything the request does not name is compared.
argv: project.logicx request.json new.logicx   (LPM_SERVER: the LogicProMCP program; Logic holds no open document)
request: {"base": sha256 of the ProjectData the caller looked at (optional),
          "edits": [{"region": "Bass Line", "bar": 17, "beat": 4, "pitch": 43, "set": {"pitch": 45, "length": 1.5}},
                    {"track": "Keys 2", "set": {"instrument": "Keys"}}]}
Bars, beats and set are those of edits.py: wanted values, nothing relative. A request the project already holds writes nothing and says so."""
import hashlib, json, os, queue, struct, subprocess, sys, threading, time
from pathlib import Path
from Scripts.score_rebuild.beat import PPQ
from Scripts.score_rebuild.storage import require
from edits import FIELDS, NEAR

FIRST = 38400                          # tick of bar 1 in a project file
SAME = ('channels', 'tempo_map', 'markers', 'time_signatures', 'automation')


class Server:
    """The MCP server on its standard streams."""

    def __init__(self, program):
        self.p = subprocess.Popen([str(program)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1); self.n, self.lines = 0, queue.Queue()
        threading.Thread(target=lambda: [self.lines.put(x) for x in self.p.stdout], daemon=True).start()
        self.ask('initialize', dict(protocolVersion='2024-11-05', capabilities={}, clientInfo=dict(name='song-rebuild', version='1')))
        self.p.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n')

    def ask(self, method, params, seconds=300):
        self.n += 1; self.p.stdin.write(json.dumps(dict(jsonrpc='2.0', id=self.n, method=method, params=params)) + '\n'); end = time.monotonic() + seconds
        while True:
            try:m = json.loads(self.lines.get(timeout=max(.1, end - time.monotonic())))
            except queue.Empty:require(False, 'server_does_not_answer')
            if m.get('id') == self.n:return m

    def __call__(self, command, **params):
        m = self.ask('tools/call', dict(name='logic_project', arguments=dict(command=command, params=params))); require('result' in m, 'server_error')
        return json.loads(m['result']['content'][0]['text'])

    def close(self):
        self.p.stdin.close()
        try:self.p.wait(10)
        except subprocess.TimeoutExpired:self.p.terminate(); self.p.wait(10)


def data(project):return Path(project) / 'Alternatives/000/ProjectData'
def sha(project):return hashlib.sha256(data(project).read_bytes()).hexdigest()


def samplers(project):
    """{channel: name of the Sampler instrument in its instrument slot}, from the file."""
    d, at, label, out = data(project).read_bytes(), 24, {}, {}
    while at + 36 <= len(d):
        size, owner, slot = struct.unpack_from('<I', d, at + 28)[0], *(struct.unpack_from('<H', d, at + i)[0] for i in (14, 18)); p = d[at + 36:at + 36 + size]
        if d[at:at + 4] == b'OCuA' and slot == 0xFFFF and size > max(200, len(label.get(owner, b''))):label[owner] = p
        if d[at:at + 4] == b'UCuA' and p[120:128] == b'Sampler\0':
            end = p.find(b'.exs\0'); start = p.rfind(b'\0', 0, max(0, end)) + 1
            if 0 < end < 120:out[owner] = p[start:end].decode('utf-8', 'replace')
        at += 36 + size
    return {label[o][60:92].split(b'\0')[0].decode('latin1').strip(): name for o, name in out.items() if o in label}


def place(signatures, bar, beat):
    """Tick of a bar and beat; signatures are the project's, the one in force at bar 1 may lie before it."""
    require(type(bar) is int and bar >= 1 and type(beat) in (int, float) and beat >= 1, 'no_such_bar')
    width = lambda s:s['numerator'] * 4 * PPQ // s['denominator']; spans = [(1, FIRST, width([s for s in signatures if s['tick'] <= FIRST][-1]))]
    for s in signatures:
        if s['tick'] > FIRST:b, t, w = spans[-1]; spans.append((b + (s['tick'] - t) // w, s['tick'], width(s)))
    b, t, w = [s for s in spans if s[0] <= bar][-1]; at = t + (bar - b) * w + round((beat - 1) * PPQ / 2) * 2; require(at < t + (bar - b + 1) * w, 'no_such_beat'); return at


def notes(state, region):
    """{(tick, key, channel): [length, velocity]} of the one region of this name."""
    found = [r for r in state['regions'] if r['kind'] == 'midi' and r['name'] == region]; require(found, 'unknown_region'); require(len(found) == 1, 'ambiguous_region')
    r = found[0]; require(r['editable'], 'region_not_editable'); rows, = [m['notes'] for m in state['midi_regions'] if m['slot'] == r['slot']]
    return [(n['tick'] - FIRST + r['start_tick'], n['length'], n['pitch'], n['velocity'], n['channel']) for n in rows], r['index']


def clashes(rows):
    """Neighbours of one key and channel of which the first still sounds when the second starts."""
    rows = sorted(rows, key=lambda n:(n[2], n[4], n)); return {(a, b) for a, b in zip(rows, rows[1:]) if a[2] == b[2] and a[4] == b[4] and b[0] < a[0] + a[1]}


def plan(state, edits):
    """(edits for offline_edit in an order in which each finds its own note only, {region: its notes afterwards}, changes). A request that is already
    fulfilled gives no edits: every wanted note is there and no note is left under its old name."""
    require(type(edits) is list and edits, 'no_edits'); regions, asked = {}, []
    for e in edits:
        require(type(e) is dict and type(e.get('set')) is dict and e['set'], 'unknown_field'); new = e['set']
        require(set(e) == {'region', 'bar', 'beat', 'pitch', 'set'} and set(new) <= FIELDS, 'unknown_field')
        if e['region'] not in regions:regions[e['region']] = notes(state, e['region'])
        at = place(state['time_signatures'], e['bar'], e['beat']); rows = regions[e['region']][0]; named = [n for n in rows if n[2] == e['pitch'] and abs(n[0] - at) <= NEAR]
        to = place(state['time_signatures'], new.get('bar', e['bar']), new.get('beat', e['beat'])) if {'bar', 'beat'} & set(new) else None; key = new.get('pitch', e['pitch'])
        require(type(key) is int and 0 <= key <= 127, 'pitch_out_of_range'); require('velocity' not in new or type(new['velocity']) is int and 1 <= new['velocity'] <= 127, 'invalid_velocity')
        require('length' not in new or type(new['length']) in (int, float) and new['length'] > 0, 'invalid_length'); long = max(2, round(new['length'] * PPQ / 2) * 2) if 'length' in new else None
        there = [n for n in rows if n[2] == key and (n[0] == to if to is not None else abs(n[0] - at) <= NEAR) and long in (None, n[1]) and new.get('velocity', n[3]) == n[3]]
        asked.append(dict(region=e['region'], named=named, there=there, to=to, key=key, long=long, velocity=new.get('velocity')))
    wanted = [(a['region'], n) for a in asked for n in a['there']]
    if all(len(a['there']) == 1 and all((a['region'], n) in wanted for n in a['named']) for a in asked):return [], {}, []
    pending, after = [], {r: list(rows) for r, (rows, _) in regions.items()}
    for a in asked:
        require(a['named'], 'note_not_found'); require(len(a['named']) == 1, 'ambiguous_note'); old, = a['named']; require(old in after[a['region']], 'conflicting_edit')
        new = (old[0] if a['to'] is None else a['to'], a['long'] or old[1], a['key'], a['velocity'] or old[3], old[4]); after[a['region']].remove(old); after[a['region']].append(new)
        if new != old:pending.append((a['region'], old, new))
    for r, rows in after.items():
        require(clashes(rows) <= clashes(regions[r][0]), 'overlaps_same_key')
    changes = [dict(region=r, before=list(o), after=list(n)) for r, o, n in pending]; out = []; name = lambda n:(n[0], *n[2:])
    while pending:      # a note is found by tick, key, velocity and channel: none may take the name of one that is still to be changed
        free = [p for p in pending if not any(q is not p and q[0] == p[0] and name(q[1]) == name(p[2]) for q in pending)]; require(free, 'notes_change_places')
        r, old, new = free[0]; pending.remove(free[0])
        change = {k: v for k, v, was in (('pitch', new[2], old[2]), ('velocity', new[3], old[3]), ('length_ticks', new[1], old[1])) if v != was} | ({'move_ticks': new[0] - old[0]} if new[0] != old[0] else {})
        out.append(dict(field='notes', region='#%d' % regions[r][1], from_tick=old[0], to_tick=old[0] + 1, pitch_from=old[2], pitch_to=old[2], velocity_from=old[3], velocity_to=old[3], midi_channel=old[4], change=change))
    return out, {r: sorted(rows) for r, rows in after.items()}, changes


def others(state, regions):
    """Everything offline_read shows except the notes of these regions. A region's number may change with a save, its place, name and events may not."""
    slot = {r['slot']: r['name'] for r in state['regions'] if r['kind'] == 'midi'}
    return dict({k: state.get(k) for k in SAME}, regions=sorted(json.dumps({k: v for k, v in r.items() if k not in ('index', 'events', 'track_object')}, sort_keys=True) for r in state['regions']),
                controls={r['name']: sorted(json.dumps(e, sort_keys=True) for e in r.get('events') or [] if e['kind'] != 'note') for r in state['regions'] if r['kind'] == 'midi'},
                notes={slot.get(m['slot'], m['slot']): sorted(json.dumps(n, sort_keys=True) for n in m['notes']) for m in state['midi_regions'] if slot.get(m['slot']) not in regions})


def make(server, project, request, new):
    """The answer of one request: written False when the project already holds it, else the changes in the new project."""
    project, new = Path(project).resolve(), Path(new).resolve(); before = sha(project); require(request.get('base', before) == before, 'project_changed')
    r = server('offline_read', path=str(project)); require(r.get('success'), 'project_not_readable'); state = r['project']; edits = request['edits']; require(type(edits) is list and edits, 'no_edits')
    require(sha(project) == before, 'project_changed'); swaps = [e for e in edits if type(e) is dict and 'track' in e]; own = [e for e in edits if e not in swaps]
    out, after, changes = plan(state, own) if own else ([], {}, []); have = samplers(project) if swaps else {}; want = dict(have)
    if swaps:
        tracks = server('organize_plan', path=str(project), steps=['name'])['tracks']
        def channel(name):
            hit = [t['channel'] for t in tracks if t['name'] == name and t['channel']]; require(len(hit) == 1, 'unknown_track' if not hit else 'ambiguous_track'); require(hit[0] in have, 'no_sampler_on_track'); return hit[0]
        for e in swaps:
            require(set(e) == {'track', 'set'} and set(e['set']) == {'instrument'}, 'unknown_field'); a, b = channel(e['track']), channel(e['set']['instrument']); require(want[a] == have[a], 'conflicting_edit')
            if have[a] == have[b]:continue
            want[a] = have[b]; changes.append(dict(track=e['track'], channel=a, before=have[a], after=have[b]))
            out.append(dict(field='instrument', channel=a, value='Sampler', donor_project=str(project), donor_channel=b, donor_slot=1))
    if not out:return dict(written=False, project=str(project), changes=[])
    require(not new.exists(), 'new_project_exists'); r = server('offline_edit', source=str(project), destination=str(new), edits=out, confirmed=True)
    if not r.get('success'):raise RuntimeError('offline_edit: %s: %s' % (r.get('error'), r.get('hint')))
    now = server('offline_read', path=str(new))['project']; require(sha(project) == before, 'project_changed')
    for name, rows in after.items():require(sorted(notes(now, name)[0]) == rows, 'edit_not_in_the_project')
    x, y = others(state, after), others(now, after); differs = [k for k in x if x[k] != y[k]]; require(not differs, 'changed_outside_the_edit:' + ','.join(differs))
    if swaps:require(samplers(new) == want, 'edit_not_in_the_project')
    return dict(written=True, project=str(new), sha256=sha(new), changes=changes, unchanged=dict(regions=len(now['regions']) - len(after), notes=sum(map(len, y['notes'].values()))))


if __name__ == '__main__':
    server = Server(os.environ['LPM_SERVER'])
    try:print(json.dumps(make(server, sys.argv[1], json.loads(Path(sys.argv[2]).read_text()), sys.argv[3])))
    finally:server.close()
