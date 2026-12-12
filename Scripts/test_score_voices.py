"""Synthetic sample generation, mapping and playback without a source recording."""
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
import wave

import numpy as np

from .score_voices.model import FRAMES, LOOP, RATE, InvalidInstrument, parameters, zone
from .score_voices.exs import generate, verify
from .score_voices.preview import play


def two(stereo=False):
    return dict(seed=131, channels=2 if stereo else 1, zones=[
        zone(velocities=(0,95), partials=(1,0,.32), pan=-1 if stereo else 0),
        zone(velocities=(96,127), partials=(1,.7), pan=1 if stereo else 0)])


def measure(data, at, frequency, harmonic):
    sample = data[round(RATE*at):round(RATE*at)+RATE//5]
    energy = np.abs(np.fft.rfft(sample))
    fundamental = int(np.argmax(energy))
    return fundamental*5, energy[frequency*harmonic//5] / energy[frequency//5]


class Voices(unittest.TestCase):
    def setUp(self):
        output = tempfile.TemporaryDirectory()
        self.addCleanup(output.cleanup)
        self.root = Path(output.name)

    def test_play_uses_the_verified_model_and_bytes(self):
        import shutil
        for named in (False, True):
            with self.subTest(named=named):
                model = two(True)
                dest = self.root / str(named)
                generate(model, dest, named=named)
                left, right = sorted(dest.glob("*.wav"))

                def swap():
                    shutil.copyfile(right, left)
                    model["zones"][0]["velocities"][1] = 87
                    model["zones"][1]["velocities"][0] = 88
                    yield 0, 69, 95, .3

                playback = play(dest, model, swap(), .5, named=named)
                self.assertGreater(np.abs(playback[:,0]).max(), .2)
                self.assertFalse(playback[:,1].any())
                with self.assertRaises(InvalidInstrument):
                    verify(dest, two(True), named=named)

    def test_verification_rejects_external_hard_links(self):
        import os
        model = two()
        dest = self.root / "linked"
        generate(model, dest)
        os.link(dest/"Zone000.wav", self.root/"external.wav")
        with self.assertRaises(InvalidInstrument):
            verify(dest, model)

    def test_changed_earlier_sample_cannot_pass_the_final_check(self):
        from unittest.mock import patch
        from .score_voices import exs
        model = two()
        dest = self.root / "raced"
        generate(model, dest)
        original = exs._files

        def replace_earlier(*args):
            for i, entry in enumerate(original(*args)):
                if i == 1:
                    (dest/"Zone000.wav").write_bytes((dest/"Zone001.wav").read_bytes())
                yield entry

        with patch.object(exs, "_files", replace_earlier), self.assertRaises(InvalidInstrument):
            verify(dest, model)

    def test_identical_copy_cannot_replace_the_verified_directory(self):
        import shutil
        from unittest.mock import patch
        from .score_voices import exs
        model = two()
        dest = self.root / "package"
        generate(model, dest, named=True)
        original = exs._files

        def swap_package(*args):
            for i, entry in enumerate(original(*args)):
                if i == 1:
                    dest.rename(self.root / "initial")
                    shutil.copytree(self.root / "initial", dest)
                yield entry

        with patch.object(exs, "_files", swap_package), self.assertRaises(InvalidInstrument):
            verify(dest, model, named=True)

    def test_same_bytes_replaced_after_first_read_are_detected(self):
        from unittest.mock import patch
        from .score_voices import exs
        model = two()
        dest = self.root / "package"
        generate(model, dest)
        original = exs._files

        def replace_first(*args):
            for i, entry in enumerate(original(*args)):
                if i == 1:
                    sample = dest / "Zone000.wav"
                    replacement = self.root / "same.wav"
                    replacement.write_bytes(sample.read_bytes())
                    replacement.replace(sample)
                yield entry

        with patch.object(exs, "_files", replace_first), self.assertRaises(InvalidInstrument):
            verify(dest, model)

    def test_an_unobserved_contributor_does_not_establish_an_overlap(self):
        from .score_voices.fit import fit
        for rate, first, second in [(22050,120,127), (44100,69,71)]:
            with self.subTest(rate=rate):
                t = np.arange(rate)/rate
                signal = .18*np.sin(2*np.pi*440*2**((first-69)/12)*t)
                row = dict(key=first, velocity=88, rate=rate, articulation="sustain",
                           samples=np.column_stack((signal, signal)))
                with self.assertRaisesRegex(InvalidInstrument, "unresolved_overlap"):
                    fit([row, dict(row, others=[(second,88)])], seed=147)

    def test_stereo_mixture_contributes_information_absent_from_the_solos(self):
        from .score_voices.fit import fit
        from .score_voices.model import select

        t = np.arange(RATE)/RATE
        def tone(key, ratio):
            phase = 2*np.pi*440*2**((key-69)/12)*t
            return np.sin(phase)+ratio*np.sin(phase*3)

        def row(key, left, right, others=()):
            return dict(key=key, velocity=88, rate=RATE, articulation="sustain",
                        samples=np.column_stack((left,right)), others=others)
        bass = .4*tone(48,.28)
        lead = .16*tone(69,.08)
        solo = [row(48,bass,bass), row(69,lead,lead)]
        combined = row(69,.16*tone(69,.54),bass,[(48,88)])
        model = fit(solo + [combined]*4, seed=106)["sustain"]
        partials = model["zones"][select(model,69,88)]["partials"]
        self.assertAlmostEqual(partials[2]/partials[0], .45, delta=.05)

    def test_register_boundary_preserves_every_observed_dynamic(self):
        from .score_voices.fit import fit
        from .score_voices.model import select
        t = np.arange(RATE)/RATE
        rows = []
        for key, velocity, ratio in [(60,88,.05), (71,120,.77), (72,88,.08)]:
            phase = 2*np.pi*440*2**((key-69)/12)*t
            x = .14*(np.sin(phase) + ratio*np.sin(phase*2))
            rows.append(dict(key=key, velocity=velocity, rate=RATE, articulation="sustain",
                             samples=np.column_stack((x,x))))
        model = fit(rows, seed=13)["sustain"]
        patch = generate(model, self.root/"split")
        for row, level in zip(rows, [.05,.77,.08]):
            key, velocity = row["key"], row["velocity"]
            index = select(model, key, velocity)
            z = model["zones"][index]
            self.assertAlmostEqual(z["partials"][1]/z["partials"][0], level, delta=.025)
            start = 172 + index*(84+148) + 84
            data = patch.read_bytes()
            self.assertLessEqual(data[start+6], key)
            self.assertGreaterEqual(data[start+7], key)
            self.assertEqual(list(data[start+9:start+11]), z["velocities"])

    def test_slow_attack_is_not_replayed_on_held_notes(self):
        model = dict(seed=211, channels=1, zones=[zone(envelope=(.5,.15,1,.04))])
        dest = self.root / "slow"
        patch = generate(model, dest)
        sound = play(dest, model, [(0,69,125,6)], 6.2)[:,0]
        stable = sound[RATE:6*RATE].reshape(-1,RATE//20)
        rms = np.sqrt(np.mean(stable**2, axis=1))
        self.assertGreater(rms.min()/rms.max(), .98)
        lo, hi = struct.unpack_from("<II",patch.read_bytes(),172+84+20)
        self.assertGreaterEqual(lo, RATE//2)
        self.assertGreater(hi, lo)

    def test_fourfold_transposition_rejects_folded_partial(self):
        model = dict(seed=212, channels=1, zones=[zone(partials=[1]+[0]*23+[.7])])
        dest = self.root / "high"
        generate(model, dest)
        x = play(dest, model, [(0,93,123,1.3)], 1.5)[:,0]
        power = np.abs(np.fft.rfft(x[RATE//10:RATE//10+RATE]*np.hanning(RATE)))
        self.assertEqual(int(power.argmax()), 1760)
        self.assertLess(power[100]/power[1760], .001)

    def test_event_ending_on_the_last_frame_is_valid(self):
        dest = self.root / "edge"
        model = two(True)
        generate(model, dest)
        sound = play(dest, model, [(.8,69,88,.2)], 1.)
        self.assertEqual(len(sound), RATE)
        self.assertFalse(sound[:35280].any())
        self.assertTrue(sound[-8820:].any())
        with self.assertRaises(InvalidInstrument):
            play(dest, model, [(.8,69,88,.2+1/RATE)], 1.)

    def test_one_short_peak_cannot_separate_two_near_unisons(self):
        from .score_voices.fit import fit

        def observation(key, frequency, count):
            t = np.arange(count) / RATE
            sound = .23 * np.sin(2*np.pi*frequency*t)
            return dict(key=key, velocity=88, rate=RATE, articulation="decay",
                        samples=np.column_stack((sound, sound)))
        # A2's third partial and E4's fundamental are only 0.372 Hz apart.
        solo = [observation(45, 330, RATE), observation(64, 440*2**(-5/12), RATE)]
        for length in (.04, .12, .4):
            with self.subTest(duration=length):
                both = dict(observation(45, 330, round(RATE*length)), others=[(64,88)])
                with self.assertRaisesRegex(InvalidInstrument, "unresolved_overlap"):
                    fit([*solo, both], seed=702)

    def test_hann_leakage_cannot_substitute_for_a_missing_contributor(self):
        from .score_voices.fit import fit

        def observation(key, hz, count):
            signal = .23*np.sin(2*np.pi*hz*np.arange(count)/RATE)
            return dict(key=key, velocity=88, rate=RATE, articulation="decay",
                        samples=np.column_stack((signal, signal)))

        for key, partial, other, seconds in [(57,1,58,.5), (40,5,68,.6), (40,5,68,1.)]:
            with self.subTest(key=key, seconds=seconds):
                hz = partial*440*2**((key-69)/12)
                solos = [observation(key, hz, RATE), observation(other, 440*2**((other-69)/12), RATE)]
                single = observation(key, hz, round(seconds*RATE))
                with self.assertRaisesRegex(InvalidInstrument, "unresolved_overlap"):
                    fit([*solos, dict(single, others=[(other,88)])], seed=708)

    def test_real_nearby_contributors_are_resolved_in_the_same_channel(self):
        from .score_voices.fit import fit

        def observation(key, sound):
            return dict(key=key, velocity=88 if key == 57 else 120, rate=RATE,
                        articulation="decay", samples=np.column_stack((sound, sound)))

        t = np.arange(RATE)/RATE
        low = .23*np.sin(2*np.pi*220*t)
        high = .05*np.sin(2*np.pi*220*2**(1/12)*t)
        for seconds in (.19, .23, .28):
            # The weaker tone is 2.49 to 3.66 unpadded bins away from the first.
            with self.subTest(seconds=seconds):
                mixture = observation(57, (low+high)[:round(seconds*RATE)])
                result = fit([observation(57, low), observation(58, high),
                              dict(mixture, others=[(58,120)])], seed=709)
                self.assertEqual(len(result["decay"]["zones"]), 2)

    def test_short_sustain_loop_keeps_each_stretched_partial_in_tune(self):
        import soundfile as sf

        for root, stiffness in [(57,.0004), (45,.0021), (69,.004), (40,.0004)]:
            with self.subTest(root=root):
                z = zone(root=root, partials=(1,.6,.4,.2), stiffness=stiffness, sweep=(2,.5))
                model = dict(seed=710, channels=1, zones=[z])
                dest = self.root / str(root)
                patch = generate(model, dest).read_bytes()
                frames, start, stop = struct.unpack_from("<III", patch, 172+84+16)
                pcm, rate = sf.read(dest/"Zone000.wav")
                self.assertEqual((len(pcm),rate), (frames,RATE))
                self.assertEqual(struct.unpack_from("<I", patch, 172+232+84+4)[0], frames)
                self.assertGreaterEqual(start, 1.5*RATE)
                self.assertGreater(frames, stop)
                # One exact period gives integer cycle counts, independent of
                # the generator's choice of duration and phase.
                spectrum = np.abs(np.fft.rfft(pcm[start:stop]))
                bins = np.fft.rfftfreq(stop-start, 1/RATE)
                base = 440*2**((root-69)/12)
                errors = []
                for k in range(1,5):
                    nominal = base*k*np.sqrt(1+stiffness*k*k)
                    band = np.flatnonzero(abs(bins-nominal) < .3*base)
                    peak = band[np.argmax(spectrum[band])]
                    self.assertGreater(spectrum[peak], .1*spectrum.max())
                    errors.append(abs(1200*np.log2(bins[peak]/nominal)))
                self.assertLess(max(errors), 1., errors)
                seconds = (stop+512)/RATE
                held = play(dest, model, [(0,root,127,seconds)], seconds)[:,0]
                np.testing.assert_array_equal(held[stop:], pcm[start:start+512])

    def test_concurrent_key_has_the_same_voice_in_the_model_and_exs(self):
        from .score_voices.fit import fit
        from .score_voices.model import select

        def tone(key, ratio):
            phase = 2*np.pi*440*2**((key-69)/12)*np.arange(RATE)/RATE
            return .22 * (np.sin(phase)+ratio*np.sin(phase*2))

        def row(key, velocity, left, right, others=()):
            return dict(key=key, velocity=velocity, rate=RATE, articulation="sustain",
                        samples=np.column_stack((left, right)), others=others)

        bright, quiet = tone(60, .77), tone(72, .08)
        rows = [row(60,120,bright,bright), row(72,88,quiet,quiet),
                row(72,88,quiet,tone(71,.77),[(71,120)])]
        model = fit(rows, seed=703)["sustain"]
        raw = generate(model, self.root/"concurrent").read_bytes()
        for key, velocity, expected in [(60,120,.77), (71,120,.77), (72,88,.08)]:
            with self.subTest(key=key):
                matches = []
                for i in range(len(model["zones"])):
                    offset = 172 + 232*i + 84
                    if (raw[offset+6] <= key <= raw[offset+7]
                            and raw[offset+9] <= velocity <= raw[offset+10]):
                        matches.append(struct.unpack_from("<I", raw, offset+92)[0])
                index = select(model, key, velocity)
                self.assertEqual(matches, [index])
                weights = model["zones"][index]["partials"]
                self.assertAlmostEqual(weights[1]/weights[0], expected, delta=.025)

    def test_sustain_amplitude_does_not_depend_on_the_attack_phase(self):
        for key, attack in [(69,.0875), (69,.1631), (52,.2327), (81,.4937)]:
            with self.subTest(root=key, attack=attack):
                model = dict(seed=704, channels=1, zones=[zone(root=key, envelope=(attack,.15,1,.04))])
                dest = self.root / str(attack)
                patch = generate(model, dest)
                start, stop = struct.unpack_from("<II", patch.read_bytes(), 172+84+20)
                self.assertGreaterEqual(start, attack*RATE)
                self.assertLess(start, stop)
                wave = play(dest, model, [(0,key,125,6)], 6.1)[RATE:6*RATE,0]
                # Resolve even a dip shorter than a period with the quadrature
                # component derived from two successive samples of a sinusoid.
                omega = 2*np.pi*440*2**((key-69)/12)/RATE
                other = (wave[1:] - wave[:-1]*np.cos(omega)) / np.sin(omega)
                envelope = np.hypot(wave[:-1], other)
                self.assertGreater(envelope.min()/envelope.max(), .98)

    def test_fractional_resampling_rejects_images_and_preserves_the_partial(self):
        for key in (70, 66):
            with self.subTest(key=key):
                model = dict(seed=705, channels=1, zones=[zone(root=69, partials=[1]+[0]*38+[.7])])
                dest = self.root / str(key)
                generate(model, dest)
                data = play(dest, model, [(0,key,123,1.4)], 1.5)[RATE//10:RATE//10+RATE,0]
                ratio = 2**((key-69)/12)
                window = np.hanning(len(data))
                phase = -2j * np.pi * np.arange(len(data)) / RATE

                def amp(f):
                    return abs(np.sum(data * window * np.exp(phase * f)))

                direct = amp(440 * ratio)
                self.assertGreater(direct, 10)
                for multiple in (1, 2, 4, 8, 16):
                    image = (multiple*RATE - 17600)*ratio
                    with self.subTest(image_hz=round(image % RATE, 3)):
                        self.assertLess(amp(image)/direct, .001)
                self.assertAlmostEqual(amp(17600 * ratio) / direct, .7, delta=.01)

    def test_swept_partial_enters_the_audible_band_without_folding(self):
        dest = self.root / "swept"
        voice = zone(root=69, partials=[1]+[0]*38+[.7], sweep=(2,.5))
        model = dict(seed=707, channels=1, zones=[voice])
        generate(model, dest)
        x = play(dest, model, [(0,69,125,4)], 4.1)[:,0]
        early = x[RATE//20:RATE//4]
        high = np.abs(np.fft.rfft(early*np.hanning(len(early))))
        self.assertLess(high[1000:].max()/high.max(), .001)
        held = x[2*RATE:3*RATE]
        stable = np.abs(np.fft.rfft(held*np.hanning(RATE)))
        self.assertGreater(stable[440], 100.)
        self.assertAlmostEqual(stable[17600]/stable[440], .7, delta=.01)

    def test_slow_pitch_transient_is_not_part_of_the_recurring_tone(self):
        from scipy.signal import hilbert

        for start in (2., .5):
            with self.subTest(start=start):
                dest = self.root / str(start)
                voice = zone(sweep=(start,.5))
                model = dict(seed=706, channels=1, zones=[voice])
                generate(model, dest)
                x = play(dest, model, [(0,69,127,6)], 6.1)[:,0]
                phase = np.unwrap(np.angle(hilbert(x)))
                hop = RATE//50
                pitch = (phase[hop:]-phase[:-hop])*RATE/(2*np.pi*hop)
                self.assertGreater(abs(pitch[hop]-440), 100)
                held = pitch[round(1.8*RATE):round(5.9*RATE)]
                self.assertLess(float(np.max(np.abs(held - 440))), .5)

    def test_decimal_half_frame_endpoints_have_one_representation(self):
        dest = self.root / "exact"
        model = two()
        generate(model, dest)
        for start, length, stop in [(.010,.035,.045), (.013,.032,.045), (.8,.2,1.)]:
            with self.subTest(start=start, length=length):
                track = play(dest, model, [(start,69,88,length)], stop)
                self.assertFalse(track[:round(start*RATE)].any())
                self.assertTrue(track[round(start*RATE):].any())
                with self.assertRaisesRegex(InvalidInstrument, "invalid_time"):
                    play(dest, model, [(start,69,88,length+1/RATE)], stop)

    def test_collect_multiple_instruments_with_unique_files(self):
        # Logic can collect every instrument into one shared samples directory.
        seen = set()
        for name, model in (("lead", two()), ("pad", two(True))):
            dest = self.root / name
            instrument = generate(model, dest, named=True)
            allowed = verify(dest, model, named=True)
            self.assertEqual(set(allowed), {f.name for f in dest.iterdir()})
            self.assertTrue(seen.isdisjoint(path.casefold() for path in allowed))
            seen.update(path.casefold() for path in allowed)
            self.assertEqual(instrument.suffix, ".exs")
            raw = instrument.read_bytes()
            self.assertEqual(raw[20:84].split(b"\0")[0].decode(), instrument.stem)
            for index in range(2):
                offset = 172 + 2 * 232 + index * 684 + 84 + 336
                sample = raw[offset:offset+256].split(b"\0")[0].decode()
                self.assertIn(sample, allowed)
                self.assertEqual(sample, f"{instrument.stem}_{index:03d}.wav")
                zone_index = struct.unpack_from("<I", raw, 172 + index * 232 + 84 + 92)[0]
                self.assertEqual(zone_index, index)
            again = self.root / (name + "Again")
            generate(model, again, named=True)
            self.assertEqual(verify(again, model, named=True), allowed)
            self.assertTrue(play(dest, model, [(.1,69,90,.3)], 1, named=True).any())
            with self.assertRaises(InvalidInstrument):
                verify(dest, model)

    def test_reflection_impulses_have_geometric_decay(self):
        from .score_voices.generate import _reflections
        from scipy.signal import lfilter
        impulse = np.zeros(5100)
        impulse[0] = 1.
        for side in (0, 1):
            wet = np.zeros_like(impulse)
            for i, n in enumerate((557,811,1117,1543)):
                delay = n + side * (16 + 6*i)
                taps = np.zeros(delay+1)
                taps[0], taps[-1] = 1., -10**(-3*delay / (.68 * RATE))
                wet[delay:] += lfilter([1.], taps, impulse[:-delay])
            expected = impulse + .3 * .25 * lfilter([.4], [1.,-.6], wet)
            np.testing.assert_allclose(_reflections(impulse, (.68,.3), side), expected,
                                       rtol=0., atol=1e-15)

    def test_zones_loop_and_reusable_key_release(self):
        model = two()
        dest = self.root / "first"
        generate(model, dest)
        verify(dest, model)
        raw = (dest / "Voice.exs").read_bytes()
        self.assertEqual(len(raw), 84+88+2*(84+148)+2*(84+600))
        self.assertEqual(struct.unpack_from("<4I", raw), (257,88,0,64))
        self.assertEqual(struct.unpack_from("<4I", raw, 88), (2,0,2,0))
        for i in range(2):
            body = 172+232*i+84
            self.assertEqual(raw[body+1], 69)
            self.assertEqual(tuple(raw[body+9:body+11]), [(0,95),(96,127)][i])
            self.assertEqual(struct.unpack_from("<4I", raw,body+12), (0,88200,4410,83790))
            with wave.open(str(dest / f"Zone{i:03d}.wav"), "rb") as f:
                self.assertEqual(f.getparams()[:4], (1,3,44100,88200))
        events = [(.25,69,88,.5), (1,69,120,.5), (1.75,81,88,2.5)]
        sound = play(dest, model, events, 5)[:,0]
        for at, key, harmonic, weight in [(.39,440,3,.32), (1.1,440,2,.7), (3.8,880,3,.32)]:
            hz, amount = measure(sound, at, key, harmonic)
            self.assertEqual(hz,key)
            self.assertAlmostEqual(amount, weight, delta=.02)
        self.assertLess(np.max(np.abs(sound)),.91)
        self.assertEqual(np.max(np.abs(sound[round(4.32*RATE):])),0)
        self.assertFalse(play(dest, model, [], 3).any())

    def test_stereo_silence_velocity_boundary_and_new_melody(self):
        model = two(True)
        dest = self.root / "panned"
        generate(model, dest)
        events = [(.1,69,95,.25), (.55,69,96,.35), (1.2,81,95,1.5)]
        audio = play(dest, model, events, 3)
        for start, stop, channel in [(.1,.35,0), (.55,.9,1), (1.2,2.7,0)]:
            block = audio[round(start*RATE):round(stop*RATE)]
            self.assertEqual(np.max(np.abs(block[:,1-channel])),0)
            self.assertGreater(np.max(np.abs(block[:,channel])),.1)
        revised = play(dest, model, [(.6,57,96,.45)], 2)
        self.assertFalse(revised[:round(.6*RATE)].any())
        self.assertEqual(measure(revised[:,1], .65, 220, 2)[0],220)
        self.assertFalse(revised[round(1.1*RATE):].any())

    def test_missing_wav_modified_loop_and_forged_media_fail(self):
        model = two()
        dest = self.root / "invalid"
        generate(model,dest)
        path = dest / "Voice.exs"
        original = path.read_bytes()
        for index in [172+84+24, 172+84+92, 636+84, 636+84+336]:
            value = bytearray(original)
            value[index] ^= 1
            path.write_bytes(value)
            with self.assertRaises(InvalidInstrument):
                verify(dest, model)
        path.write_bytes(original)
        sample = dest / "Zone000.wav"
        value = bytearray(sample.read_bytes())
        value[-7] ^= 1
        sample.write_bytes(value)
        with self.assertRaises(InvalidInstrument):
            verify(dest, model)
        sample.unlink()
        with self.assertRaises(InvalidInstrument):
            verify(dest, model)

    def test_reject_samples_time_series_and_invalid_mappings(self):
        for field, value in [("pcm", [0]), ("timestamps", [42]), ("phase", [1]),
                             ("residual", [1]), ("partials", [1]*129),
                             ("velocities", [0,94]), ("velocities", [0,96]),
                             ("envelope", [0,1,1,30]), ("keys", [1,127]),
                             ("level", float("nan")), ("noise", [[1000,100,.2,.01,.1]])]:
            with self.subTest(field=field), self.assertRaises(InvalidInstrument):
                model = two()
                model["zones"][0][field] = value
                parameters(model)

    def test_regenerate_from_parameters_without_a_recording_or_network(self):
        import shutil
        model = two(True)
        model["zones"][1].update(width=.2, pan=.5, room=[.3,.15], noise=[[200,3000,.08,.004,.03]])
        dest = self.root / "original"
        generate(model, dest)
        expected = verify(dest, model)
        fresh = self.root / "isolated"
        package = fresh / "instrument"
        package.mkdir(parents=True)
        for name in ("__init__.py", "model.py", "generate.py", "exs.py"):
            shutil.copyfile(Path(__file__).parent / "score_voices" / name, package / name)
        runner = """
import json, sys
def deny(event, args):
    if event.startswith("socket.") or event in ("subprocess.Popen", "os.system"):
        raise PermissionError()
sys.addaudithook(deny)
sys.path[:0] = [".", *sys.argv[1:]]
from instrument.exs import generate
generate(json.load(sys.stdin), "rebuilt")
"""
        import scipy
        libraries = sorted({str(Path(m.__file__).resolve().parents[1]) for m in (np, scipy)})
        subprocess.run([sys.executable, "-I", "-B", "-c", runner, *libraries],
                       check=True, cwd=fresh, input=parameters(model), timeout=30)
        actual = {p.name: sha256(p.read_bytes()).hexdigest() for p in (fresh/"rebuilt").iterdir()}
        self.assertEqual(actual, expected)
        self.assertEqual(len(expected), 3)
        model["seed"] += 1
        with self.assertRaises(InvalidInstrument):
            verify(dest, model)

    def test_percussion_decay_and_independent_sample_headers(self):
        hit = zone(root=38, articulation="decay", partials=(), envelope=(.001,.02,0,.012),
                   modes=[(145,.9,.063),(392,.24,.025)], noise=[(2000,9000,.06,.001,.04)],
                   sweep=(1.8,.018), width=.6, room=(.25,.08))
        model = dict(seed=19, channels=2, zones=[hit])
        dest = self.root / "hit"
        generate(model, dest)
        exs = (dest/"Voice.exs").read_bytes()
        self.assertEqual(exs[172+84+33], 0)
        self.assertEqual(struct.unpack_from("<4I4s", exs,404), (0x3000101,600,0,0,b"TBOS"))
        ref = exs[488:]
        wav = (dest/"Zone000.wav").read_bytes()
        self.assertEqual(struct.unpack_from("<6I",ref), (wav.index(b"data")+8,88200,44100,24,2,2))
        self.assertEqual(struct.unpack_from("<4sII",ref,28), (b"EVAW", len(wav),0))
        self.assertEqual(ref[336:592].rstrip(b"\0"), b"Zone000.wav")
        sound = play(dest, model, [(.1,38,100,2.3)], 3)
        self.assertGreater(np.max(np.abs(sound[:RATE//2])), .2)
        self.assertLess(np.max(np.abs(sound[RATE:])), .0001)
        self.assertGreater(np.std(sound[:,0] - sound[:,1]), .001)
        (dest/"other.wav").write_bytes(wav)
        with self.assertRaises(InvalidInstrument):
            verify(dest, model)

    def test_sustain_join_preserves_phase_and_refuses_aliased_only_zone(self):
        model = two()
        model["zones"][0].update(stiffness=.0002, sweep=[1.2,.018])
        generate(model,self.root/"loop")
        import soundfile as sf
        data, _ = sf.read(self.root/"loop"/"Zone000.wav")
        lo, hi = LOOP
        np.testing.assert_array_equal(data[hi-1:hi+8], data[lo-1:lo+8])
        bad = dict(seed=0, channels=1, zones=[zone(root=127, partials=[0,1])])
        with self.assertRaises(InvalidInstrument):
            generate(bad, self.root/"bad")
        self.assertFalse((self.root/"bad").exists())

    def test_fit_attributes_shared_chord_bins_and_partitions_dynamics(self):
        from .score_voices.fit import fit
        from .score_voices.model import select
        t = np.arange(RATE) / RATE
        def tone(key, overtones):
            f = 440 * 2**((key - 69)/12)
            return sum(a * np.sin(2*np.pi*f*(i+1)*t) for i,a in enumerate(overtones)) * .18
        quiet, bright = tone(69,[1,0,.32]), tone(69,[1,.7])
        bass = tone(57,[1,.2,.4])
        def row(key, velocity, sound, other=()):
            return dict(key=key, velocity=velocity, articulation="sustain", others=other,
                        samples=np.column_stack((sound,sound)), rate=RATE)
        rows = [row(69,88,quiet), row(69,120,bright), row(57,88,bass)]
        rows += [row(69,88,quiet + 1.3*bass, [(57,88)]) for _ in range(3)]
        observed = fit(rows, seed=123)
        model = observed["sustain"]
        low, high = [model["zones"][select(model,69,v)] for v in (88,120)]
        self.assertEqual(low["root"], 69)
        self.assertEqual(high["root"], 69)
        self.assertAlmostEqual(low["partials"][2]/low["partials"][0], .32, delta=.035)
        self.assertAlmostEqual(high["partials"][1]/high["partials"][0], .7, delta=.035)
        self.assertEqual(model["zones"][select(model,57,88)]["root"], 57)
        self.assertNotIn(b"samples", parameters(model))
        with self.assertRaisesRegex(InvalidInstrument, "unresolved_overlap"):
            fit(rows[3:], seed=123)

    def test_fit_measures_decay_pan_and_pitch_fall(self):
        from .score_voices.fit import fit
        t = np.arange(RATE) / RATE
        x = .28 * np.sin(2*np.pi*220*(t-.055*np.expm1(-t/.055))) * np.exp(-t/.14)
        samples = np.column_stack((x, 0*x))
        row = dict(key=57, velocity=116, rate=RATE, articulation="decay", samples=samples)
        model = fit([row], seed=105)["decay"]
        z = model["zones"][0]
        self.assertAlmostEqual(z["pan"], -1, delta=.03)
        self.assertAlmostEqual(z["envelope"][1], .14, delta=.04)
        self.assertAlmostEqual(z["sweep"][0], 2, delta=.35)
        self.assertAlmostEqual(z["sweep"][1], .055, delta=.03)
        self.assertEqual(z["envelope"][2],0)
        with self.assertRaises(InvalidInstrument):
            fit([dict(row, samples=samples*0)], seed=105)

    def test_fitted_model_plays_an_unseen_key_outside_the_recording(self):
        from .score_voices.fit import fit
        t = np.arange(RATE)/RATE
        signal = .2*(np.cos(2*np.pi*440*t) + .32*np.sin(2*np.pi*1320*t))
        source = np.column_stack([signal,signal])
        model = fit([dict(key=69,velocity=88,samples=source,rate=RATE,articulation="sustain")],
                    seed=83)["sustain"]
        source.fill(0)
        dest = self.root/"fresh"
        generate(model,dest)
        output = play(dest,model,[(1.5,81,88,2)],4)
        self.assertFalse(output[:RATE].any())
        frequency, ratio = measure(output[:,0],3,880,3)
        self.assertEqual(frequency,880)
        self.assertAlmostEqual(ratio,.32,delta=.02)
        self.assertFalse(output[round(3.8*RATE):].any())
