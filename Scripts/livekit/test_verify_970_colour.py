"""Synthetic track readings and separately rendered header crops."""
from dataclasses import replace
import unittest

if __package__:
    from .verify_970_colour import Binding, Capture, Pair, Reading, verify
else:
    from verify_970_colour import Binding, Capture, Pair, Reading, verify


A = Binding("fixture", "launch", "first", "audio", (-50, 4, 24, 12))
B = replace(A, track="second", header=(-50, 16, 24, 12))
RED, GREEN, BLUE = (205, 53, 77), (43, 171, 66), (78, 95, 229)


def crop(owner, time, colour, noise=0):
    x, y, width, height = owner.header
    data = bytearray([27, 27, 27] * width * height)
    for i in range(50):
        offset = 3 * ((1 + i // 5) * width + 3 + i % 5)
        data[offset:offset + 3] = bytes((255, 255, 255) if i < noise else colour)
    return Capture(owner, time, (x + 2, y, 7, 12), bytes(data))


def frame(t, target, rendered, selected):
    return Pair(Reading(A, "track-ax", target, t - 1, t + 1),
                Reading(B, "track-ax", BLUE, t - 1, t + 1),
                crop(A, t, rendered), crop(B, t, (79, 95, 229)), selected)


START = frame(10, RED, (206, 53, 77), A.track)
END = frame(20, GREEN, (43, 172, 66), A.track)
CHECK = frame(30, GREEN, (43, 171, 65), B.track)


class ColourCheck(unittest.TestCase):
    def test_semantic_colour_must_match_the_header_within_three_levels(self):
        # Only the initial AX red channel changes. The sampled red level is 206.
        within = replace(START, target=replace(START.target, rgb=(203, 53, 77)))
        outside = replace(START, target=replace(START.target, rgb=(202, 53, 77)))
        self.assertEqual(verify(within, END, CHECK)[0], (206, 53, 77))
        with self.assertRaisesRegex(ValueError, "semantic and sampled colours disagree"):
            verify(outside, END, CHECK)

    def test_returns_independent_measurements_with_noisy_edges(self):
        noisy = replace(START, target_image=crop(A, 10, (206, 53, 77), 5))
        self.assertEqual(verify(noisy, END, CHECK), ((206, 53, 77), (43, 172, 66)))

    def test_refuses_wrong_pixels_and_unbound_semantics(self):
        for bad in (replace(END.target, source="palette"),
                    replace(END.target, source="saved"),
                    replace(END.target, rgb=RED),
                    replace(END.target, rgb=(True, 171, 66)),
                    replace(END.target, end_ns=19),
                    replace(END.target, end_ns=250000020)):
            with self.subTest(reading=bad), self.assertRaises(ValueError):
                verify(START, replace(END, target=bad), CHECK)

    def test_refuses_bad_crop_or_moved_target(self):
        image = END.target_image
        for bad in (replace(image, owner=B), replace(image, pixels=b""),
                    replace(image, time_ns=21), replace(image, strip=(-51, 4, 7, 12)),
                    crop(A, 20, GREEN, 6), crop(A, 20, (47, 171, 66))):
            with self.subTest(strip=bad.strip), self.assertRaises(ValueError):
                verify(START, replace(END, target_image=bad), CHECK)
        for changed in (replace(A, project="other"), replace(A, launch="new"),
                        replace(A, track="other"), replace(A, header=(-49, 4, 24, 12))):
            with self.subTest(binding=changed), self.assertRaises(ValueError):
                verify(START, replace(END, target=replace(END.target, owner=changed),
                                      target_image=replace(image, owner=changed)), CHECK)

    def test_reselected_target_stays_distinct_from_the_original_sample(self):
        # The initial sample is 206. A one-level shift after deselection
        # brings 213 back within the six-level uncertainty band.
        changed = (213, 53, 77)
        after = frame(20, changed, changed, A.track)
        stable = frame(30, changed, changed, B.track)
        self.assertEqual(verify(START, after, stable)[1], changed)
        with self.assertRaisesRegex(ValueError, "no stable colour change"):
            verify(START, after, frame(30, changed, (212, 53, 77), B.track))

    def test_control_stays_stable_between_after_and_reselection(self):
        # Both 76 and 80 are within three of the original sample (79),
        # but selecting the control must not move its sample by four.
        after = replace(END, control_image=crop(B, 20, (76, 95, 229)))
        self.assertEqual(verify(START, after, CHECK), verify(START, END, CHECK))
        drift = replace(CHECK, control_image=crop(B, 30, (80, 95, 229)))
        with self.assertRaisesRegex(ValueError, "changed or indistinguishable control"):
            verify(START, after, drift)

    def test_control_and_selection_must_be_independent(self):
        for bad in (replace(CHECK, selected=A.track), frame(30, RED, RED, B.track),
                    frame(20, GREEN, GREEN, B.track),
                    frame(30, GREEN, (43, 168, 66), B.track),
                    replace(CHECK, control_image=crop(B, 30, (75, 95, 229))),
                    replace(CHECK, control=replace(CHECK.control, rgb=RED),
                            control_image=crop(B, 30, RED))):
            with self.assertRaises(ValueError):
                verify(START, END, bad)
        with self.assertRaises(ValueError):
            verify(START, frame(20, RED, RED, A.track), frame(30, RED, RED, B.track))


if __name__ == "__main__":
    unittest.main()
