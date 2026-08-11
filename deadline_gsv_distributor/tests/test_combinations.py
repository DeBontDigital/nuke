"""Tests for the Nuke-independent combinatorics in combinations.py.

Run with: python3 -m pytest deadline_gsv_distributor/tests
(or plain `python3 -m unittest` -- no Nuke, no pytest plugins required).
"""

import unittest

from deadline_gsv_distributor.combinations import (
    Combo,
    build_cartesian_combos,
    build_independent_combos,
    find_duplicate_output_paths,
)

SHOT = ("__default__", "shot")
DEPT = ("__default__", "dept")


class CartesianCombosTest(unittest.TestCase):
    def test_crosses_every_ticked_option(self):
        selections = {SHOT: ["sh010", "sh020", "sh030"], DEPT: ["comp", "lighting"]}
        combos = build_cartesian_combos(selections)
        self.assertEqual(len(combos), 6)

    def test_empty_selection_yields_single_default_combo(self):
        combos = build_cartesian_combos({})
        self.assertEqual(combos, [Combo(overrides=())])

    def test_variable_with_no_ticked_options_is_ignored(self):
        combos = build_cartesian_combos({SHOT: ["sh010"], DEPT: []})
        self.assertEqual(len(combos), 1)
        self.assertEqual(combos[0].overrides, ((SHOT, "sh010"),))


class IndependentCombosTest(unittest.TestCase):
    def test_one_job_per_ticked_option(self):
        selections = {SHOT: ["sh010", "sh020", "sh030"], DEPT: ["comp", "lighting"]}
        combos = build_independent_combos(selections)
        self.assertEqual(len(combos), 5)
        for combo in combos:
            self.assertEqual(len(combo.overrides), 1)


class DuplicateOutputPathTest(unittest.TestCase):
    def test_flags_collisions_only(self):
        combo_a = Combo(overrides=((SHOT, "sh010"),))
        combo_b = Combo(overrides=((SHOT, "sh020"),))
        combo_c = Combo(overrides=((SHOT, "sh030"),))
        duplicates = find_duplicate_output_paths(
            [
                (combo_a, "/out/shared.exr"),
                (combo_b, "/out/shared.exr"),
                (combo_c, "/out/unique.exr"),
            ]
        )
        self.assertEqual(list(duplicates.keys()), ["/out/shared.exr"])
        self.assertEqual(set(duplicates["/out/shared.exr"]), {combo_a, combo_b})


if __name__ == "__main__":
    unittest.main()
