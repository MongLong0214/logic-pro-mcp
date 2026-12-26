"""Renders of one revision and note edits on it, on a generated band with a pickup, a tempo change and 6/8."""
import json, sys, tempfile, unittest
from dataclasses import asdict, replace
from pathlib import Path
import numpy as np, soundfile as sf

PIPE = Path(__file__).resolve().parent / 'song_rebuild'
sys.path[:0] = [p for p in (str(PIPE), str(PIPE.parent), str(PIPE.parents[1])) if p not in sys.path]
import edits, live_project_edits as L_, project_edits, renders
from Scripts import score_rebuild_metre_song as song
from Scripts.score_rebuild import arrange, dynamics, instruments, midi, notes, runner
from Scripts.score_rebuild.storage import Refuse, key, private_dir, publish, put_json, read_json

BARS = song.BARS[:3] + song.BARS[9:11] + song.BARS[17:19] + song.BARS[25:27]      # pickup, 2 verse, 2 chorus, 2 of 6/8, 2 chorus


def build(root, bars=BARS):
    clock, parts = song.clock(bars), {}
    for role, tick, length, k, v in song.score(bars):
        a = clock.seconds(tick); parts.setdefault(role, []).append(notes.Note(a, clock.seconds(min(clock.end, tick + length)), k, v))
    order = ('bass', 'drums', 'keyboard')
    score = arrange.make(clock, [(i, r, r, '', sorted(parts[r])) for i, r in enumerate(order)], ((0, 'Opening'),))
    private_dir(root)
    for line in score.lines:
        instruments.save(line.name, dynamics.editing_bank(line), *runner.program_files(root, line))
    put_json(root / 'Score/performance.json', dict(score=asdict(score), measurements=dict(performance=key(asdict(score)))))
    publish(root / 'Arrangement.mid', midi.smf(score)); put_json(root / 'request.json', dict(project='Mix - Instrumental Rebuild v01'))
    return score


