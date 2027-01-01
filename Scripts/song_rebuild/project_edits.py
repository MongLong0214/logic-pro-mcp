"""Change named notes, or a track's Sampler instrument, in an existing Logic project. The project stays as it is: the server's offline_edit writes a copy,
which Logic opens, saves and closes twice; then everything the request does not name is compared.
argv: project.logicx request.json new.logicx   (LPM_SERVER: the LogicProMCP program; Logic holds no open document)
request: {"base": sha256 of the ProjectData the caller looked at (optional),
          "edits": [{"region": "Bass Line", "bar": 17, "beat": 4, "pitch": 43, "set": {"pitch": 45, "length": 1.5}},
                    {"track": "Keys 2", "set": {"instrument": "Keys"}}]}
Bars, beats and set are those of edits.py: wanted values, nothing relative. A request the project already holds writes nothing and says so."""
import shutil, tempfile, hashlib, json, os, plistlib, queue, re, struct, subprocess, sys, threading, time
from pathlib import Path
from urllib.parse import unquote
from Scripts.score_rebuild.beat import PPQ
from Scripts.score_rebuild.storage import require, digest, read_json, put_json
import edits as revision
from edits import FIELDS, NEAR, check_marker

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
        marker = e.get('marker')
        if 'marker' in e:
            check_marker([(m['tick'],m['name']) for m in state['markers']],e['marker'],place(state['time_signatures'],e['bar'],e['beat']))
            e = {k:v for k,v in e.items() if k!='marker'}
        require(set(e) == {'region', 'bar', 'beat', 'pitch', 'set'} and set(new) <= FIELDS, 'unknown_field')
        if e['region'] not in regions:regions[e['region']] = notes(state, e['region'])
        at = place(state['time_signatures'], e['bar'], e['beat']); rows = regions[e['region']][0]; named = [n for n in rows if n[2] == e['pitch'] and abs(n[0] - at) <= NEAR]
        to = place(state['time_signatures'], new.get('bar', e['bar']), new.get('beat', e['beat'])) if {'bar', 'beat'} & set(new) else None; key = new.get('pitch', e['pitch'])
        require(type(key) is int and 0 <= key <= 127, 'pitch_out_of_range'); require('velocity' not in new or type(new['velocity']) is int and 1 <= new['velocity'] <= 127, 'invalid_velocity')
        require('length' not in new or type(new['length']) in (int, float) and new['length'] > 0, 'invalid_length'); long = max(2, round(new['length'] * PPQ / 2) * 2) if 'length' in new else None
        there = [n for n in rows if n[2] == key and (n[0] == to if to is not None else abs(n[0] - at) <= NEAR) and long in (None, n[1]) and new.get('velocity', n[3]) == n[3]]
        if marker is not None:
            for n in named or there:check_marker([(m['tick'],m['name']) for m in state['markers']],marker,n[0])
        asked.append(dict(region=e['region'], named=named, there=there, to=to, key=key, long=long, velocity=new.get('velocity')))
    require(all(len(a['named'])<=1 for a in asked), 'ambiguous_note')
    targets = [(a['region'],a['named'][0]) for a in asked if a['named']]
    require(len(targets)==len(set(targets)), 'conflicting_edit')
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


def saved_mix(server, project):
    """An offline note deletion has no reason to rewrite even one saved strip."""
    result = server('offline_read', path=str(project))
    require(result.get('success') is True and result.get('path') == str(project), 'project_not_readable')
    state = result['project']
    require(all(isinstance(state.get(k), list) for k in SAME) and state['channels'], 'incomplete_score')
    strips = []
    payloads = effects(project, by_owner=True, strips=strips)
    require(strips, "incomplete_project")
    return dict({k: state[k] for k in SAME}, effects=payloads, routing=sorted(strips))


