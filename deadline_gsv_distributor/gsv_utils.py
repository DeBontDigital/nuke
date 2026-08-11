"""GSV (Graph Scope Variable) introspection for Nuke 17 multishot scripts.

Everything here is a thin wrapper around the documented `nuke.Gsv_Knob`
API (Foundry Learn > Nuke Python API Reference > Graph Scope Variables).
It has NOT been exercised against a running Nuke 17 session as part of
this change -- there was no Nuke instance available to test against, only
the public API docs. See the project README ("Verification status")
before relying on this in production; run `scripts/verify_gsv_api.py` in
the Script Editor first and compare its output against what this module
assumes.

Assumptions this module makes about the API, so a mismatch is easy to
spot in `verify_gsv_api.py` output:
  - `root.knob("gsv")` returns the root Gsv_Knob, or None if the script
    has no GSVs defined.
  - `gsv_knob.value()` returns a nested dict:
    `{variable_set_name: {variable_name: current_value_str, ...}, ...}`.
  - `gsv_knob.getListOptions("<set_name>.<variable_name>")` returns the
    list of predefined string options for a List-type variable, or raises
    for a non-List (free-text) variable.
  - `gsv_knob.getGsvValue("<set_name>.<variable_name>")` /
    `gsv_knob.setGsvValue(path, value)` get/set a single variable's
    current value by dotted path.

This module deliberately only looks at List-type variables (2+ options):
those are the only GSVs with an enumerable set of "options" to distribute
across. Free-text GSVs (e.g. a `show_root` path) have a current value but
nothing to fan out.
"""

from __future__ import annotations

from typing import Dict, List

import nuke

from .combinations import DistributableVariable

MIN_OPTIONS_TO_DISTRIBUTE = 2


class GsvNotAvailableError(RuntimeError):
    """Raised when the current script has no usable GSV knob/structure."""


def get_gsv_knob(root=None):
    root = root or nuke.root()
    knob = root.knob("gsv")
    if knob is None:
        raise GsvNotAvailableError(
            "This script has no 'gsv' knob on root. GSV/Multishot is a "
            "Nuke 16+ feature -- confirm the script actually has "
            "Graph Scope Variables defined (Root > GSV tab) before using "
            "this tool."
        )
    return knob


def get_variable_sets(gsv_knob) -> Dict[str, Dict[str, str]]:
    """Returns {variable_set_name: {variable_name: current_value}}."""
    value = gsv_knob.value()
    if not isinstance(value, dict):
        raise GsvNotAvailableError(
            "Unexpected value from gsv_knob.value(): {!r}. The installed "
            "Nuke build's GSV API may differ from what this tool was "
            "written against -- do not trust this tool's output until "
            "that is resolved.".format(value)
        )
    return value


def get_variable_options(gsv_knob, set_name: str, variable_name: str) -> List[str]:
    path = "{}.{}".format(set_name, variable_name)
    try:
        options = gsv_knob.getListOptions(path)
    except Exception:
        # Not a List-type variable (or the API differs from what we
        # assumed) -- either way, treat it as having no options.
        return []
    return list(options) if options else []


def list_distributable_variables(gsv_knob) -> List[DistributableVariable]:
    """List-type GSV variables (across every variable set) with 2+ options."""
    variables = []
    for set_name, vars_in_set in get_variable_sets(gsv_knob).items():
        for variable_name, current_value in vars_in_set.items():
            options = get_variable_options(gsv_knob, set_name, variable_name)
            if len(options) >= MIN_OPTIONS_TO_DISTRIBUTE:
                variables.append(
                    DistributableVariable(
                        set_name=set_name,
                        variable_name=variable_name,
                        current_value=str(current_value),
                        options=tuple(options),
                    )
                )
    return variables


def apply_overrides(gsv_knob, overrides: Dict) -> Dict:
    """Set GSV values for one combo, returning the previous values.

    Caller must restore via `restore_overrides()` in a `finally` block --
    this does not restore on its own. Node-graph GSV writes are not
    thread-safe; only call this from Nuke's main thread.
    """
    previous = {}
    for (set_name, variable_name), value in overrides.items():
        path = "{}.{}".format(set_name, variable_name)
        previous[(set_name, variable_name)] = gsv_knob.getGsvValue(path)
        gsv_knob.setGsvValue(path, value)
    return previous


def restore_overrides(gsv_knob, previous: Dict) -> None:
    for (set_name, variable_name), value in previous.items():
        path = "{}.{}".format(set_name, variable_name)
        gsv_knob.setGsvValue(path, value)