class Case(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(); cls.root = Path(cls.tmp.name).resolve(); cls.build = cls.root / 'build'; cls.score = build(cls.build)
        cls.lines = {l.role: l for l in cls.score.lines}

    @classmethod
    def tearDownClass(cls):cls.tmp.cleanup()


class Renders(Case):
    def test_a_set_is_complete_and_the_same_every_time(self):
        a = renders.make(self.build, self.root / 'a'); b = renders.make(self.build, self.root / 'b'); r = read_json(a / 'record.json')
        self.assertEqual(sorted(r['files']), sorted(['Mix', 'Silence', 'No Notes'] + [p + l.name for l in self.score.lines for p in ('', 'Without ')]))
        self.assertEqual(renders.same(a, b, r), {}); self.assertEqual(renders.make(self.build, self.root / 'a'), a)
        self.assertEqual((r['bars'][0], len(r['bars'])), (0, len(BARS) + 1))
        for n, t in enumerate(self.score.clock.starts):self.assertAlmostEqual(r['bars'][n] / 44100, t, delta=.0005)
        self.assertTrue(all((f['rate'], f['channels'], f['encoding'], f['frames']) == (44100, 2, 'PCM_24', r['bars'][-1]) for f in r['files'].values()))
        self.assertEqual((r['files']['Silence']['peak'], r['files']['No Notes']['peak']), (0, 0))

    def test_faults_are_named(self):
        import shutil
        good = renders.make(self.build, self.root / 'f'); r = read_json(good / 'record.json'); bass = self.lines['bass'].name
        def fault(name, change):
            bad = self.root / 'bad'; shutil.rmtree(bad, ignore_errors=True); shutil.copytree(good, bad); x, _ = sf.read(str(bad / (name + '.wav')), always_2d=True)
            change(bad / (name + '.wav'), x); return renders.judge(bad, r)
        put = lambda f: lambda p, x: sf.write(str(p), f(x), 44100, subtype='PCM_24')
        self.assertEqual(renders.judge(good, r), [])
        self.assertEqual(fault('Mix', put(lambda x: x[:-441])), ['truncated:Mix'])
        self.assertEqual(fault('Mix', put(lambda x: np.vstack([x, x[:99]]))), ['extra_tail:Mix'])
        self.assertIn('clipped:Mix', fault('Mix', put(lambda x: x * 50)))
        self.assertEqual(fault('Silence', put(lambda x: x + 1e-4)), ['not_silent:Silence'])
        self.assertIn('mix_is_not_the_sum', fault('Mix', put(lambda x: x + 1e-5)))                      # something hidden sounds in the mix
        self.assertEqual(fault('Without ' + bass, put(lambda x: x * .99)), ['removal:' + bass])
        self.assertIn('inaudible:' + bass, fault(bass, put(lambda x: x * 0)))
        self.assertEqual(fault(bass, lambda p, x: p.rename(p.with_name('Renamed.wav'))), ['missing:' + bass])
        self.assertEqual(fault(bass, lambda p, x: sf.write(str(p), x, 48000, subtype='PCM_24')), ['format:' + bass])


class Edits(Case):
    def edit(self, *edits, on=None, **more):return edits_make(on or self.build, dict(edits=list(edits), **more), self.root / 'revisions')

    def last_bass(self):
        """The last bass note of the second chorus (bar 9 as Logic counts)."""
        a, b, k, v = self.lines['bass'].rows[-1]; return dict(region=self.lines['bass'].region, bar=9, beat=(a - self.score.clock.bars[8]) / 960 + 1, pitch=k), (a, b, k, v)

    def test_one_note_moves_two_semitones_and_nothing_else_sounds_different(self):
        who, (a, b, k, v) = self.last_bass(); request = dict(who, set=dict(pitch=k + 2)); folder, changes = self.edit(request)
        self.assertEqual(changes, [dict(region=who['region'], before=[a, b, k, v], after=[a, b, k + 2, v])])
        for line in edits.unattended.read_score(folder).lines:
            old = next(l for l in self.score.lines if l.region == line.region)
            self.assertEqual(sorted(set(line.rows) ^ set(old.rows)), [(a, b, k, v), (a, b, k + 2, v)] if line.role == 'bass' else [])
        r = edits.compare(self.build, folder, changes, self.root / 'sets'); self.assertEqual(r['failures'], [])
        self.assertEqual({n: p['changedSamples'] > 0 for n, p in r['parts'].items()}, {l.name: l.role == 'bass' for l in self.score.lines})
        self.assertGreaterEqual(r['parts'][self.lines['bass'].name]['first'], int(self.score.clock.seconds(a) * 44100) - 1)
        # the same request again: the same revision, and on the revision itself nothing at all
        self.assertEqual(self.edit(request), (folder, changes)); self.assertEqual(self.edit(request, on=folder), (folder, []))
        self.assertEqual(midi.smf(edits.unattended.read_score(folder)), (folder / 'Arrangement.mid').read_bytes())

    def test_the_same_edit_for_the_project_file_names_one_note(self):
        self.assertEqual(edits.for_project([dict(region='Bass Line', before=[960, 1440, 40, 90], after=[1200, 1680, 42, 90]), dict(region='Keys', before=[0, 960, 60, 80], after=[0, 1920, 60, 70])]), [
            dict(field='notes', region='Bass Line', from_tick=39360, to_tick=39361, pitch_from=40, pitch_to=40, velocity_from=90, velocity_to=90, change=dict(pitch=42, move_ticks=240)),
            dict(field='notes', region='Keys', from_tick=38400, to_tick=38401, pitch_from=60, pitch_to=60, velocity_from=80, velocity_to=80, change=dict(velocity=70, length_ticks=1920))])

    def test_a_later_edit_keeps_the_earlier_ones(self):
        keys, drums = self.lines['keyboard'], self.lines['drums']; first = self.score.clock.bars[1]
        k = next(r for r in keys.rows if r[0] == first); d = next(r for r in drums.rows if r[0] == first and r[2] == 36)
        one, _ = self.edit(dict(region=keys.region, bar=2, beat=1, pitch=k[2], set=dict(velocity=40)))
        two, _ = self.edit(dict(region=drums.region, bar=2, beat=1, pitch=36, set=dict(beat=1.25)), on=one)
        three, changes = self.edit(dict(region=keys.region, bar=6, beat=1, pitch=62, set=dict(length=1.45)), on=two)
        now = {l.role: l for l in edits.unattended.read_score(three).lines}
        self.assertIn((k[0], k[1], k[2], 40), now['keyboard'].rows); self.assertIn((d[0] + 240, d[1] + 240, 36, d[3]), now['drums'].rows)
        a, b, *_ = changes[0]['after']; self.assertEqual((a, b - a), (self.score.clock.bars[5], 1392))
        self.assertEqual(len(read_json(three / 'edits.json')['requests']), 3)
        self.assertTrue(read_json(three / 'Score/performance.json')['measurements']['edited'])

    def test_velocity_and_instrument_are_heard_in_their_part_only(self):
        who, (_, _, _, v) = self.last_bass(); keys = self.lines['keyboard']
        folder, changes = self.edit(dict(who, set=dict(velocity=v - 40)), dict(region=keys.region, set=dict(instrument=self.lines['bass'].name)))
        r = edits.compare(self.build, folder, changes, self.root / 'sets'); self.assertEqual(r['failures'], [])
        self.assertEqual({n for n, p in r['parts'].items() if p['changedSamples']}, {keys.name, self.lines['bass'].name})
        self.assertNotEqual(renders.program(folder, keys), renders.program(self.build, keys))

    def test_what_does_not_name_one_free_note_is_refused(self):
        who, (a, b, k, v) = self.last_bass(); before = sorted(self.build.rglob('*')); region = who['region']
        twin = replace(self.score, lines=tuple(replace(l, rows=(*l.rows[:-1], (a - 48, a - 2, k, v), l.rows[-1])) if l.role == 'bass' else l for l in self.score.lines))
        with self.assertRaisesRegex(Refuse, 'ambiguous_note'):edits.apply(twin, [dict(who, set=dict(pitch=k + 2))])
        for reason, *request in (
                ('note_not_found', dict(who, pitch=k + 1, set=dict(velocity=9))), ('unknown_region', dict(who, region='Chorus', set=dict(velocity=9))),
                ('conflicting_edit', dict(who, set=dict(velocity=9)), dict(who, set=dict(velocity=10))), ('no_such_bar', dict(who, bar=12, set=dict(velocity=9))),
                ('no_such_beat', dict(region=region, bar=1, beat=2, pitch=k, set=dict(velocity=9))), ('pitch_out_of_range', dict(who, set=dict(pitch=120))),
                ('unknown_field', dict(who, set=dict(transpose=2))), ('outside_song', dict(who, set=dict(length=9))), ('invalid_velocity', dict(who, set=dict(velocity=0))),
                ('kit_and_melody_do_not_swap', dict(region=region, set=dict(instrument=self.lines['drums'].name)))):
            with self.subTest(reason), self.assertRaisesRegex(Refuse, reason):self.edit(*request)
        with self.assertRaisesRegex(Refuse, 'score_changed'):self.edit(dict(who, set=dict(velocity=9)), base='0' * 64)
        c = self.lines['drums']; t = self.score.clock.bars[1]
        with self.assertRaisesRegex(Refuse, 'overlaps_same_key'):self.edit(dict(region=c.region, bar=2, beat=1, pitch=42, set=dict(length=.6)))
        self.assertEqual(sorted(self.build.rglob('*')), before)


class LogicRun(Case):
    """live_revisions.py with Logic replaced by the Sampler that writes 24-bit files the way Logic does (cut, not rounded)."""

    def play(self, fault=None):
        import live_revisions as L
        from unittest import mock
        out = self.root / ('run-' + (fault or 'good')); out.mkdir(mode=0o700); bass = self.lines['bass']; a, b, k, v = bass.rows[-1]
        revision, _ = edits.make(self.build, dict(edits=[dict(region=bass.region, bar=9, beat=(a - self.score.clock.bars[8]) / 960 + 1, pitch=k, set=dict(pitch=k + 2))]), self.root / 'live'); count = []
        def session(folder, kind, attempt):
            root = Path(folder) / 'Host' / kind / attempt; score = edits.unattended.read_score(folder); count.append(root)
            sound = {l.name: renders.part(folder, score, l)[0] for l in score.lines}; mix = sum(sound.values())
            files = dict(sound, Mix=mix, Silence=mix * 0, **{'Without ' + n: mix - x for n, x in sound.items()})
            files['No Notes'] = mix if fault == 'audible' else mix * 0
            if fault == 'reopen' and len(count) == 2:files['Keys'] = files['Keys'] * .999
            if fault == 'spill' and len(count) == 3:files['Drums (Kit)'] = files['Drums (Kit)'] * .5
            for n in renders.every(renders.bounced(dict(names=renders.names(score)))['names']):sf.write(str(root / (n + '.wav')), (np.floor(files[n] * 2 ** 23) * 256).astype('int32'), 44100, subtype='PCM_24')
            if fault == 'missing':(root/'No Notes.wav').unlink(missing_ok=True)
        with mock.patch.object(L.u, 'one_session', session), mock.patch.object(L, 'restart'):
            runs = dict(build=L.session(self.build), again=L.session(self.build, L.again(None)), edited=L.session(revision))
        return L.judge(self.build, revision, out, runs)

    def test_a_good_run_passes_and_each_fault_is_found(self):
        good = self.play(); self.assertEqual(good['failures'], []); bass = self.lines['bass'].name
        self.assertEqual({n for n, (all_, _) in good['edit'].items() if all_}, {bass}); self.assertLess(good['build']['Mix'][0], -130)
        self.assertEqual(self.play('reopen')['failures'][-1:], ['reopened:Keys'])
        self.assertIn('changed_outside_the_edit:Drums (Kit)', self.play('spill')['failures'])

    def test_logic_requires_silent_deleted_score(self):
        self.assertIn('build:not_silent:No Notes', self.play('audible')['failures'])
        self.assertIn('build:missing:No Notes', self.play('missing')['failures'])

    def test_only_unit_tests_without_midi_ports_run_beside(self):
        import live_revisions as L
        from unittest import mock
        from Scripts.verify.live import exclusive
        test = 'swiftpm-testing-helper --test-bundle-path X'; quiet = test + ''.join(' --skip ' + t for t in L.PORTS); rows = [dict(args=a) for a in (quiet, test, 'LogicProMCP')]
        with mock.patch.object(exclusive, 'competing_now', lambda: dict(readable=True, value=list(rows))):
            L.unit_tests_may_run(); self.assertEqual(exclusive.competing_now()['value'], rows[1:])

    def test_a_build_asks_for_the_mix_without_each_part(self):
        root = self.root / 'asks/Host/arrangement/1'; root.mkdir(parents=True); u = edits.unattended; muted = replace(self.score, lines=(replace(self.score.lines[0], muted=True), *self.score.lines[1:]))
        self.assertEqual(u.minus_one(root, self.score), {}); (self.root / 'asks/render-set').touch(); a, b, c = muted.lines
        self.assertEqual(u.minus_one(root, muted), {'Without ' + b.name: {a.region, b.region}, 'Without ' + c.name: {a.region, c.region}})


class Server:
    """offline_read, organize_plan and offline_edit on a project whose ProjectData is JSON: edits one after the other, each on the notes it selects."""

    def __init__(self, score=None, signatures=None, fault=None):self.score, self.signatures, self.fault, self.edits = score, signatures, fault, []

    def project(self, root):
        regions, midi_ = [], []
        for i, l in enumerate(self.score.lines):
            regions.append(dict(index=i + 1, kind='midi', name=l.region, start_tick=38400, slot=40 + i, track_object=i, muted=False, looped=False, aliases=1, length=99999, editable=True, events=[dict(kind='controller', tick=0, data1=11, data2=100)]))
            midi_.append(dict(region=l.region, slot=40 + i, note_count=len(l.rows), notes=[dict(tick=38400 + a, length=b - a, pitch=k, velocity=v, channel=1) for a, b, k, v in l.rows]))
        state = dict(channels=[], tempo_map=[], markers=[], automation=[], time_signatures=self.signatures, regions=regions, midi_regions=midi_, samplers={'Inst %d' % (i + 1): l.name for i, l in enumerate(self.score.lines)})
        f = project_edits.data(root); f.parent.mkdir(parents=True); f.write_text(json.dumps(state)); return root

    def __call__(self, command, **p):
        read = lambda path:json.loads(project_edits.data(path).read_text())
        if command == 'offline_read':return dict(success=True, project=read(p['path']))
        if command == 'organize_plan':return dict(tracks=[dict(channel='Inst %d' % (i + 1), name=l.name) for i, l in enumerate(self.score.lines)])
        state = read(p['source']); self.edits = p['edits']
        for e in p['edits']:
            if e['field'] == 'instrument':state['samplers'][e['channel']] = state['samplers'][e['donor_channel']]; continue
            r = state['regions'][int(e['region'][1:]) - 1]; hit = [n for m in state['midi_regions'] if m['slot'] == r['slot'] for n in m['notes']
                if e['from_tick'] <= n['tick'] < e['to_tick'] and n['pitch'] == e['pitch_from'] == e['pitch_to'] and n['velocity'] == e['velocity_from'] == e['velocity_to'] and n['channel'] == e['midi_channel']]
            if not hit:return dict(success=False, error='invalid_params', hint='no note')
            for n in hit:c = e['change']; n.update(pitch=c.get('pitch', n['pitch']), velocity=c.get('velocity', n['velocity']), length=c.get('length_ticks', n['length']), tick=n['tick'] + c.get('move_ticks', 0))
        if self.fault == 'controller':state['regions'][1]['events'][0]['data2'] = 1
        if self.fault == 'note':state['midi_regions'][1]['notes'][0]['velocity'] = 1
        f = project_edits.data(p['destination']); f.parent.mkdir(parents=True); f.write_text(json.dumps(state)); return dict(success=True)


class ProjectEdits(Case):
    """project_edits.py on an existing project."""

    def setUp(self):
        from unittest import mock
        self.dir = Path(tempfile.mkdtemp(dir=self.root)); clock = self.score.clock; signatures, last = [dict(tick=0, numerator=4, denominator=4)], None
        for t, m in zip(clock.bars, clock.meters):
            if m != last:signatures.append(dict(tick=38400 + t, numerator=m[0], denominator=m[1])); last = m
        self.server = Server(self.score, signatures); self.project = self.server.project(self.dir / 'Song.logicx'); p = mock.patch.object(project_edits, 'samplers', lambda q:json.loads(project_edits.data(q).read_text())['samplers']); p.start(); self.addCleanup(p.stop)
        self.bass = self.lines['bass']; self.last = self.bass.rows[-1]; self.name = L_.where(self.score, self.bass, self.last)

    def make(self, *e, on=None, to='New.logicx', **more):return project_edits.make(self.server, on or self.project, dict(edits=list(e), **more), self.dir / to)

    def test_one_note_changes_once_and_nothing_else(self):
        a, b, k, v = self.last; ask = dict(self.name, set=dict(pitch=k + 2, length=.25)); was = project_edits.sha(self.project); r = self.make(ask); new = Path(r['project'])
        self.assertEqual(r['changes'], [dict(region=self.bass.region, before=[38400 + a, b - a, k, v, 1], after=[38400 + a, 240, k + 2, v, 1])]); self.assertEqual(project_edits.sha(self.project), was); now = project_edits.sha(new)
        self.assertEqual(self.make(ask, on=new, to='Twice.logicx'), dict(written=False, project=str(new), changes=[])); self.assertFalse((self.dir / 'Twice.logicx').exists()); self.assertEqual(project_edits.sha(new), now)
        drum = self.lines['drums']; hit = L_.where(self.score, drum, drum.rows[0]); two = self.make(dict(hit, set=dict(velocity=9)), on=new, to='Two.logicx')      # a later edit keeps the earlier one
        self.assertEqual(self.make(ask, on=two['project'], to='x.logicx')['written'], False)
        moved = self.make(dict(self.name, set=dict(bar=2, beat=1.75)), to='Moved.logicx')['changes'][0]['after']; self.assertEqual(moved[0], 38400 + self.score.clock.bars[1] + 720)

    def test_changes_that_touch_each_other_reach_their_own_notes(self):
        keys = self.lines['keyboard']; t = self.score.clock.bars[1]; a, b, c = sorted(n for n in keys.rows if n[0] == t)[:3]; name = lambda n, **new:dict(L_.where(self.score, keys, n), set=new)
        ask = [name(a, pitch=b[2]), name(b, pitch=b[2] + 1)]; r = self.make(*ask); self.assertEqual([x['after'][2] for x in r['changes']], [b[2], b[2] + 1]); self.assertEqual(self.make(*ask, on=r['project'], to='x.logicx')['written'], False)
        with self.assertRaisesRegex(Refuse, 'notes_change_places'):self.make(name(a, pitch=b[2], length=1), name(b, pitch=a[2]), to='y.logicx')

    def test_an_instrument_is_taken_from_another_track_once(self):
        a, b = self.lines['keyboard'].name, self.lines['bass'].name; ask = dict(track=a, set=dict(instrument=b)); r = self.make(ask); self.assertEqual([(c['before'], c['after']) for c in r['changes']], [(a, b)])
        self.assertEqual(self.make(ask, on=r['project'], to='x.logicx')['written'], False)

    def test_what_cannot_be_named_or_kept_is_refused(self):
        k = self.last[2]; other = dict(self.name, set=dict(velocity=9))
        for reason, *e in (('note_not_found', dict(self.name, pitch=k + 1, set=dict(velocity=9))), ('unknown_region', dict(other, region='None')), ('no_such_beat', dict(other, beat=9)), ('conflicting_edit', other, dict(other, set=dict(length=1))),
                           ('unknown_field', dict(other, set=dict(velocity_by=1))), ('invalid_velocity', dict(other, set=dict(velocity=128))), ('unknown_track', dict(track='None', set=dict(instrument='x')))):
            with self.subTest(reason), self.assertRaisesRegex(Refuse, reason):self.make(*e)
        with self.assertRaisesRegex(Refuse, 'project_changed'):self.make(other, base='0' * 64)
        drums = self.lines['drums']; hat = next(n for n in drums.rows if n[2] == 42)
        with self.assertRaisesRegex(Refuse, 'overlaps_same_key'):self.make(dict(L_.where(self.score, drums, hat), set=dict(length=.6)))
        self.assertEqual([p.name for p in self.dir.iterdir()], ['Song.logicx'])
        for fault, where in (('controller', 'controls'), ('note', 'notes')):
            self.server.fault = fault
            with self.assertRaisesRegex(Refuse, 'changed_outside_the_edit:' + where):self.make(other, to=fault + '.logicx')

    def test_the_logic_run_passes_and_a_spill_is_found(self):
        """live_project_edits.py with this server and the Sampler in place of Logic."""
        import live_project_edits as P
        root = self.dir / 'run'; strings = replace(self.lines['keyboard'], name='Strings', role='strings', region='String Part'); score = replace(self.score, lines=(*self.score.lines, strings)); first = root / 'build'
        import shutil
        shutil.copytree(self.build, first); [f.unlink() for f in (first / 'Score/performance.json', first / 'Arrangement.mid')]
        bank = [replace(z, wave=z.wave[::-1].copy()) for z in instruments.load(*runner.program_files(self.build, self.lines['keyboard']))[0]]; instruments.save('Strings', bank, *runner.program_files(first, strings))
        put_json(first / 'Score/performance.json', dict(score=asdict(score), measurements=dict(performance=key(asdict(score))))); publish(first / 'Arrangement.mid', midi.smf(score))
        edited, _ = edits.make(first, dict(edits=[dict(self.name, set=dict(pitch=self.last[2] + 2))]), root / 'Revisions'); self.server.score = score; project = self.server.project(root / 'P.logicx')
        made, _ = P.write(self.server, project, first, edited, root); self.assertEqual(set(made), {'notes', 'force', 'instrument'}); second = made['force'][0]; to, source = P.twins(first)
        swapped, _ = edits.make(first, dict(edits=[dict(region=next(l.region for l in score.lines if l.name == to), set=dict(instrument=source))]), root / 'Revisions'); runs = {}
        for k, b in dict(build=first, edited=edited, notes=edited, force=second, instrument=swapped).items():
            runs[k] = root / 'wav' / k; runs[k].mkdir(parents=True); s = edits.unattended.read_score(b); x = {l.name: renders.part(b, s, l)[0] for l in s.lines}; x.update(Mix=sum(x.values()), Silence=x['Strings'] * 0)
            for n, y in x.items():sf.write(str(runs[k] / (n + '.wav')), (np.floor(y * 2 ** 23) * 256).astype('int32'), 44100, subtype='PCM_24')
        self.assertEqual(P.judge(first, edited, second, runs, root)['failures'], []); f = runs['force'] / (self.bass.name + '.wav'); y, _ = sf.read(str(f), always_2d=True); sf.write(str(f), y * .99, 44100, subtype='PCM_24')
        self.assertIn('force:changed_outside_the_edit:' + self.bass.name, P.judge(first, edited, second, runs, root)['failures'])


edits_make = edits.make

if __name__ == '__main__':unittest.main()
