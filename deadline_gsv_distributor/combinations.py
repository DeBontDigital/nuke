"""Pure-Python combination logic for GSV distribution.

Deliberately has no `nuke` import. The combinatorics and duplicate-path
detection are the parts of this tool most likely to have an off-by-one or
logic bug, and they do not need a Nuke license to exercise -- keeping them
free of the `nuke` dependency means they can be run and checked with a
plain `python3` interpreter (see the project README for how this was
sanity-checked).
"""

from __future__ import annotations

import itertools
from dataclasses import dataclass
from typing import Dict, List, Tuple

VariableKey = Tuple[str, str]  # (variable_set_name, variable_name)


@dataclass(frozen=True)
class DistributableVariable:
    set_name: str
    variable_name: str
    current_value: str
    options: Tuple[str, ...]

    @property
    def key(self) -> VariableKey:
        return (self.set_name, self.variable_name)


@dataclass(frozen=True)
class Combo:
    """One resolved set of GSV overrides for a single Deadline job.

    An empty `overrides` tuple means "render with the script's current
    GSV values, unchanged" -- this is what you get if the user ticks no
    variables at all.
    """

    overrides: Tuple[Tuple[VariableKey, str], ...]

    def as_dict(self) -> Dict[VariableKey, str]:
        return dict(self.overrides)

    def label(self) -> str:
        parts = ["{}-{}".format(key[1], value) for key, value in self.overrides]
        return "_".join(parts) if parts else "default"


def build_cartesian_combos(selections: Dict[VariableKey, List[str]]) -> List[Combo]:
    """Cross every ticked option of every ticked variable against each other.

    Job count grows multiplicatively with the number of ticked variables --
    callers should warn on a large result before submitting.
    """
    keys = [key for key, values in selections.items() if values]
    if not keys:
        return [Combo(overrides=())]
    option_lists = [selections[key] for key in keys]
    combos = []
    for values in itertools.product(*option_lists):
        combos.append(Combo(overrides=tuple(zip(keys, values))))
    return combos


def build_independent_combos(selections: Dict[VariableKey, List[str]]) -> List[Combo]:
    """One job per ticked option, varying exactly one variable at a time.

    Use this to avoid an accidental cross-product when the user only meant
    to fan out one variable (e.g. `shot`) but another unrelated variable
    (e.g. `deliverable_format`) also happens to have several options ticked.
    """
    combos = []
    for key, values in selections.items():
        for value in values:
            combos.append(Combo(overrides=((key, value),)))
    return combos


def find_duplicate_output_paths(
    combo_paths: List[Tuple[Combo, str]],
) -> Dict[str, List[Combo]]:
    """Group combos that resolve to the same rendered output path.

    Two combos landing on the same output path is very likely a mistake
    (one variable isn't actually part of the file path token, or two
    option values resolve identically) -- surface it before submission
    instead of silently overwriting one render with another.
    """
    by_path: Dict[str, List[Combo]] = {}
    for combo, path in combo_paths:
        by_path.setdefault(path, []).append(combo)
    return {path: combos for path, combos in by_path.items() if len(combos) > 1}