def smart_controls(payload):
    """The table that binds a channel's Smart Controls to its parameters. It holds no sound, and Logic 13.0.1 adds entries
    of its own when it opens a project. Its slot number can also be the number of an insert, so its content decides."""
    return b'NSKeyedArchiver' in payload and (b'kSavedValueFloatKey' in payload or b'IdentityIndexLookup' in payload)


def archives(payload):
    """(start, end, content) of every property list inside a unit."""
    found, at = [], payload.find(b'bplist00')
    while at >= 0:
        for end in range(at + 40, len(payload) + 1):
            tail = payload[end-32:end]
            count, top, table = struct.unpack('>QQQ', tail[8:])
            if (tail[:5] == bytes(5) and tail[6] in (1,2,3,4) and tail[7] in (1,2,4) and 0 <= top < count
                    and table + count * tail[6] == end - 32 - at):
                break
        else:require(False, 'incomplete_sampler')
        found.append((at, end, plistlib.loads(payload[at:end], fmt=plistlib.FMT_BINARY)))
        at = payload.find(b'bplist00', end)
    return found


def archived(content):
    """What a keyed archive says, whichever way its objects are shared and numbered."""
    if '$objects' not in content:return content
    objects = content['$objects']

    def read(value, depth=0):
        require(depth < 60, 'incomplete_sampler')
        if isinstance(value, plistlib.UID):return read(objects[value.data], depth + 1)
        if isinstance(value, dict):return {k: read(v, depth + 1) for k, v in value.items()}
        if isinstance(value, list):return [read(v, depth + 1) for v in value]
        return value
    return read(content['$top'])


RELISTED = {336, 342, 349, 498}         # parameter numbers 13.0.1 adds to a Sampler's list when it saves it again


def sampler_state(payload, package):
    """A Sampler unit without what Logic 13.0.1 writes anew when it saves an unchanged copy (LB-234): where the samples of
    the own package stand (path, URL, bookmark), lengths, marks of the running instrument, its identity and four listed numbers."""
    require(payload[120:128] == b'Sampler\0', 'unknown_sampler')

    def own(text, slash=b'/'):
        head, mark, rest = text.partition(slash + package.encode() + slash)
        return b'package:/' + rest if mark else text

    def relisted(raw):
        """The list of numbers stands behind the last sample's record, in whole words, and zeros fill its place."""
        start = max(m.end() for m in re.finditer(rb'TBOS(?=[^\0])', raw)); start += -start % 4
        words = [raw[k:k+4] for k in range(start, len(raw), 4)]
        listed = [k for k, w in enumerate(words) if len(w) == 4 and struct.unpack('<I', w)[0] in RELISTED]
        kept = [w for k, w in enumerate(words) if k not in listed]
        if listed:
            free = next(k for k in range(listed[-1] - len(listed) + 1, len(kept)) if kept[k:k+8] == [bytes(4)] * 8)
            kept[free:free] = [bytes(4)] * len(listed)
        return raw[:start] + b''.join(kept)

    lists, parts, at = archives(payload), [], 0
    if not lists:return payload          # no instrument is loaded: there is no sample to stand anywhere
    for start, end, content in lists:
        raw = bytearray(payload[at:start])
        require(len(raw) >= 80 and struct.unpack_from('<I', raw, len(raw)-80)[0] == end - start, 'incomplete_sampler')
        raw[-80:-76] = bytes(4)
        if not at:raw[76:80] = bytes(4)
        # A Sampler that is loaded into another track gets an identity of its own: a time-based UUID 32 bytes before the instrument's record.
        k = raw.find(b'MELC') - 32 if at else -1
        if k >= 0 and raw[k+6] >> 4 == 1 and raw[k+8] >> 6 == 2:raw[k:k+16] = bytes(16)
        for m in re.finditer(b'MELC', bytes(raw)):
            raw[m.start()+16:m.start()+24], raw[m.start()+40:m.start()+44] = bytes(8), bytes(4)
        for m in re.finditer(rb'TBOS(?=[^\0])', bytes(raw)):raw[m.start()-4] &= ~0x24
        raw = relisted(bytes(raw)) if not at else bytes(raw).lstrip(b'\0')
        parts.append(re.sub(rb'/[^\0]*\0+', lambda m: own(m[0].rstrip(b'\0')) + b'\0', raw))
        content = archived(content)
        if 'CFileRef_URL' in content:
            content = dict(content, CFileRef_URL=own(unquote(content['CFileRef_URL']).encode()), CFileRef_Bookmark=None)
        parts.append(repr(content).encode())
        at = end
    require(at == len(payload), 'incomplete_sampler')
    return b'\n'.join(parts)


