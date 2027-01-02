"""Small deterministic invariants, separate from the seeded qualification."""
from dataclasses import replace
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import numpy as np
from notefit import sampler as S
from Scripts.score_rebuild import dynamics, instruments, runner
import strike


class StrikeTests(unittest.TestCase):
    def setUp(self):
        self.clock = S.Clock([500000,505000,495000],4)
        self.rows = [(t,t+120,60,100) for t in (120,2500,4940)]
        t = np.arange(S.HR)/S.HR
        wave = .25*np.sin(2*np.pi*420*t)*np.exp(-t)
        self.zone = dynamics.Zone(60,0,127,0,127,0,None,np.column_stack([wave,wave]).astype('f'))

    def play(self, shot):
        bank = [replace(self.zone,oneshot=shot)]
        return S.render(self.clock,self.rows,bank,dynamics.layout(bank),4*S.HR,mono=True)

    def test_long_decay_is_not_cut(self):
        target = self.play(True)
        rows,bank,_ = strike.choose(self.clock,self.rows,self.rows,[self.zone],target,target*0)
        self.assertTrue(bank[0].oneshot)
        out = S.render(self.clock,rows,bank,dynamics.layout(bank),len(target),mono=True)
        self.assertGreater(np.max(abs(out[40000:43000])),.01)
        np.testing.assert_array_equal(out,target)

    def test_false_edits_and_gated_ends(self):
        target = self.play(False)
        bad = [(130,250,60,100),(2500,2620,60,55),self.rows[2],(6630,6750,60,100)]
        rows,bank,_ = strike.choose(self.clock,self.rows,bad,[replace(self.zone,oneshot=True)],target,target*0)
        self.assertEqual(rows,tuple(self.rows))
        self.assertFalse(bank[0].oneshot)

    def test_sparse_and_bleed(self):
        for shot in (False,True):
            target = self.play(not shot)
            zone = replace(self.zone,oneshot=shot,choke=2)
            for notes,donor in [(self.rows,20*target),(self.rows[:2],0*target)]:
                rows,bank,report = strike.choose(self.clock,notes,notes,[zone],target,donor)
                self.assertEqual(rows,tuple(notes))
                self.assertIs(bank[0],zone)
                self.assertEqual(report['zones'][0]['decision'],'keep')

    def test_no_gain_preserves_hat(self):
        zone = replace(self.zone,root=42)
        native = [(0,60,42,72)]
        silent = np.zeros(S.HR)
        rows,bank,report = strike.choose(self.clock,native,[(7,67,42,80)],[zone],silent,silent)
        self.assertEqual(rows,tuple(native))
        self.assertIs(bank[0],zone)
        self.assertEqual(report['pieces'][42]['decision'],'keep')

    def test_same_velocity_different_attack_levels(self):
        # Three isolated hits of one zone, with a quieter middle take.
        # Both counterfactuals must use that strike's own attack level.
        levels = [1.0,.5,1.0]
        for shot in (True,False):
            target = self.play(shot)
            for row,level in zip(self.rows,levels):
                start = self.clock.sample(row[0])
                target[start:start+S.HR] *= level
            prior = replace(self.zone,oneshot=not shot)
            _,bank,report = strike.choose(self.clock,self.rows,self.rows,[prior],target,0*target)
            votes = report['zones'][0]['passes'][-1]['votes']
            np.testing.assert_allclose([v['gain'] for v in votes],levels)
            self.assertEqual(bank[0].oneshot,shot)

    def test_layer_votes_do_not_transfer(self):
        for prior in (True,False):
            soft = replace(self.zone,hard=79,oneshot=prior)
            loud = replace(self.zone,soft=80,oneshot=prior)
            notes = self.rows + [(7100,7220,60,65)]
            truth = [soft,replace(loud,oneshot=not prior)]
            target = S.render(self.clock,notes,truth,dynamics.layout(truth),5*S.HR,mono=True)
            _,bank,record = strike.choose(self.clock,notes,notes,[soft,loud],target,target*0)
            self.assertIs(bank[0],soft)
            self.assertEqual(bank[1],truth[1])
            item = record['zones'][1]
            self.assertEqual(item['decision'],'gate' if prior else 'ring')
            self.assertEqual([v['hit'] for v in item['passes'][-1]['votes']],self.rows)

    def test_window_keeps_choke_and_clock(self):
        bank = [replace(self.zone,high=60,choke=1,oneshot=True),
                replace(self.zone,low=61,root=61,choke=1,oneshot=True)]
        rows = self.rows + [(5040,5180,61,80)]
        index = dynamics.layout(bank)
        full = S.render(self.clock,rows,bank,index,4*S.HR,mono=True)
        excerpt = strike.window(self.clock,rows,bank,index,115002,158000)
        np.testing.assert_allclose(excerpt,full[115002:158000],atol=1e-12)

    def test_program_survives_roundtrip(self):
        line = SimpleNamespace(role='percussion',name='Percussion')
        with TemporaryDirectory() as tmp, patch.dict(os.environ,dict(
                LPM_MIDI_ASIS='1',LPM_MIDI_BANKS=str(Path(tmp).resolve()),LPM_MIDI_PROGRAMS=str(Path(tmp).resolve()/'new'))):
            files = runner.program_files(Path(tmp).resolve()/'new',line)
            instruments.save(line.name,[self.zone],*files)
            zones,_ = instruments.load(*runner.source_banks([line])[line.name])
            self.assertFalse(zones[0].oneshot)

    def test_no_override_uses_original_final_kit(self):
        line = SimpleNamespace(role='percussion',name='Percussion')
        with TemporaryDirectory() as tmp, patch.dict(os.environ,dict(
                LPM_MIDI_ASIS='1',LPM_MIDI_BANKS=str(Path(tmp).resolve()),LPM_MIDI_PROGRAMS='')):
            files = runner.program_files(Path(tmp).resolve(),line)
            mixed = [replace(self.zone,hard=79,choke=2),
                     replace(self.zone,soft=80,oneshot=True,choke=2)]
            instruments.save(line.name,mixed,*files)
            bank,_ = instruments.load(*runner.source_banks([line])[line.name])
            self.assertEqual(bank,mixed)

    def test_keep_emits_no_program(self):
        import stage_notes
        score = SimpleNamespace(clock=SimpleNamespace(tempi=[500000]*3,meter=4))
        from dataclasses import make_dataclass
        line = make_dataclass('Line',[('rows',tuple)])(tuple(self.rows))
        silent = np.zeros((4096,2))
        chosen,program,audit = stage_notes.decide(score,line,line,[self.zone],silent,silent,{},None)
        self.assertEqual(chosen,line)
        self.assertIsNone(program)
        self.assertEqual(audit['zones'][0]['decision'],'keep')

    def test_paired_overlapping_repeats_in_both_directions(self):
        rows = [(t,t+120,60,100) for t in range(120,6000,480)]
        index = dynamics.layout([self.zone])
        for shot in (False,True):
            truth = [replace(self.zone,oneshot=shot)]
            target = S.render(self.clock,rows,truth,index,5*S.HR,mono=True)
            prior = [replace(self.zone,oneshot=not shot)]
            _,bank,report = strike.choose(self.clock,rows,rows,prior,target,0*target)
            item = report['zones'][0]
            self.assertEqual(bank,truth)
            self.assertEqual(item['method'],'paired')
            evidence = item['paired'][-1]
            self.assertGreater(evidence['interval'][0],0)
            pairs = evidence['votes']
            self.assertEqual(len(pairs),len(rows))
            self.assertTrue(all(a['stop']<=b['start'] for a,b in zip(pairs,pairs[1:])))

    def test_uncertain_pairs_keep_original(self):
        rows = [(t,t+120,60,100) for t in range(120,6000,480)]
        index = dynamics.layout([self.zone])
        target = S.render(self.clock,rows,[replace(self.zone,oneshot=True)],index,5*S.HR,mono=True)
        with patch('stock_meter.uncertainty',return_value={'gap':[-1,1]}):
            _,bank,report = strike.choose(self.clock,rows,rows,[self.zone],target,0*target)
        self.assertFalse(report['zones'][0]['paired'][0]['accepted'])
        self.assertIs(bank[0],self.zone)

    def test_first_version_survives_import_and_program_copy(self):
        from dataclasses import asdict
        import common
        from Scripts.score_rebuild import arrange, beat, storage
        line = arrange.Line(0,'percussion','','Percussion','','',9,tuple(self.rows),((0,11,100),))
        score = arrange.Score(beat.Clock.make([500000]*3), (line,), ())
        with TemporaryDirectory() as tmp:
            src = Path(tmp).resolve()
            dest = src/'out'
            def save(folder, value):
                data = asdict(value)
                storage.put_json(folder/'Score/performance.json',
                                 dict(score=data,measurements=dict(performance=storage.key(data))))
            save(src,score)
            instruments.save(line.name,[self.zone],*runner.program_files(src,line))
            with patch.dict(os.environ,dict(LPM_MIDI_ASIS='1',LPM_MIDI_BANKS=str(src),
                                            LPM_MIDI_UNFITTED=line.role,LPM_MIDI_PROGRAMS=str(dest))):
                changed = replace(line,rows=line.rows[:-1],cc=())
                restored = runner.original_lines(replace(score,lines=(changed,)))
                save(dest,restored)
                runner.copy_program(src,line,*runner.program_files(dest,line))
                self.assertEqual(runner.source_program(src,line),runner.program_files(src,line))
                self.assertIn(line.role,common.same_input(dest,src,{line.role:common.UNTOUCHED},[line.role]))