def effects(project, donors=None, *, by_owner=False, strips=None):
    """Expected AU payload at each owner and slot, substituting only explicit donors."""
    d = data(project).read_bytes()
    at, result, labels, patches = 24, [], {}, {}
    while at + 36 <= len(d):
        size = struct.unpack_from('<I',d,at+28)[0]
        end = at + 36 + size
        require(end <= len(d), 'incomplete_project')
        owner = struct.unpack_from('<H',d,at+14)[0]
        p = d[at+36:end]
        if strips is not None and d[at:at+4] == b'OCuA':
            strips.append((d[at+14:at+20], hashlib.sha256(p).digest()))
        if d[at:at+4]==b'OCuA' and d[at+18:at+20]==b'\xff\xff' and size>max(200,len(labels.get(owner,b''))):
            labels[owner]=p
        if d[at:at+4]==b'UCuA' and not smart_controls(p):
            slot = d[at+14:at+20]
            sampler = p[120:128] == b'Sampler\0'
            payload = hashlib.sha256(sampler_state(p, Path(project).name) if sampler else p).digest()
            if by_owner:
                result.append((slot,payload))
            elif sampler:
                require(owner not in patches,'ambiguous_sampler')
                patches[owner]=(slot,payload)
            else:result.append((slot,payload))
        at = end
    if by_owner:
        require(at == len(d) and not donors, 'incomplete_project')
        return sorted(result)
    by = {labels[o][60:92].split(b'\0')[0].decode('latin1').strip():v for o,v in patches.items() if o in labels}
    require(len(by)==len(patches) and set(donors or {})<=set(by),'unknown_sampler')
    for channel,(slot,payload) in by.items():
        result.append((slot,by[(donors or {}).get(channel,channel)][1]))
    return sorted(result)


def complete(state):
    require(all(isinstance(state.get(k),list) for k in (*SAME,'regions','midi_regions')), 'incomplete_score')
    require(not state['automation'], 'unknown_automation')
    require(not state.get('effects'), 'unknown_effect')
    regions = [r for r in state['regions'] if r['kind']=='midi']
    slots = {r['slot'] for r in regions}
    require(len(slots)==len(regions)==len({r['name'] for r in regions})
            and all(isinstance(r.get('events'),list) and not r['looped'] and r['aliases']==1 for r in regions)
            and len(state['midi_regions'])==len(slots)
            and slots=={m['slot'] for m in state['midi_regions']}
            and all(m.get('note_count')==len(m['notes']) for m in state['midi_regions']), 'incomplete_score')


def sync(project,export=None):
    """Resolve a closed direct edit to its owned MIDI revision, including deferred CC11."""
    project = Path(project).resolve()
    record = read_json(project.with_suffix('.edits.json'))
    require(record['project']==str(project) and record['sha256']==sha(project),'project_changed')
    require(record['revision'],'needs_score_rebuild')
    folder = Path(record['revision'])
    score = revision.unattended.read_score(folder)
    require(record['ledger']==read_json(folder/'edits.json') and record['midi']==digest(folder/'Arrangement.mid')
            and (folder/'Arrangement.mid').read_bytes()==revision.midi.smf(score),'score_changed')
    revision.verify_constraints(folder,score)
    if export is not None:
        from dataclasses import replace
        pending = {d['target']:tuple(map(tuple,d['base'])) for d in record['ledger']['ducking']}
        actual = replace(score,lines=tuple(replace(l,cc=pending.get(l.region,l.cc)) for l in score.lines))
        revision.midi.verify(actual,Path(export).read_bytes(),markers_required=True)
        require(record['sha256']==sha(project),'project_changed')
    return folder


def bind(project,state,request,new):
    sidecar = project.with_suffix('.edits.json')
    build = request.get('build')
    if sidecar.exists():
        previous = read_json(sidecar)
        require(previous['project']==str(project) and previous['sha256']==sha(project),'project_changed')
    if sidecar.exists() and previous['revision']:
        prior = sync(project)
        require(not build or Path(build).resolve()==prior,'stale_target')
        build = prior
    if not build:
        build = next((p for p in project.parents if (p/'Score/performance.json').is_file()),None)
    if not build:
        require(not {'links','ducking'} & request.keys(),'needs_score_rebuild')
        return None,request['edits']
    build = Path(build).resolve()
    score = revision.unattended.read_score(build)
    by_name = {l.name:l for l in score.lines}
    require(len(by_name)==len(score.lines)==len(state['midi_regions']),'incomplete_score')
    for line in score.lines:
        rows,_ = notes(state,line.region)
        require(sorted(n[:4] for n in rows)==sorted((FIRST+a,b-a,k,v) for a,b,k,v in line.rows),'stale_target')
    targets = []
    for edit in request['edits']:
        if 'track' in edit:
            require(edit['track'] in by_name and set(edit)=={'track','set'},'unknown_track')
            edit = dict(region=by_name[edit['track']].region,set=edit['set'])
        targets.append(edit)
    spec = {k:request[k] for k in ('links','ducking') if k in request}
    folder,changes = revision.make(build,dict(spec,edits=targets),new.parent/'Revisions')
    expanded = [e for e in request['edits'] if 'track' in e]
    def at(t):
        i = score.clock.bar_at(t)
        return dict(bar=i+1,beat=1+(t-score.clock.bars[i])/PPQ)
    for c in changes:
        if 'before' not in c:continue
        a,_,k,_ = c['before']
        x,y,q,w = c['after']
        expanded.append(dict(at(a),region=c['region'],pitch=k,set=dict(at(x),pitch=q,length=(y-x)/PPQ,velocity=w)))
    return folder,expanded


def make(server, project, request, new):
    """The answer of one request: written False when the project already holds it, else the changes in the new project."""
    require(not Path(new).is_symlink(),'new_project_exists')
    project, new = Path(project).resolve(), Path(new).resolve(); before = sha(project); require(request.get('base', before) == before, 'project_changed')
    r = server('offline_read', path=str(project)); require(r.get('success'), 'project_not_readable'); state = r['project']; edits = request['edits']; require(type(edits) is list and edits, 'no_edits')
    complete(state)
    require(set(request) <= {'base','edits','links','ducking','build'}, 'needs_score_rebuild')
    require(not os.path.lexists(new.with_suffix('.edits.json')),'new_project_exists')
    marked = [e for e in edits if type(e) is dict and 'marker' in e]
    if marked:plan(state,marked)
    folder,edits = bind(project,state,request,new)
    require(sha(project) == before, 'project_changed'); swaps = [e for e in edits if type(e) is dict and 'track' in e]; own = [e for e in edits if e not in swaps]
    out, after, changes = plan(state, own) if own else ([], {}, []); have = samplers(project) if swaps else {}; want = dict(have)
    donors = {}
    if swaps:
        tracks = server('organize_plan', path=str(project), steps=['name'])['tracks']
        def channel(name):
            hit = [t['channel'] for t in tracks if t['name'] == name and t['channel']]; require(len(hit) == 1, 'unknown_track' if not hit else 'ambiguous_track'); require(hit[0] in have, 'no_sampler_on_track'); return hit[0]
        for e in swaps:
            require(set(e) == {'track', 'set'} and set(e['set']) == {'instrument'}, 'unknown_field'); a, b = channel(e['track']), channel(e['set']['instrument']); require(want[a] == have[a], 'conflicting_edit')
            if have[a] == have[b]:continue
            donors[a] = b
            want[a] = have[b]; changes.append(dict(track=e['track'], channel=a, before=have[a], after=have[b]))
            out.append(dict(field='instrument', channel=a, value='Sampler', donor_project=str(project), donor_channel=b, donor_slot=1))
    if not out:return dict(written=False, project=str(project), changes=[])
    require(not new.exists() and project not in new.parents, 'new_project_exists')
    plugins = effects(project,donors)
    instruments = samplers(project)
    baseline = Path(tempfile.mkdtemp(dir=new.parent))/project.name
    require(sha(project)==before, 'project_changed')
    saved = server('offline_edit', source=str(project), destination=str(baseline), mode='save_as', confirmed=True)
    require(saved.get('success'), 'cannot_reconstruct')
    copy = server('offline_read',path=str(baseline))
    require(copy.get('success'), 'cannot_reconstruct')
    complete(copy['project'])
    require(others(state,{})==others(copy['project'],{}) and effects(baseline)==effects(project)
            and samplers(baseline)==instruments, 'reconstruction_changed')
    shutil.rmtree(baseline.parent)
    require(sha(project)==before, 'project_changed')
    destination = new
    work = Path(tempfile.mkdtemp(dir=new.parent))
    new = work/destination.name
    # An uncertain server exit may leave the document open. Never remove that package.
    r = server('offline_edit', source=str(project), destination=str(new), edits=out, confirmed=True)
    if not r.get('success'):raise RuntimeError('offline_edit: %s: %s' % (r.get('error'), r.get('hint')))
    try:
        read = server('offline_read', path=str(new))
        require(read.get('success'), 'project_not_readable')
        now = read['project']
        complete(now)
        require(effects(new)==plugins, 'changed_effect')
        require(sha(project) == before, 'project_changed')
        for name, rows in after.items():require(sorted(notes(now, name)[0]) == rows, 'edit_not_in_the_project')
        x, y = others(state, after), others(now, after); differs = [k for k in x if x[k] != y[k]]; require(not differs, 'changed_outside_the_edit:' + ','.join(differs))
        require(samplers(new) == (want if swaps else instruments), 'edit_not_in_the_project')
        require(not os.path.lexists(destination), 'new_project_exists')
        final = server('offline_edit',source=str(new),destination=str(destination),mode='save_as',confirmed=True)
        require(final.get('success'),'publication_uncertain')
        reread = server('offline_read',path=str(destination))
        require(reread.get('success'),'publication_uncertain')
        complete(reread['project'])
        require(others(now,{})==others(reread['project'],{}) and effects(destination)==plugins
                and samplers(destination)==samplers(new) and sha(project)==before,'publication_changed')
        new = destination
    finally:
        shutil.rmtree(work)
    record = dict(project=str(new),sha256=sha(new),parent=before,changes=changes,revision=None)
    if folder:
        record.update(revision=str(folder),ledger=read_json(folder/'edits.json'),midi=digest(folder/'Arrangement.mid'))
    put_json(new.with_suffix('.edits.json'),record)
    return dict(written=True, revision=record['revision'],project=str(new), sha256=sha(new), changes=changes, unchanged=dict(regions=len(now['regions']) - len(after), notes=sum(map(len, y['notes'].values()))))


if __name__ == '__main__':
    server = Server(os.environ['LPM_SERVER'])
    try:print(json.dumps(make(server, sys.argv[1], json.loads(Path(sys.argv[2]).read_text()), sys.argv[3])))
    finally:server.close()
